import Foundation
import IOKit
import os

/// Raw I2C to one display. The only code that touches the hardware; tests substitute a recorder.
protocol DDCTransport: Sendable {
    func write(_ frame: [UInt8]) throws
    func read(count: Int) throws -> [UInt8]
}

struct IOAVTransport: DDCTransport, @unchecked Sendable {
    let service: CFTypeRef

    func write(_ frame: [UInt8]) throws {
        guard let writeI2C = IOAV.writeI2C else { throw DDCError.unavailable }
        var buffer = frame
        let rc = writeI2C(service, DDCProtocol.i2cAddress, DDCProtocol.hostSubaddress, &buffer, UInt32(buffer.count))
        guard rc == kIOReturnSuccess else { throw DDCError.transport(rc) }
    }

    func read(count: Int) throws -> [UInt8] {
        guard let readI2C = IOAV.readI2C else { throw DDCError.unavailable }
        var buffer = [UInt8](repeating: 0, count: count)
        let rc = readI2C(service, DDCProtocol.i2cAddress, DDCProtocol.replyOffset, &buffer, UInt32(count))
        guard rc == kIOReturnSuccess else { throw DDCError.transport(rc) }
        return buffer
    }
}

/// Monotonic time in nanoseconds that keeps counting through sleep and agrees between processes.
protocol BusClock: Sendable {
    func now() -> UInt64
    func sleep(nanoseconds: UInt64)
}

struct SystemBusClock: BusClock {
    func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) }
    func sleep(nanoseconds: UInt64) { Thread.sleep(forTimeInterval: Double(nanoseconds) / 1e9) }
}

/// Mutual exclusion and "not before" times, shared by every process that uses DDCKit.
protocol BusArbiter: Sendable {
    func acquire()
    func release()
    /// Only called between `acquire` and `release`.
    func readyAt(_ key: String) -> UInt64
    func setReadyAt(_ key: String, _ time: UInt64)
}

/// The app and `ddc-control` share one lock file. Interleaved transactions read each other's
/// replies, and a message sent too soon after the other process's is as harmful as one sent
/// too soon after our own, so the file also carries when each bus may next be used.
final class FileBusArbiter: BusArbiter, @unchecked Sendable {
    static let shared = FileBusArbiter(url: URL.applicationSupportDirectory
        .appending(path: "Menubar DDC Control/ddc-bus.lock"))

    private let processLock = NSLock()
    private let descriptor: Int32
    /// Used instead of the file when it cannot be opened.
    private var fallback: [String: UInt64] = [:]

    /// Not in the temporary directory: macOS purges files there after a few days, and a process
    /// started later would then lock a different inode.
    init(url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        if descriptor < 0 { DDCLog.logger.error("No shared bus lock (errno \(errno)); only this process is serialized") }
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    func acquire() {
        processLock.lock()
        guard descriptor >= 0 else { return }
        while flock(descriptor, LOCK_EX) != 0 && errno == EINTR {}
    }

    func release() {
        if descriptor >= 0 { flock(descriptor, LOCK_UN) }
        processLock.unlock()
    }

    private func table() -> [String: UInt64] {
        guard descriptor >= 0 else { return fallback }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = pread(descriptor, &buffer, buffer.count, 0)
        guard count > 0 else { return [:] }
        return (try? JSONDecoder().decode([String: UInt64].self, from: Data(buffer[0..<count]))) ?? [:]
    }

    func readyAt(_ key: String) -> UInt64 { table()[key] ?? 0 }

    func setReadyAt(_ key: String, _ time: UInt64) {
        var next = table()
        next[key] = time
        fallback = next
        guard descriptor >= 0, let data = try? JSONEncoder().encode(next), data.count <= 4096 else { return }
        ftruncate(descriptor, 0)
        _ = data.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, 0) }
    }
}

enum DDCLog {
    /// Every bus operation is logged with its bytes, so a monitor that locks up leaves evidence:
    /// `log show --last 1h --predicate 'subsystem == "com.ip2k.DDCKit"'`.
    static let logger = Logger(subsystem: "com.ip2k.DDCKit", category: "bus")
    static func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02X", $0) }.joined(separator: " ") }
}

/// Minimum quiet times on the bus. DDC/CI 1.1 asks for 40 ms before a reply is read and 50 ms
/// after a Set, a reply or a capabilities fragment; ASUS's own library waits 50 ms.
struct DDCTiming: Sendable {
    static let millisecond: UInt64 = 1_000_000

    var beforeReply = 50 * millisecond
    /// After a reply has been read. Displays may use one buffer for requests and replies.
    var afterReply = 60 * millisecond
    var afterWrite = 100 * millisecond
    /// After a key, before asking whether the display has dealt with it.
    var afterOSDKey = 60 * millisecond
    /// After the first, second… failed attempt.
    var afterFailure = [200 * millisecond, 400 * millisecond, 800 * millisecond]
    var attempts = 3

    /// Some settings make the scaler reload its picture pipeline or retrain the link.
    func settle(after code: VCPCode) -> UInt64 {
        switch code.rawValue {
        case 0x04, 0x05, 0x06, 0x08, 0x60, 0xD6, 0xF4, 0xF5, 0xF6, 0xF7: 2500 * Self.millisecond
        case 0x14, 0x72, 0xAA, 0xDC, 0xE3: 1000 * Self.millisecond
        default: afterWrite
        }
    }
}

/// Whether a monitor can be spoken to. Kept per physical display, so that reconnecting
/// does not forget that it had stopped answering.
///
///     state \ event   good reply   failed exchange           rest over   user reconnects
///     answering(n)    answering(0) n+1; resting at the limit  —           answering(0)
///                                  or at once if it only echoes requests
///     resting         —            —  (nothing is sent)       trial       trial
///     trial           answering(0) resting, twice as long     —           trial
///
/// A null message resets the count in `answering` and changes nothing in the other states.
enum DDCHealth: Equatable, Sendable {
    case answering(failures: Int)
    case resting(until: UInt64, strike: Int)
    case trial(strike: Int)

    static let failureLimit = 3
    static let firstRest: UInt64 = 30_000_000_000
    static let longestRest: UInt64 = 300_000_000_000

    mutating func beginExchange(now: UInt64) -> Bool {
        guard case .resting(let until, let strike) = self else { return true }
        guard now >= until else { return false }
        self = .trial(strike: strike)
        return true
    }

    mutating func recordReply() { self = .answering(failures: 0) }

    /// A null message shows the display is there, but does not end a trial: that takes a real answer.
    mutating func recordNull() { if case .answering = self { self = .answering(failures: 0) } }

    mutating func recordFailure(now: UInt64, isStuck: Bool = false) {
        switch self {
        case .answering(let failures) where failures + 1 < Self.failureLimit && !isStuck: self = .answering(failures: failures + 1)
        case .answering: self = .resting(until: now + Self.firstRest, strike: 1)
        case .trial(let strike):
            let rest = min(Self.firstRest << UInt64(min(strike, 8)), Self.longestRest)
            self = .resting(until: now + rest, strike: strike + 1)
        case .resting: break
        }
    }

    /// The user asked to reconnect: allow one careful attempt now.
    mutating func reconnect() {
        switch self {
        case .resting(_, let strike): self = .trial(strike: strike)
        case .answering: self = .answering(failures: 0)
        case .trial: break
        }
    }
}

/// The single path to one display's I2C bus. Every message is checked, spaced and logged here.
final class DDCBus: @unchecked Sendable {
    let key: String
    let timing: DDCTiming
    private let transport: DDCTransport
    private let clock: BusClock
    private let arbiter: BusArbiter
    private let memory: Memory
    private let acceptedLock = NSLock()
    private var accepted = false

    /// Whether this connection has ever taken a message. The M1's HDMI port refuses them all, while
    /// a frozen monitor still takes them.
    var hasAccepted: Bool { acceptedLock.withLock { accepted } }
    private func noteAccepted() { acceptedLock.withLock { accepted = true } }

    /// What must outlive one connection to the display.
    final class Memory: @unchecked Sendable {
        private let lock = NSLock()
        private var health = DDCHealth.answering(failures: 0)
        private var withValue: [VCPCode] = []
        private var lastSound: VCPCode?
        /// Codes whose latest reply was bad. They are asked last, but stay in use: if they were
        /// dropped, only the question a frozen display can fake might be left.
        private var doubtful: Set<VCPCode> = []

        /// `repeated`: the display answered with a good reply to some earlier question.
        func noteBad(_ code: VCPCode, repeated: VCPCode?) {
            lock.withLock {
                _ = doubtful.insert(code)
                if let repeated { lastSound = repeated }
            }
        }
        private var repliedAt: UInt64 = 0
        private var answered = false

        func withHealth<T>(_ body: (inout DDCHealth) -> T) -> T { lock.withLock { body(&health) } }
        /// Codes suited to checking on the display: standard, harmless and common.
        private static let checkCodes: [VCPCode] = [.brightness, .contrast, .colorPreset, .vcpVersion]

        func noteSound(_ code: VCPCode, hasValue: Bool) {
            lock.withLock {
                lastSound = code
                doubtful.remove(code)
                guard hasValue else { return }
                withValue.removeAll { $0 == code }
                withValue.append(code)
                // The check codes, and the latest few others for displays that lack those.
                let others = withValue.filter { !Self.checkCodes.contains($0) }
                if others.count > 2 { withValue.removeAll { $0 == others[0] } }
            }
        }
        /// Codes this display has given a value for, check codes first. The one it replied to last comes
        /// at the end: a frozen display may repeat its last good reply, and that only shows when the
        /// question changes.
        var questions: (others: [VCPCode], last: VCPCode?) {
            lock.withLock {
                let known = Self.checkCodes.filter(withValue.contains) + withValue.filter { !Self.checkCodes.contains($0) }
                let others = known.filter { $0 != lastSound }
                return (others.filter { !doubtful.contains($0) } + others.filter(doubtful.contains), known.first { $0 == lastSound })
            }
        }

        var lastReply: UInt64 {
            get { lock.withLock { repliedAt } }
            set { lock.withLock { repliedAt = newValue; if newValue > 0 { answered = true } } }
        }
        var hasAnswered: Bool { lock.withLock { answered } }

        private static let registryLock = NSLock()
        nonisolated(unsafe) private static var registry: [String: Memory] = [:]
        static func shared(for key: String) -> Memory {
            registryLock.withLock {
                if let known = registry[key] { return known }
                let fresh = Memory()
                registry[key] = fresh
                return fresh
            }
        }
    }

    init(key: String, transport: DDCTransport, clock: BusClock = SystemBusClock(),
         arbiter: BusArbiter = FileBusArbiter.shared, timing: DDCTiming = .init(), memory: Memory? = nil) {
        self.key = key
        self.transport = transport
        self.clock = clock
        self.arbiter = arbiter
        self.timing = timing
        self.memory = memory ?? .shared(for: key)
    }

    // MARK: State

    var health: DDCHealth { memory.withHealth { $0 } }

    /// Seconds until the monitor will be tried again, or nil when it may be used now.
    var restRemaining: TimeInterval? {
        guard case .resting(let until, _) = health else { return nil }
        let now = clock.now()
        return until > now ? Double(until - now) / 1e9 : nil
    }

    func reconnect() { memory.withHealth { $0.reconnect() } }

    /// Seconds until the monitor's own menu is assumed closed. Bulk reads wait for it.
    var osdQuietRemaining: TimeInterval? {
        arbiter.acquire()
        let until = arbiter.readyAt(osdKey), now = clock.now()
        arbiter.release()
        // As in `remainingWait`: a time far ahead was written before a restart.
        guard until > now, until - now <= 10_000 * DDCTiming.millisecond else { return nil }
        return Double(until - now) / 1e9
    }

    func waitForOSD() { while let wait = osdQuietRemaining { clock.sleep(nanoseconds: UInt64(wait * 1e9) + 1) } }

    /// Whether this display has ever given a sound reply. Some connections never carry DDC/CI.
    var hasAnswered: Bool { memory.hasAnswered }

    func noteOSD(activeFor seconds: UInt64) {
        arbiter.acquire()
        arbiter.setReadyAt(osdKey, clock.now() + seconds * 1_000_000_000)
        arbiter.release()
    }

    // Kept beside the ready times, as the app and `ddc-control` must know about each other's keys.
    private var osdKey: String { "\(key)/osd" }
    private var pendingKey: String { "\(key)/key" }
    /// A key was sent, by any process, and the display has not answered anything since.
    private var isKeyPending: Bool {
        get { arbiter.readyAt(pendingKey) != 0 }
        set { if newValue != isKeyPending { arbiter.setReadyAt(pendingKey, newValue ? 1 : 0) } }
    }

    // MARK: Exclusive use

    /// Runs `body` with the bus to itself. Long waits happen before the lock is taken, so one
    /// display settling does not hold up the others.
    func exclusively<T>(_ body: () throws -> T) throws -> T {
        while true {
            arbiter.acquire()
            let wait = remainingWait()
            guard wait == 0 else {
                arbiter.release()
                clock.sleep(nanoseconds: wait)
                continue
            }
            defer { arbiter.release() }
            let now = clock.now()
            guard memory.withHealth({ $0.beginExchange(now: now) }) else {
                throw DDCError.resting(seconds: Int((restRemaining ?? 0).rounded(.up)))
            }
            return try body()
        }
    }

    private func remainingWait() -> UInt64 {
        let ready = arbiter.readyAt(key), now = clock.now()
        guard ready > now else { return 0 }
        // A time far ahead was written before a restart, when the clock started over.
        return ready - now > 10_000 * DDCTiming.millisecond ? 0 : ready - now
    }

    private func awaitReady() {
        while case let wait = remainingWait(), wait > 0 { clock.sleep(nanoseconds: wait) }
    }

    /// Never shortens a pause already in force.
    private func quiet(for gap: UInt64) { arbiter.setReadyAt(key, clock.now() + max(gap, remainingWait())) }

    // MARK: Messages (call inside `exclusively`)

    func readVCP(_ code: VCPCode, attempts: Int? = nil) throws -> DDCProtocol.VCPReply {
        try readVCP(code, attempts: attempts, onRepeat: { _ in })
    }

    private func readVCP(_ code: VCPCode, attempts: Int?, onRepeat: (VCPCode) -> Void) throws -> DDCProtocol.VCPReply {
        var repeated: VCPCode?
        let reply: DDCProtocol.VCPReply
        do {
            reply = try request(DDCProtocol.getVCP(code), replyLength: DDCProtocol.vcpReplyLength, attempts: attempts) {
                if let other = DDCProtocol.codeAnswered(by: $0), other != code { repeated = other }
                return DDCProtocol.parseVCPReply($0, for: code)
            }
        } catch {
            memory.noteBad(code, repeated: repeated)
            if let repeated { onRepeat(repeated) }
            throw error
        }
        if case .value = reply { memory.noteSound(code, hasValue: true) } else { memory.noteSound(code, hasValue: false) }
        return reply
    }

    /// Whether the display has given a value for some code, so that there is a question it can answer.
    var hasKnownQuestion: Bool {
        let known = memory.questions
        return !known.others.isEmpty || known.last != nil
    }

    /// Asks something the display is known to answer, and waits for a sound reply, whatever it says.
    /// This tells a display in trouble from one that merely has no answer for some other code.
    ///
    /// A bad reply to one question may be down to that code and the display's mode, so the others are
    /// tried, once each, until the display is rested. The code it replied to last is asked last, and
    /// not at all if the display has just repeated an old reply instead of answering.
    func confirmAnswering() throws {
        let known = memory.questions
        var failure: DDCError?, repeats = false
        func ask(_ code: VCPCode) throws -> Bool {
            do {
                _ = try readVCP(code, attempts: failure == nil ? nil : 1, onRepeat: { _ in repeats = true })
                return true
            } catch let error as DDCError {
                if failure == nil || error != .busy { failure = error }
                if case .resting = health { throw error }
                return false
            }
        }
        for code in hasKnownQuestion ? known.others : [.brightness] where try ask(code) { return }
        if let last = known.last, !repeats, try ask(last) { return }
        throw failure ?? .busy
    }

    /// Sends a key and returns once the display has dealt with it.
    ///
    /// An accepted write only means the I2C hardware took the bytes. A display busy drawing its menu
    /// may not have read them yet, and the next key would land on top. Waiting for an answer lets the
    /// display set the pace, and notices a frozen one after a single key.
    func sendKey(_ frame: [UInt8]) throws {
        let now = clock.now(), last = memory.lastReply
        if isKeyPending || last == 0 || now - min(last, now) > 10_000 * DDCTiming.millisecond { try confirmAnswering() }
        do {
            // Until the display answers, this key counts as not dealt with, and the next one must ask
            // first. Cleared after sending, because `send` may itself hear a reply before the key goes out.
            defer {
                memory.lastReply = 0
                isKeyPending = true
            }
            try send(frame, settle: timing.afterOSDKey)
        }
        try confirmAnswering()
    }

    /// Sends a message that has no reply. Never repeated: the display may have acted on it.
    func send(_ frame: [UInt8], settle: UInt64) throws {
        guard DDCProtocol.isValidRequest(frame) else { throw DDCError.malformedRequest }
        // After a rest, hear a valid reply before changing anything.
        if case .trial = health { try confirmAnswering() }
        awaitReady()
        do {
            defer { quiet(for: settle) }
            try transport.write(frame)
            noteAccepted()
            DDCLog.logger.notice("\(self.key, privacy: .private(mask: .hash)) > \(DDCLog.hex(frame), privacy: .public)")
        } catch {
            fail(frame, "\(error)", attempt: 0)
            let now = clock.now()
            memory.withHealth { $0.recordFailure(now: now) }
            throw error
        }
    }

    /// Sends a request and reads its reply. Only these are retried, because asking twice is harmless.
    func request<T>(_ frame: [UInt8], replyLength: Int, attempts limit: Int? = nil, parse: ([UInt8]) -> T?) throws -> T {
        guard DDCProtocol.isValidRequest(frame) else { throw DDCError.malformedRequest }
        // One attempt is enough to learn whether a monitor that had stopped answering is back.
        let attempts: Int = if case .trial = health { 1 } else { max(limit ?? timing.attempts, 1) }
        var lastError = DDCError.noReply
        var answeredNull = false, isStuck = false
        for attempt in 0..<attempts {
            awaitReady()
            do {
                try transport.write(frame)
                noteAccepted()
                quiet(for: timing.beforeReply)
                awaitReady()
                let reply = try transport.read(count: replyLength)
                quiet(for: timing.afterReply)
                if let parsed = parse(reply) {
                    DDCLog.logger.notice("\(self.key, privacy: .private(mask: .hash)) > \(DDCLog.hex(frame), privacy: .public) < \(DDCLog.hex(reply), privacy: .public)")
                    memory.withHealth { $0.recordReply() }
                    memory.lastReply = clock.now()
                    isKeyPending = false
                    return parsed
                }
                if DDCProtocol.isNullMessage(reply) { answeredNull = true }
                // Retried, as a display busy drawing may catch up, but remembered if none of the attempts works.
                if DDCProtocol.echoesRequest(reply) { isStuck = true }
                lastError = .noReply
                fail(frame, DDCLog.hex(reply), attempt: attempt)
            } catch let error as DDCError {
                lastError = error
                fail(frame, "\(error)", attempt: attempt)
            }
        }
        let now = clock.now()
        // An earlier good reply says nothing about the display any more.
        memory.lastReply = 0
        if answeredNull && !isStuck { lastError = .busy }
        memory.withHealth { if lastError == .busy { $0.recordNull() } else { $0.recordFailure(now: now, isStuck: isStuck) } }
        if case .resting = health {
            DDCLog.logger.error("\(self.key, privacy: .private(mask: .hash)) stopped giving valid replies; leaving it alone")
        }
        throw lastError
    }

    private func fail(_ frame: [UInt8], _ detail: String, attempt: Int) {
        quiet(for: timing.afterFailure[min(attempt, timing.afterFailure.count - 1)])
        DDCLog.logger.error("\(self.key, privacy: .private(mask: .hash)) > \(DDCLog.hex(frame), privacy: .public) failed: \(detail, privacy: .public)")
    }
}
