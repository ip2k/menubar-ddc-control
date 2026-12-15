import Foundation

/// DDC/CI to one display.
///
/// Calls run on one serial queue; `DDCBus` underneath validates every message, keeps the
/// monitor's minimum gaps and excludes other processes.
public final class DDCChannel: @unchecked Sendable {
    private let bus: DDCBus
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var pendingWrites: [VCPCode: UInt16] = [:]
    private var flushScheduled = false
    private var isInvalidated = false
    /// Codes this connection did not answer for while the monitor was otherwise healthy.
    private var unanswered: Set<VCPCode> = []

    /// Called on the channel's queue when a queued write fails. Set it before enqueueing writes.
    public var onWriteError: (@Sendable (VCPCode, DDCError) -> Void)?

    init(bus: DDCBus, label: String) {
        self.bus = bus
        queue = DispatchQueue(label: "DDCKit.DDC.\(label)", qos: .userInitiated)
    }

    convenience init(service: CFTypeRef, identity: EDIDIdentity, label: String) {
        self.init(bus: DDCBus(key: "\(identity.vendor)-\(identity.model)-\(identity.serial)",
                              transport: IOAVTransport(service: service)), label: label)
    }

    // MARK: Lifecycle

    /// Stops this channel for good. Work already queued on it fails without touching the bus,
    /// so a replaced connection cannot keep talking alongside its successor.
    public func invalidate() {
        lock.withLock {
            isInvalidated = true
            pendingWrites.removeAll()
        }
    }

    /// Let one attempt through even if the monitor is being rested.
    public func reconnect() {
        bus.reconnect()
        lock.withLock { unanswered.removeAll() }
    }

    /// Seconds before a monitor that stopped answering is tried again, or nil.
    public var restRemaining: TimeInterval? { bus.restRemaining }
    /// Whether this monitor has given a sound reply since the app started, on any connection.
    public var hasAnswered: Bool { bus.hasAnswered }

    private func onBus<T>(_ body: () throws -> T) throws -> T {
        try bus.exclusively {
            guard !lock.withLock({ isInvalidated }) else { throw DDCError.replaced }
            return try body()
        }
    }

    // MARK: Validation

    /// Commands and stateful registers. A Get makes no sense for them and some have side effects.
    /// ASUS's own software has no Get for E8, E9, EB and EC; 0F starts its calibration.
    static let notReadable: Set<UInt8> = [0x01, 0x04, 0x05, 0x06, 0x08, 0x0A, 0x0F, 0x52, 0xB0, 0xE8, 0xE9, 0xEB, 0xEC]

    public static func isReadable(_ code: VCPCode) -> Bool { !notReadable.contains(code.rawValue) }

    static func isWritable(_ code: VCPCode, _ value: UInt16) -> Bool {
        switch code.rawValue {
        case 0x04, 0x05, 0x06, 0x08: value == 1
        case 0xEB: OSDCommand(rawValue: value) != nil
        // ASUS reset and calibration commands, and registers that are only ever read.
        case 0x0F, 0xE8, 0xEC, 0xE9, 0xEF, 0xFF: false
        default: true
        }
    }

    // MARK: On the bus

    private func readOnBus(_ code: VCPCode) throws -> VCPReading {
        let reply = try bus.request(DDCProtocol.getVCP(code), replyLength: DDCProtocol.vcpReplyLength) {
            DDCProtocol.parseVCPReply($0, for: code)
        }
        switch reply {
        case .value(let reading): return reading
        case .unsupported: throw DDCError.unsupported(code)
        }
    }

    private func writeOnBus(_ code: VCPCode, _ value: UInt16, settle: TimeInterval?) throws {
        guard Self.isWritable(code, value) else { throw DDCError.refused(code, value) }
        let gap = max(bus.timing.settle(after: code), UInt64((settle ?? 0) * 1e9))
        try bus.send(DDCProtocol.setVCP(code, value), settle: gap)
        // A new mode can make other settings available.
        if bus.timing.settle(after: code) > bus.timing.afterWrite { lock.withLock { unanswered.removeAll() } }
    }

    // MARK: Public API

    public func readVCP(_ code: VCPCode) throws -> VCPReading {
        guard Self.isReadable(code) else { throw DDCError.notReadable(code) }
        return try queue.sync { try onBus { try readOnBus(code) } }
    }

    /// What a read of many settings found.
    public struct BulkReading: Sendable {
        public var values: [VCPCode: VCPReading] = [:]
        public var unanswered: Set<VCPCode> = []
        /// False when the monitor stopped answering or was disconnected part-way. The codes that
        /// were not reached are in neither set.
        public var isComplete = true
    }

    /// Reads `codes` in order, skipping commands and codes this connection has no answer for.
    /// Waits while the monitor's own menu is in use. Never writes. Blocking.
    public func readAll(_ codes: [VCPCode]) -> BulkReading {
        var result = BulkReading()
        var noValue: Set<VCPCode> = []
        // A display that is still waking up can answer every code with a null message, so codes are
        // only written off when another one did have a value.
        defer { if !result.values.isEmpty { lock.withLock { unanswered.formUnion(noValue) } } }
        for code in codes where Self.isReadable(code) {
            if lock.withLock({ unanswered.contains(code) }) {
                result.unanswered.insert(code)
                continue
            }
            bus.waitForOSD()
            do {
                result.values[code] = try readVCP(code)
            } catch DDCError.resting, DDCError.replaced {
                result.isComplete = false
                return result
            } catch {
                result.unanswered.insert(code)
                // A garbled reply may be a one-off; these two mean there is no value to be had.
                switch error as? DDCError {
                case .unsupported, .busy: noValue.insert(code)
                default: break
                }
            }
        }
        // The last failure may be the one that started a rest.
        if restRemaining != nil { result.isComplete = false }
        return result
    }

    /// Returns once the display accepted the bytes; `settle` extends the pause before the next message.
    public func writeVCP(_ code: VCPCode, _ value: UInt16, settle: TimeInterval? = nil) throws {
        try queue.sync { try onBus { try writeOnBus(code, value, settle: settle) } }
    }

    /// A write for a code and value that did not come from the app's own controls: the display
    /// must advertise the code, and the value must be one it accepts now.
    public func writeChecked(_ code: VCPCode, _ value: UInt16, identity: EDIDIdentity, capabilities: Capabilities) throws {
        guard capabilities.supports(code) else { throw DDCError.unsupported(code) }
        // Commands have no current value to check against; `writeVCP` knows their exact values.
        if Self.isReadable(code) {
            let reading = try readVCP(code)
            let accepted: Bool
            if let profile = ProArtProfile(identity: identity, capabilities: capabilities) {
                accepted = profile.accepts(code, value: Int(value), reading: reading)
            } else if let options = capabilities.vcp[code], !options.isEmpty {
                accepted = options.contains { UInt16($0) == value }
            } else {
                accepted = reading.maximum == 0 || Int(value) <= reading.maximum
            }
            guard accepted else { throw DDCError.refused(code, value) }
        }
        try writeVCP(code, value, settle: 0.25)
    }

    /// Presses one key of the monitor's on-screen menu and waits until the monitor has dealt with it.
    public func press(_ command: OSDCommand) throws {
        // Bulk reads hold off between presses; after Exit, only until the menu has disappeared.
        bus.noteOSD(activeFor: command == .exit ? 2 : 5)
        try queue.sync {
            try onBus { try bus.sendKey(DDCProtocol.setVCP(VCPCode(0xeb), command.rawValue)) }
        }
    }

    /// Keep a packed register's other byte or flags intact, including changes made via the OSD.
    public func editField(_ code: VCPCode, mask: Int, bits: Int, profile: ProArtProfile) throws -> VCPReading {
        try queue.sync {
            try onBus {
                let current = try readOnBus(code)
                guard let value = profile.fieldValue(code, mask: mask, bits: bits, reading: current)
                else { throw DDCError.unsupported(code) }
                if value == current.current { return current }
                try writeOnBus(code, UInt16(value), settle: 0.25)
                return try readOnBus(code)
            }
        }
    }

    /// Reads the capabilities string, fragment by fragment.
    public func capabilities() throws -> Capabilities {
        try queue.sync {
            var bytes: [UInt8] = []
            while true {
                let offset = bytes.count
                guard offset < 4096 else { throw DDCError.noReply }
                let fragment = try onBus {
                    try bus.request(DDCProtocol.capabilitiesRequest(offset: offset),
                                    replyLength: DDCProtocol.capabilitiesChunkReadLength) {
                        DDCProtocol.parseCapabilitiesFragment($0, expectedOffset: offset)
                    }
                }
                if fragment.isEmpty { break }
                bytes += fragment
            }
            let capabilities = Capabilities(parsing: String(decoding: bytes.filter { $0 != 0 }, as: UTF8.self))
            guard !capabilities.vcp.isEmpty else { throw DDCError.noReply }
            return capabilities
        }
    }

    /// Queues a write that may be superseded: while a write is in flight, later values for
    /// the same code replace earlier ones, so dragging a slider sends only the latest value.
    public func enqueueWrite(_ code: VCPCode, _ value: UInt16) {
        let shouldSchedule = lock.withLock {
            guard !isInvalidated else { return false }
            pendingWrites[code] = value
            defer { flushScheduled = true }
            return !flushScheduled
        }
        guard shouldSchedule else { return }
        queue.async { [self] in
            while let (code, value) = nextPendingWrite() {
                do {
                    try onBus { try writeOnBus(code, value, settle: 0.15) }
                } catch DDCError.replaced {
                } catch let error as DDCError {
                    onWriteError?(code, error)
                } catch {}
            }
        }
    }

    private func nextPendingWrite() -> (VCPCode, UInt16)? {
        lock.withLock {
            guard let next = pendingWrites.min(by: { $0.key < $1.key }) else {
                flushScheduled = false
                return nil
            }
            pendingWrites[next.key] = nil
            return (next.key, next.value)
        }
    }

    /// Waits until queued writes have been sent.
    public func drain() {
        repeat { queue.sync {} } while lock.withLock { flushScheduled }
    }
}
