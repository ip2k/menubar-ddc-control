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
    /// Queued writes sent since the monitor last answered. Only used on `queue`.
    private var unconfirmedWrites = 0
    static let unconfirmedWriteLimit = 5
    private var isInvalidated = false
    /// Codes this connection did not answer for while the monitor was otherwise healthy.
    private var unanswered: Set<VCPCode> = []
    /// How many bulk reads in a row found no value for a code.
    private var failedReads: [VCPCode: Int] = [:]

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

    /// Whether `invalidate` was called.
    public var isClosed: Bool { lock.withLock { isInvalidated } }

    /// Let one attempt through even if the monitor is being rested.
    public func reconnect() {
        bus.reconnect()
        forgetUnanswered()
    }

    private func forgetUnanswered() {
        lock.withLock {
            unanswered.removeAll()
            failedReads.removeAll()
        }
    }

    /// Returns a few seconds after the last key of the monitor's menu.
    func waitForOSD() { bus.waitForOSD() }

    /// Seconds before a monitor that stopped answering is tried again, or nil.
    public var restRemaining: TimeInterval? { bus.restRemaining }
    /// Whether this monitor has given a sound reply since the app started, on any connection.
    public var hasAnswered: Bool { bus.hasAnswered }
    /// Whether this connection carries DDC/CI messages at all, answered or not.
    public var hasAccepted: Bool { bus.hasAccepted }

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

    private func readOnBus(_ code: VCPCode, attempts: Int? = nil) throws -> VCPReading {
        switch try bus.readVCP(code, attempts: attempts) {
        case .value(let reading): return reading
        case .unsupported: throw DDCError.unsupported(code)
        }
    }

    private func writeOnBus(_ code: VCPCode, _ value: UInt16, settle: TimeInterval?) throws {
        // Menu keys need the flow control in `press`.
        guard Self.isWritable(code, value), code.rawValue != 0xEB else { throw DDCError.refused(code, value) }
        let gap = max(bus.timing.settle(after: code), UInt64((settle ?? 0) * 1e9))
        try bus.send(DDCProtocol.setVCP(code, value), settle: gap)
        // A new mode can make other settings available.
        if bus.timing.settle(after: code) > bus.timing.afterWrite { forgetUnanswered() }
    }

    // MARK: Public API

    public func readVCP(_ code: VCPCode) throws -> VCPReading { try readVCP(code, attempts: nil) }

    private func readVCP(_ code: VCPCode, attempts: Int?) throws -> VCPReading {
        guard Self.isReadable(code) else { throw DDCError.notReadable(code) }
        return try queue.sync { try onBus { try readOnBus(code, attempts: attempts) } }
    }

    /// Asks the monitor something it is known to answer, or its brightness if nothing is known yet.
    /// Throws unless the reply is sound.
    public func confirmAnswering() throws {
        try queue.sync { try onBus { try bus.confirmAnswering() } }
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
    /// Holds off for a few seconds after a key of the monitor's menu. Never writes. Blocking.
    ///
    /// A code without a usable reply says little by itself: the monitor may not have that setting,
    /// may be waking up, or may be frozen. So the monitor is then asked something it is known to
    /// answer. If it does, the fault is the code's, which gets a second chance at the end and is
    /// written off after two reads in a row without a value. If it does not, the read stops.
    public func readAll(_ codes: [VCPCode]) -> BulkReading {
        enum Outcome { case settled, null, garbled, stopped }
        var result = BulkReading()

        func read(_ code: VCPCode, attempts: Int?) -> Outcome {
            bus.waitForOSD()
            switch Result(catching: { try readVCP(code, attempts: attempts) }) {
            case .success(let reading):
                result.values[code] = reading
                result.unanswered.remove(code)
                lock.withLock { failedReads[code] = nil }
                return .settled
            case .failure(let error):
                let error = error as? DDCError ?? .noReply
                if case .resting = error { return .stopped }
                if error == .replaced { return .stopped }
                result.unanswered.insert(code)
                if case .unsupported = error {
                    lock.withLock { _ = unanswered.insert(code) }
                    return .settled
                }
                return error == .busy ? .null : .garbled
            }
        }
        func incomplete() -> BulkReading {
            result.isComplete = false
            return result
        }
        func isAnswering() -> Bool { (try? confirmAnswering()) != nil }

        var again: [VCPCode] = [], nulls = 0
        for code in codes where Self.isReadable(code) {
            if lock.withLock({ unanswered.contains(code) }) {
                result.unanswered.insert(code)
                continue
            }
            switch read(code, attempts: 1) {
            case .settled: nulls = 0
            case .stopped: return incomplete()
            case .null:
                again.append(code)
                nulls += 1
                if nulls.isMultiple(of: Self.nullLimit), !isAnswering() { return incomplete() }
            case .garbled:
                again.append(code)
                let known = bus.hasKnownQuestion
                if !isAnswering(), known { return incomplete() }
            }
        }
        var missing: [VCPCode] = []
        for code in again {
            switch read(code, attempts: nil) {
            case .settled: continue
            case .stopped: return incomplete()
            case .null: missing.append(code)
            case .garbled:
                missing.append(code)
                let known = bus.hasKnownQuestion
                if !isAnswering(), known { return incomplete() }
            }
        }
        guard missing.isEmpty || isAnswering() else { return incomplete() }
        lock.withLock {
            for code in missing {
                failedReads[code, default: 0] += 1
                if failedReads[code]! >= 2 { unanswered.insert(code) }
            }
        }
        return result
    }

    /// After this many null messages in a row, check that the monitor is ready to be asked at all.
    static let nullLimit = 6

    /// Returns once the display accepted the bytes; `settle` extends the pause before the next message.
    public func writeVCP(_ code: VCPCode, _ value: UInt16, settle: TimeInterval? = nil) throws {
        try queue.sync { try onBus { try writeOnBus(code, value, settle: settle) } }
    }

    /// A write for a code and value that did not come from the app's own controls: the display
    /// must advertise the code, and the value must be one it accepts now.
    public func writeChecked(_ code: VCPCode, _ value: UInt16, identity: EDIDIdentity, capabilities: Capabilities) throws {
        guard capabilities.supports(code) else { throw DDCError.unsupported(code) }
        if code.rawValue == 0xEB {
            guard let command = OSDCommand(rawValue: value) else { throw DDCError.refused(code, value) }
            return try press(command)
        }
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
        bus.waitForOSD()
        return try queue.sync {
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
            var mayAskAgain = true
            while let (code, value) = nextPendingWrite() {
                do {
                    // A write has no reply, so a drag could go on for long at a monitor that has frozen.
                    if unconfirmedWrites >= Self.unconfirmedWriteLimit {
                        do {
                            try onBus { try bus.confirmAnswering() }
                        } catch where mayAskAgain && restRemaining == nil {
                            // Perhaps just busy. Keep the value, unless there is a newer one, and ask once more.
                            mayAskAgain = false
                            lock.withLock { if pendingWrites[code] == nil, !isInvalidated { pendingWrites[code] = value } }
                            continue
                        }
                        unconfirmedWrites = 0
                        mayAskAgain = true
                    }
                    unconfirmedWrites += 1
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
