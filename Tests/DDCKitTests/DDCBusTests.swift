import Foundation
import Testing
@testable import DDCKit

/// Time that only moves when something sleeps or the bus is used.
final class FakeClock: BusClock, @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 1_000_000_000
    func now() -> UInt64 { lock.withLock { time } }
    func sleep(nanoseconds: UInt64) { lock.withLock { time += nanoseconds } }
    func advance(seconds: Double) { sleep(nanoseconds: UInt64(seconds * 1e9)) }
}

final class FakeArbiter: BusArbiter, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var table: [String: UInt64] = [:]
    func acquire() { lock.lock() }
    func release() { lock.unlock() }
    func readyAt(_ key: String) -> UInt64 { table[key] ?? 0 }
    func setReadyAt(_ key: String, _ time: UInt64) { table[key] = time }
}

/// A monitor that records when each operation starts and ends. Transfers take 2 ms.
final class FakeMonitor: DDCTransport, @unchecked Sendable {
    enum Operation: Equatable { case write([UInt8]), read(Int) }
    struct Entry { var operation: Operation; var start, end: UInt64 }

    private let lock = NSLock()
    private let clock: FakeClock
    private var entries: [Entry] = []
    private var lastRequest: [UInt8] = []
    private var answer: @Sendable ([UInt8]) -> [UInt8]
    private var writeError: DDCError?

    init(_ clock: FakeClock, answer: @escaping @Sendable ([UInt8]) -> [UInt8] = FakeMonitor.healthy) {
        self.clock = clock
        self.answer = answer
    }

    var log: [Entry] { lock.withLock { entries } }
    var writes: [[UInt8]] { log.compactMap { if case .write(let bytes) = $0.operation { bytes } else { nil } } }
    func clear() { lock.withLock { entries.removeAll() } }
    func behave(_ next: @escaping @Sendable ([UInt8]) -> [UInt8]) { lock.withLock { answer = next } }
    func failWrites(_ error: DDCError?) { lock.withLock { writeError = error } }

    private func record(_ operation: Operation) {
        let start = clock.now()
        clock.sleep(nanoseconds: 2_000_000)
        entries.append(Entry(operation: operation, start: start, end: clock.now()))
    }

    func write(_ frame: [UInt8]) throws {
        try lock.withLock {
            record(.write(frame))
            lastRequest = frame
            if let writeError { throw writeError }
        }
    }

    func read(count: Int) throws -> [UInt8] {
        lock.withLock {
            record(.read(count))
            let reply = answer(lastRequest)
            return Array((reply + [UInt8](repeating: 0, count: count)).prefix(count))
        }
    }

    static func reply(_ payload: [UInt8]) -> [UInt8] {
        let body = [0x6E, 0x80 | UInt8(payload.count)] + payload
        return body + [body.reduce(0x50, ^)]
    }

    static let caps = Array("(prot(monitor)type(LCD)model(PA27USD)vcp(04 10 12 60(11 12) E3(01 05) EB(00 01) EC(01 FF))mccs_ver(2.2))".utf8)

    @Sendable static func healthy(_ request: [UInt8]) -> [UInt8] {
        switch request[1] {
        case 0x01: return reply([0x02, 0, request[2], 0, 0, 100, 0, 50])
        case 0xF3:
            let offset = Int(request[2]) << 8 | Int(request[3])
            return reply([0xE3, request[2], request[3]] + caps.dropFirst(offset).prefix(32))
        default: return []
        }
    }
    @Sendable static func garbage(_: [UInt8]) -> [UInt8] { [0x6E, 0x88, 0x02, 0x00, 0x60, 0x00, 0x1E, 0x1E, 0xFF, 0xFF, 0x00] }
    @Sendable static func null(_: [UInt8]) -> [UInt8] { [0x6E, 0x80, 0xBE] }
}

struct Rig {
    let clock = FakeClock()
    let monitor: FakeMonitor
    let arbiter = FakeArbiter()
    let memory = DDCBus.Memory()
    let channel: DDCChannel

    init(_ answer: @escaping @Sendable ([UInt8]) -> [UInt8] = FakeMonitor.healthy) {
        monitor = FakeMonitor(clock, answer: answer)
        channel = DDCChannel(bus: DDCBus(key: "t", transport: monitor, clock: clock, arbiter: arbiter, memory: memory), label: "t")
    }

    /// A second connection to the same monitor, as after a rescan or from the CLI.
    func reconnected() -> DDCChannel {
        DDCChannel(bus: DDCBus(key: "t", transport: monitor, clock: clock, arbiter: arbiter, memory: memory), label: "t2")
    }

    /// The smallest pause between the end of one operation and the start of the next, in ms.
    var smallestGap: Double {
        let log = monitor.log
        return zip(log, log.dropFirst()).map { Double($1.start - $0.end) / 1e6 }.min() ?? .infinity
    }
}

@Suite struct BusTiming {
    let proArt = ProArtProfile(identity: .init(vendor: 0x06b3, model: 1, serial: 1, name: "PA32QCV"),
                               capabilities: Capabilities(parsing: "(vcp(10 E3(01 05) F7))"))!

    /// The regression: a good reply used to be followed at once by the next request.
    @Test func everyPathKeepsTheMinimumGap() throws {
        let rig = Rig()
        _ = try rig.channel.capabilities()
        _ = rig.channel.readAll([.brightness, .contrast, .sharpness])
        try rig.channel.writeVCP(.brightness, 40)
        _ = try rig.channel.readVCP(.brightness)
        _ = try rig.channel.editField(VCPCode(0xF7), mask: 0xFF, bits: 1, profile: proArt)
        for command in [OSDCommand.open, .up, .up, .exit] { try rig.channel.press(command) }
        for value in 0..<5 { rig.channel.enqueueWrite(.brightness, UInt16(value)); rig.channel.drain() }
        _ = rig.channel.restore(DisplayState(values: [0x10: 20, 0xE3: 0x0500]), allowColorDefaults: false, profile: proArt)
        #expect(rig.monitor.log.count > 40)
        #expect(rig.smallestGap >= 50)
    }

    @Test func gapHoldsAcrossConnectionsAndRetries() throws {
        let rig = Rig(FakeMonitor.garbage)
        _ = try? rig.channel.readVCP(.brightness)
        rig.monitor.behave(FakeMonitor.healthy)
        _ = try rig.reconnected().readVCP(.brightness)
        #expect(rig.smallestGap >= 50)
    }

    @Test func failedWriteIsNotRepeatedAndStillPauses() throws {
        let rig = Rig()
        rig.monitor.failWrites(.transport(-1))
        #expect(throws: DDCError.transport(-1)) { try rig.channel.writeVCP(.brightness, 10) }
        #expect(rig.monitor.writes.count == 1)
        rig.monitor.failWrites(nil)
        _ = try rig.channel.readVCP(.brightness)
        let log = rig.monitor.log
        #expect(log[1].start - log[0].end >= 200_000_000)
    }

    @Test func modeChangesSettleBeforeTheNextMessage() throws {
        let rig = Rig()
        for (code, seconds) in [(VCPCode(0xE3), 1.0), (VCPCode(0x60), 2.5)] {
            try rig.channel.writeVCP(code, 0x11)
            let end = rig.monitor.log.last!.end
            _ = try rig.reconnected().readVCP(.brightness)
            let next = rig.monitor.log.first { $0.start >= end }!
            #expect(Double(next.start - end) / 1e9 >= seconds)
        }
    }

    @Test func implausibleReadyTimeFromBeforeARestartIsIgnored() throws {
        let rig = Rig()
        rig.arbiter.setReadyAt("t", .max)
        _ = try rig.channel.readVCP(.brightness)
        #expect(rig.clock.now() < 2_000_000_000)
    }

    @Test func lockFileSharesReadyTimes() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "ddc-\(UUID().uuidString).lock")
        defer { try? FileManager.default.removeItem(at: url) }
        let a = FileBusArbiter(url: url), b = FileBusArbiter(url: url)
        a.acquire(); a.setReadyAt("x", 123_456); a.setReadyAt("y", 7); a.release()
        b.acquire(); b.setReadyAt("y", 8); b.release()
        a.acquire()
        #expect(a.readyAt("x") == 123_456)
        #expect(a.readyAt("y") == 8)
        a.release()
    }
}

@Suite struct BusHealth {
    @Test func stopsTalkingToAMonitorThatGivesGarbage() throws {
        let rig = Rig(FakeMonitor.garbage)
        let codes = (0x60...0x90).map { VCPCode(UInt8($0)) }
        let result = rig.channel.readAll(codes.filter { $0.rawValue != 0x60 })
        #expect(result.values.isEmpty)
        #expect(rig.monitor.writes.count <= 5)
        // Nothing gets through meanwhile, on this connection or a new one: not even a write or a key.
        rig.monitor.clear()
        let other = rig.reconnected()
        #expect(throws: DDCError.self) { try other.writeVCP(.brightness, 1) }
        #expect(throws: DDCError.self) { try other.press(.up) }
        #expect(throws: DDCError.self) { try other.readVCP(.brightness) }
        #expect(rig.monitor.log.isEmpty)
    }

    @Test func oneAttemptAfterARestThenALongerRest() throws {
        let rig = Rig(FakeMonitor.garbage)
        for _ in 0..<3 { _ = try? rig.channel.readVCP(.brightness) }
        rig.clock.advance(seconds: 31)
        rig.monitor.clear()
        #expect(throws: DDCError.noReply) { try rig.channel.readVCP(.brightness) }
        #expect(rig.monitor.writes.count == 1)
        #expect(rig.channel.restRemaining! > 55)
    }

    @Test func aWriteAfterARestNeedsAValidReplyFirst() throws {
        let rig = Rig(FakeMonitor.garbage)
        for _ in 0..<3 { _ = try? rig.channel.readVCP(.brightness) }
        rig.channel.reconnect()
        rig.monitor.clear()
        #expect(throws: DDCError.noReply) { try rig.channel.press(.open) }
        #expect(rig.monitor.writes == [DDCProtocol.getVCP(.brightness)])
        rig.monitor.behave(FakeMonitor.healthy)
        rig.channel.reconnect()
        rig.monitor.clear()
        try rig.channel.press(.open)
        let ask = DDCProtocol.getVCP(.brightness)
        #expect(rig.monitor.writes == [ask, DDCProtocol.setVCP(VCPCode(0xEB), 1), ask])
        #expect(rig.channel.restRemaining == nil)
    }

    /// The PA32QCV leaves 0x82, 0x87 and 0x8A unanswered, next to each other.
    @Test func nullMessagesAreNotFailures() {
        let silent: Set<UInt8> = [0x82, 0x87, 0x8A]
        let rig = Rig { silent.contains($0[2]) ? FakeMonitor.null($0) : FakeMonitor.healthy($0) }
        let result = rig.channel.readAll([.brightness, VCPCode(0x82), VCPCode(0x87), VCPCode(0x8A), VCPCode(0x90)])
        #expect(result.unanswered == Set(silent.map { VCPCode($0) }))
        #expect(result.values.count == 2)
        #expect(rig.channel.restRemaining == nil)
        // After a second read without a value they are not asked for again on this connection.
        _ = rig.channel.readAll([.brightness, VCPCode(0x82), VCPCode(0x87)])
        rig.monitor.clear()
        _ = rig.channel.readAll([VCPCode(0x82), VCPCode(0x87)])
        #expect(rig.monitor.log.isEmpty)
    }

    /// Bytes read from the owner's PA27USD while its menu was frozen on 2026-12-11.
    @Test func aFrozenMenuGetsNoSecondKey() throws {
        let frozen: [[UInt8]] = [
            [0x7C, 0x82, 0x01, 0x3A, 0xB5, 0xFF, 0x9D, 0x37, 0xB3, 0x63, 0x23],
            [0x7C, 0x84, 0x03, 0x3A, 0xB5, 0xFF, 0x9D, 0x37, 0xB3, 0x63, 0x23],
            [0x7C, 0x82, 0x01, 0x6E, 0xA3, 0x4E, 0xF9, 0xAB, 0x2F, 0x9A, 0x2D],
        ]
        for bytes in frozen {
            #expect(DDCProtocol.echoesRequest(bytes))
            let rig = Rig()
            _ = try rig.channel.readVCP(.brightness)
            rig.monitor.behave { _ in bytes }
            #expect(throws: DDCError.noReply) { try rig.channel.press(.down) }
            #expect(rig.channel.restRemaining != nil)
            #expect(throws: DDCError.self) { try rig.channel.press(.down) }
            #expect(rig.monitor.writes.filter { $0[2] == 0xEB }.count == 1)
        }
        #expect(!DDCProtocol.echoesRequest(FakeMonitor.healthy(DDCProtocol.getVCP(.brightness))))
    }

    /// Drawing the menu can delay the answer; the next key waits for it.
    @Test func aBusyMenuSlowsTheKeysDown() throws {
        let rig = Rig()
        _ = try rig.channel.readVCP(.brightness)
        let calls = FakeClock()
        let start = calls.now()
        rig.monitor.behave { request in
            calls.sleep(nanoseconds: 1)
            return calls.now() - start == 1 ? FakeMonitor.null(request) : FakeMonitor.healthy(request)
        }
        rig.monitor.clear()
        try rig.channel.press(.up)
        #expect(rig.monitor.writes.map { $0[2] } == [0xEB, 0x10, 0x10])
        #expect(rig.channel.restRemaining == nil)
    }

    @Test func restTableCoversEveryEvent() {
        var health = DDCHealth.answering(failures: 2)
        health.recordReply()
        #expect(health == .answering(failures: 0))
        for _ in 0..<3 { health.recordFailure(now: 0) }
        #expect(health == .resting(until: DDCHealth.firstRest, strike: 1))
        health.recordFailure(now: 5)
        #expect(health == .resting(until: DDCHealth.firstRest, strike: 1))
        let early = health.beginExchange(now: DDCHealth.firstRest - 1)
        let due = health.beginExchange(now: DDCHealth.firstRest)
        #expect(!early && due)
        #expect(health == .trial(strike: 1))
        health.reconnect()
        #expect(health == .trial(strike: 1))
        health.recordFailure(now: 0)
        #expect(health == .resting(until: 2 * DDCHealth.firstRest, strike: 2))
        for _ in 0..<40 { health.reconnect(); health.recordFailure(now: 0) }
        guard case .resting(let until, _) = health else { Issue.record("not resting"); return }
        #expect(until == DDCHealth.longestRest)
        health.reconnect()
        health.recordReply()
        #expect(health == .answering(failures: 0))
    }

    @Test func aReplacedConnectionNeverTouchesTheBus() {
        let rig = Rig()
        rig.channel.invalidate()
        _ = rig.channel.readAll([.brightness, .contrast])
        rig.channel.enqueueWrite(.brightness, 3)
        rig.channel.drain()
        #expect(throws: DDCError.replaced) { try rig.channel.press(.up) }
        #expect(rig.monitor.log.isEmpty)
    }
}

/// Defects found in review on 2026-12-14.
@Suite struct BusReviewRegressions {
    private let id = EDIDIdentity(vendor: 0x06b3, model: 1, serial: 1, name: "PA27USD")

    /// However a frozen monitor misbehaves, an unconfirmed key blocks the next one.
    @Test func noSecondKeyWithoutAnAnswerWhateverTheFailure() throws {
        for answer in [FakeMonitor.garbage, FakeMonitor.null, { @Sendable _ in [] }] {
            let rig = Rig()
            _ = try rig.channel.readVCP(.brightness)
            rig.monitor.behave(answer)
            for _ in 0..<10 { #expect(throws: DDCError.self) { try rig.channel.press(.down) } }
            #expect(rig.monitor.writes.filter { $0[2] == 0xEB }.count == 1)
        }
    }

    @Test func everyBulkReadWaitsForTheMenu() throws {
        for read in [{ _ = try $0.dump(identity: id, capabilities: nil) }, { _ = try $0.captureState() },
                     { _ = $0.readAll([.brightness]) }, { _ = try $0.capabilities() }, { try $0.resetToFactoryDefaults(capabilities: nil) },
                     { _ = $0.restore(DisplayState(values: [0x10: 1]), allowColorDefaults: false) }] as [(DDCChannel) throws -> Void] {
            let rig = Rig()
            try rig.channel.press(.open)
            let pressed = rig.monitor.log.last!.end
            rig.monitor.clear()
            try read(rig.channel)
            #expect(Double(rig.monitor.log[0].start - pressed) / 1e9 > 4)
        }
    }

    /// The monitor fails for good after a few good replies, in each of the ways seen or imagined.
    @Test func aReadCutShortIsNotABackup() throws {
        for failure in [FakeMonitor.garbage, FakeMonitor.null] {
            for read in [{ _ = try $0.captureState() }, { _ = try $0.dump(identity: id, capabilities: nil) }] as [(DDCChannel) throws -> Void] {
                let count = FakeClock(), start = count.now()
                let rig = Rig { request in
                    count.sleep(nanoseconds: 1)
                    return count.now() - start <= 3 ? FakeMonitor.healthy(request) : failure(request)
                }
                #expect(throws: DDCError.incomplete) { try read(rig.channel) }
            }
        }
        let closed = Rig()
        closed.channel.invalidate()
        #expect(!closed.channel.readAll([.brightness]).isComplete)
    }

    /// Closed between the last code and the second chance for an unanswered one.
    @Test func aChannelClosedLateIsIncompleteToo() {
        let rig = Rig()
        let channel = rig.channel
        rig.monitor.behave { request in
            if request[2] == 0x87 { channel.invalidate(); return FakeMonitor.garbage(request) }
            return FakeMonitor.healthy(request)
        }
        #expect(!channel.readAll([.brightness, .contrast, .sharpness]).isComplete)
    }

    @Test func oneReadWithoutAValueDoesNotHideASetting() throws {
        for answer in [FakeMonitor.garbage, FakeMonitor.null] {
            let rig = Rig { $0[2] == 0x87 ? answer($0) : FakeMonitor.healthy($0) }
            #expect(rig.channel.readAll([.brightness, .sharpness]).unanswered == [.sharpness])
            rig.monitor.behave(FakeMonitor.healthy)
            #expect(rig.channel.readAll([.brightness, .sharpness]).values[.sharpness] != nil)
        }
    }

    @Test func ordinaryWritesKeepTheListOfUnansweredCodes() throws {
        let rig = Rig { $0[2] == 0x87 ? FakeMonitor.null($0) : FakeMonitor.healthy($0) }
        for _ in 0..<2 { _ = rig.channel.readAll([.brightness, .sharpness]) }
        try rig.channel.writeVCP(.brightness, 3, settle: 0.25)
        rig.monitor.clear()
        _ = rig.channel.readAll([.sharpness])
        #expect(rig.monitor.log.isEmpty)
        try rig.channel.writeVCP(VCPCode(0xE3), 0x0100)
        _ = rig.channel.readAll([.sharpness])
        #expect(rig.monitor.writes.contains(DDCProtocol.getVCP(.sharpness)))
    }

    @Test func aWakingMonitorKeepsItsSettings() {
        let rig = Rig(FakeMonitor.null)
        #expect(rig.channel.readAll([.brightness, .sharpness]).values.isEmpty)
        rig.monitor.behave(FakeMonitor.healthy)
        #expect(rig.channel.readAll([.brightness, .sharpness]).values.count == 2)
    }

    /// A failed read between two keys cancels the earlier confirmation.
    @Test func noKeyAfterAnyFailedExchange() throws {
        for answer in [FakeMonitor.garbage, FakeMonitor.null] {
            let rig = Rig()
            try rig.channel.press(.open)
            rig.monitor.behave(answer)
            _ = try? rig.channel.readVCP(.contrast)
            rig.monitor.clear()
            #expect(throws: DDCError.self) { try rig.channel.press(.down) }
            #expect(!rig.monitor.writes.contains { $0[2] == 0xEB })
        }
    }

    /// The reply that ends a trial must not pass for the answer to the key sent after it.
    @Test func aTrialReplyDoesNotConfirmTheKey() throws {
        let rig = Rig()
        _ = try rig.channel.readVCP(.brightness)
        rig.memory.withHealth { $0 = .trial(strike: 0) }
        let replies = FakeClock(), start = replies.now()
        rig.monitor.behave { request in
            replies.sleep(nanoseconds: 1)
            return replies.now() - start == 1 ? FakeMonitor.healthy(request) : FakeMonitor.garbage(request)
        }
        for _ in 0..<5 { _ = try? rig.channel.press(.down) }
        #expect(rig.monitor.writes.filter { $0[2] == 0xEB }.count == 1)
    }

    @Test func aGarbledSettingIsAskedForAgainThenReported() throws {
        let count = FakeClock(), start = count.now()
        let once = Rig { request in
            guard request[2] == 0x12 else { return FakeMonitor.healthy(request) }
            count.sleep(nanoseconds: 1)
            return count.now() - start <= 3 ? FakeMonitor.garbage(request) : FakeMonitor.healthy(request)
        }
        #expect(try once.channel.captureState().missing.isEmpty)
        // Some always fail, first in the list and next to each other. The monitor is still healthy, read after read.
        let bad: Set<UInt8> = [0x0B, 0x0C, 0x12, 0x14]
        let always = Rig { bad.contains($0[2]) ? FakeMonitor.garbage($0) : FakeMonitor.healthy($0) }
        for round in 0..<6 {
            let result = always.channel.readAll([0x0B, 0x0C, 0x10, 0x12, 0x14, 0x16].map { VCPCode($0) })
            #expect(result.isComplete && result.unanswered == Set(bad.map { VCPCode($0) }), "round \(round)")
            #expect(result.values.count == 2 && always.channel.restRemaining == nil)
        }
    }

    /// Only reads without a value in a row write a code off.
    @Test func twoUnrelatedNullsDoNotHideASetting() {
        let rig = Rig()
        for answer in [FakeMonitor.null, FakeMonitor.healthy, FakeMonitor.null, FakeMonitor.healthy] {
            rig.monitor.behave { $0[2] == 0x12 ? answer($0) : FakeMonitor.healthy($0) }
            _ = rig.channel.readAll([.brightness, .contrast])
        }
        #expect(rig.channel.readAll([.brightness, .contrast]).values.count == 2)
    }

    /// The app and `ddc-control` have separate memories but share the arbiter.
    @Test func anotherProcessKnowsAboutKeys() throws {
        let rig = Rig()
        let other = DDCChannel(bus: DDCBus(key: "t", transport: rig.monitor, clock: rig.clock, arbiter: rig.arbiter, memory: .init()), label: "cli")
        let caps = Capabilities(parsing: "(vcp(10 EB))"), edge = EDIDIdentity(vendor: 1, model: 1, serial: 1, name: "Other")
        try rig.channel.press(.open)
        let pressed = rig.monitor.log.last!.end
        rig.monitor.clear()
        _ = other.readAll([.brightness])
        #expect(Double(rig.monitor.log[0].start - pressed) / 1e9 > 4)

        _ = try rig.channel.readVCP(.brightness)
        rig.monitor.behave(FakeMonitor.garbage)
        #expect(throws: DDCError.self) { try other.writeChecked(VCPCode(0xEB), 3, identity: edge, capabilities: caps) }
        rig.monitor.clear()
        #expect(throws: DDCError.self) { try rig.channel.press(.down) }
        #expect(!rig.monitor.writes.contains { $0[2] == 0xEB })
        #expect(throws: DDCError.refused(VCPCode(0xEB), 3)) { try Rig().channel.writeVCP(VCPCode(0xEB), 3) }
    }

    /// A frozen monitor that keeps returning its last good reply is found out by asking something else.
    @Test func aRepeatedReplyIsNotAnAnswer() throws {
        let rig = Rig()
        _ = rig.channel.readAll([.brightness, .contrast])
        try rig.channel.press(.open)
        let stale = FakeMonitor.healthy(DDCProtocol.getVCP(rig.monitor.writes.last![2] == 0x10 ? .brightness : .contrast))
        rig.monitor.behave { _ in stale }
        rig.monitor.clear()
        for _ in 0..<5 { _ = try? rig.channel.press(.down) }
        #expect(rig.monitor.writes.filter { $0[2] == 0xEB }.count == 1)
    }

    /// Some picture modes may have no brightness; the menu keys must still work then.
    @Test func keysWorkWhenBrightnessHasNoValue() throws {
        let rig = Rig { $0[2] == 0x10 ? FakeMonitor.null($0) : FakeMonitor.healthy($0) }
        _ = rig.channel.readAll([.brightness, .contrast])
        for _ in 0..<3 { try rig.channel.press(.down) }
        // Also when it had one until the mode changed.
        let changed = Rig()
        _ = changed.channel.readAll([.brightness, .contrast])
        changed.monitor.behave { $0[2] == 0x10 ? FakeMonitor.null($0) : FakeMonitor.healthy($0) }
        for _ in 0..<3 { try changed.channel.press(.down) }
    }

    /// Captured from healthy monitors on 2026-12-15, some 120 ms after a menu key. What follows the
    /// short frame is left over in the monitor's buffer.
    @Test func aMonitorBusyDrawingItsMenuIsNotAtFault() throws {
        for busy in [[0x6E, 0x83, 0x04, 0x00, 0x00, 0xB9, 0x00, 0x64, 0x00, 0x50, 0x92],
                     [0x6E, 0x80, 0xBE, 0x00, 0xE6, 0xD2, 0xD0, 0xA4, 0x0A, 0xF9, 0xAB]] as [[UInt8]] {
            let rig = Rig()
            _ = rig.channel.readAll([.brightness, .contrast])
            rig.monitor.behave { _ in busy }
            for _ in 0..<5 { #expect(throws: DDCError.busy) { try rig.channel.press(.down) } }
            #expect(rig.monitor.writes.filter { $0[2] == 0xEB }.count == 1)
            #expect(rig.channel.restRemaining == nil)
            rig.monitor.behave(FakeMonitor.healthy)
            try rig.channel.press(.down)
        }
    }

    /// Another setting starts failing, and the slider's own code is the only one left that works.
    @Test func aSliderKeepsWorkingWhenAnotherSettingFails() {
        for bad in [{ @Sendable (_: [UInt8]) in [UInt8](repeating: 0, count: 11) }, FakeMonitor.garbage, FakeMonitor.null] {
            let rig = Rig()
            _ = rig.channel.readAll([.contrast, .brightness])
            rig.monitor.behave { $0[2] == 0x12 ? bad($0) : FakeMonitor.healthy($0) }
            for value in 1...30 { rig.channel.enqueueWrite(.brightness, UInt16(value)); rig.channel.drain() }
            #expect(rig.monitor.writes.filter { $0[1] == 0x03 }.count == 30)
            #expect(rig.channel.restRemaining == nil)
        }
    }

    @Test func theLastSliderValueSurvivesABusyMonitor() {
        let rig = Rig(), clock = rig.clock
        _ = rig.channel.readAll([.brightness, .contrast])
        for value in 1...5 { rig.channel.enqueueWrite(.brightness, UInt16(value)); rig.channel.drain() }
        let ready = clock.now() + 3_000_000_000
        rig.monitor.behave { clock.now() < ready ? FakeMonitor.null($0) : FakeMonitor.healthy($0) }
        rig.channel.enqueueWrite(.brightness, 77)
        rig.channel.drain()
        #expect(rig.monitor.writes.contains(DDCProtocol.setVCP(.brightness, 77)))
    }

    /// Each question after the first gets one attempt, so a monitor that is not ready is not pestered.
    @Test func aNullOnlyMonitorGetsFewQuestions() {
        let rig = Rig()
        _ = rig.channel.readAll([0x0B, 0x0C, 0x10, 0x12, 0x14, 0x16].map { VCPCode($0) })
        rig.monitor.behave(FakeMonitor.null)
        rig.monitor.clear()
        _ = try? rig.channel.press(.down)
        #expect(rig.monitor.writes.count <= 9)
    }

    /// The lock file outlives a restart of the Mac, but the clock starts over.
    @Test func aKeyPressedBeforeARestartHoldsNothingUp() throws {
        let rig = Rig()
        rig.clock.advance(seconds: 20 * 86_400)
        try rig.channel.press(.open)
        let after = FakeClock(), start = after.now()
        let monitor = FakeMonitor(after)
        let channel = DDCChannel(bus: DDCBus(key: "t", transport: monitor, clock: after, arbiter: rig.arbiter, memory: .init()), label: "t3")
        _ = try channel.capabilities()
        #expect(channel.readAll([.brightness]).isComplete)
        try channel.press(.down)
        #expect(after.now() - start < 10_000_000_000)
    }

    /// The codes used for checking may themselves lose their value when the picture mode changes.
    @Test func theControlQuestionMayFailToo() throws {
        let codes = [0x0B, 0x10, 0x12, 0x14, 0x16, 0x18].map { VCPCode($0) }
        let cases: [(answer: @Sendable ([UInt8]) -> [UInt8], bad: Set<UInt8>)] = [
            (FakeMonitor.garbage, [0x10]), (FakeMonitor.garbage, [0x12]), (FakeMonitor.garbage, [0x10, 0x12]),
            (FakeMonitor.null, [0x10, 0x12]), (FakeMonitor.null, [0x10, 0x12, 0x14]),
        ]
        for (answer, bad) in cases {
            let rig = Rig()
            _ = rig.channel.readAll(codes)
            rig.monitor.behave { bad.contains($0[2]) ? answer($0) : FakeMonitor.healthy($0) }
            for _ in 0..<4 {
                #expect(rig.channel.readAll(codes).isComplete, "\(bad)")
                #expect(rig.channel.restRemaining == nil, "\(bad)")
                try rig.channel.press(.down)
                rig.clock.advance(seconds: 10)
            }
        }
    }

    @Test func badCodesBeforeAnythingIsKnown() {
        let bad: Set<UInt8> = [0x14, 0x0C, 0x16]
        let rig = Rig { bad.contains($0[2]) ? FakeMonitor.garbage($0) : FakeMonitor.healthy($0) }
        let result = rig.channel.readAll([0x14, 0x0C, 0x16, 0x18, 0x10].map { VCPCode($0) })
        #expect(result.isComplete && result.values.count == 2)
    }

    /// "Unsupported" is a sound reply as well, and can be repeated just the same.
    @Test func aRepeatedUnsupportedReplyIsNotAnAnswer() throws {
        let unsupported: @Sendable ([UInt8]) -> [UInt8] = { FakeMonitor.reply([0x02, 1, $0[2], 0, 0, 0, 0, 0]) }
        let rig = Rig()
        _ = rig.channel.readAll([.brightness, .contrast])
        rig.monitor.behave { $0[2] == 0x12 ? unsupported($0) : FakeMonitor.healthy($0) }
        for _ in 0..<3 { try rig.channel.press(.down) }
        let last = rig.monitor.writes.last!
        let stale = last[2] == 0x12 ? unsupported(last) : FakeMonitor.healthy(last)
        rig.monitor.behave { _ in stale }
        rig.monitor.clear()
        for _ in 0..<30 { _ = try? rig.channel.press(.down) }
        #expect(rig.monitor.writes.filter { $0[2] == 0xEB }.count <= 1)
    }

    /// Dragging a slider at a monitor that takes every message and answers none.
    @Test func aDragStopsWhenTheMonitorFreezes() {
        let rig = Rig()
        _ = try? rig.channel.readVCP(.brightness)
        rig.monitor.behave { _ in [0x7C, 0x84, 0x03, 0x3A] }
        for value in 0..<40 { rig.channel.enqueueWrite(.brightness, UInt16(value)); rig.channel.drain() }
        #expect(rig.monitor.writes.filter { $0[1] == 0x03 }.count == DDCChannel.unconfirmedWriteLimit)
        #expect(rig.channel.restRemaining != nil)
    }

    @Test func anOldReplyDoesNotVouchForTheMonitor() throws {
        let rig = Rig()
        try rig.channel.press(.open)
        rig.clock.advance(seconds: 11)
        rig.monitor.clear()
        try rig.channel.press(.down)
        #expect(rig.monitor.writes.first?[1] == 0x01)
    }

    @Test func failedWritesCountTowardsARest() {
        let rig = Rig()
        rig.monitor.failWrites(.transport(-1))
        for _ in 0..<3 { _ = try? rig.channel.writeVCP(.brightness, 1) }
        #expect(rig.channel.restRemaining != nil)
    }

    @Test func aFactoryResetAlwaysTriesBothCommandsAndReportsFailure() throws {
        let rig = Rig()
        try rig.channel.resetToFactoryDefaults(capabilities: nil)
        let both = [DDCProtocol.setVCP(.restoreFactoryDefaults, 1), DDCProtocol.setVCP(.restoreColorDefaults, 1)]
        #expect(rig.monitor.writes == both)
        #expect(rig.monitor.log[1].start - rig.monitor.log[0].end >= 3_000_000_000)
        let failing = Rig()
        failing.monitor.failWrites(.transport(-1))
        #expect(throws: DDCError.transport(-1)) { try failing.channel.resetToFactoryDefaults(capabilities: nil) }
        #expect(failing.monitor.writes == both)
    }

    /// The calibrated gains were right; one bad reply must not lead to a colour reset.
    @Test func oneUnreadableGainDoesNotResetTheColours() {
        let rig = Rig(), count = FakeClock(), start = count.now()
        rig.monitor.behave { request in
            guard request[2] == 0x18 else { return FakeMonitor.healthy(request) }
            count.sleep(nanoseconds: 1)
            return count.now() - start <= 6 ? FakeMonitor.garbage(request) : FakeMonitor.healthy(request)
        }
        let report = rig.channel.restore(DisplayState(values: [0x16: 50, 0x18: 50, 0x1A: 50]), allowColorDefaults: true)
        #expect(!report.usedColorDefaults)
        #expect(!rig.monitor.writes.contains(DDCProtocol.setVCP(.restoreColorDefaults, 1)))
    }

    @Test func onlyNullMessagesEndABulkReadEarly() {
        let rig = Rig(FakeMonitor.null)
        let result = rig.channel.readAll((0x10..<0x40).map { VCPCode($0) })
        #expect(!result.isComplete)
        #expect(rig.monitor.writes.count == DDCChannel.nullLimit + 3)
    }

    @Test func restoreWritesNothingItCannotRead() {
        for answer in [FakeMonitor.garbage, FakeMonitor.null] {
            let rig = Rig(answer)
            let report = rig.channel.restore(DisplayState(values: [0x10: 20, 0x16: 151, 0x18: 127, 0x1A: 139]), allowColorDefaults: true)
            #expect(!report.succeeded && !report.usedColorDefaults)
            #expect(!rig.monitor.writes.contains { $0[1] == 0x03 })
        }
    }

    @Test func aFailedModeChangeStillSettles() throws {
        let rig = Rig()
        rig.monitor.failWrites(.transport(-1))
        _ = try? rig.channel.writeVCP(VCPCode(0x60), 0x11)
        rig.monitor.failWrites(nil)
        _ = try rig.channel.readVCP(.brightness)
        let log = rig.monitor.log
        #expect(log[1].start - log[0].end >= 2_500_000_000)
    }

    @Test func aNullMessageDoesNotEndATrial() throws {
        let rig = Rig(FakeMonitor.garbage)
        for _ in 0..<3 { _ = try? rig.channel.readVCP(.brightness) }
        rig.channel.reconnect()
        rig.monitor.behave(FakeMonitor.null)
        rig.monitor.clear()
        for _ in 0..<3 { #expect(throws: DDCError.busy) { try rig.channel.writeVCP(.brightness, 5) } }
        #expect(!rig.monitor.writes.contains { $0[1] == 0x03 })
    }

    @Test func anEchoIsRememberedThroughOtherBadReplies() {
        let count = FakeClock(), start = count.now()
        let rig = Rig { _ in
            count.sleep(nanoseconds: 1)
            return count.now() - start == 2 ? [0x7C, 0x84, 0x03, 0x3A] : FakeMonitor.null([])
        }
        #expect(throws: DDCError.noReply) { try rig.channel.readVCP(.brightness) }
        #expect(rig.channel.restRemaining != nil)
        #expect(!rig.channel.hasAnswered)
    }
}

@Suite struct BusValidation {
    @Test func onlyWellFormedRequestsLeave() {
        for frame in [DDCProtocol.getVCP(.brightness), DDCProtocol.setVCP(.brightness, 0xFFFF), DDCProtocol.capabilitiesRequest(offset: 4000)] {
            #expect(DDCProtocol.isValidRequest(frame))
            #expect(!DDCProtocol.isValidRequest(Array(frame.dropLast())))
            #expect(!DDCProtocol.isValidRequest(frame + [0]))
            for index in frame.indices {
                var damaged = frame
                damaged[index] ^= 0x04
                #expect(!DDCProtocol.isValidRequest(damaged))
            }
        }
        #expect(!DDCProtocol.isValidRequest([]))
        #expect(!DDCProtocol.isValidRequest(DDCProtocol.frame([0x0C])))
    }

    @Test func malformedRepliesAreRejected() {
        let good = FakeMonitor.reply([2, 0, 0x10, 0, 0, 100, 0, 50])
        #expect(DDCProtocol.parseVCPReply(good, for: .brightness) == .value(.init(current: 50, maximum: 100)))
        #expect(DDCProtocol.parseVCPReply(good, for: .contrast) == nil)
        for payload: [UInt8] in [[2, 0, 0x10, 0, 0, 100, 0], [2, 0, 0x10, 0, 0, 100, 0, 50, 0], [2, 7, 0x10, 0, 0, 100, 0, 50], [3, 0, 0x10, 0, 0, 100, 0, 50]] {
            #expect(DDCProtocol.parseVCPReply(FakeMonitor.reply(payload), for: .brightness) == nil)
        }
        for index in good.indices {
            var damaged = good
            damaged[index] ^= 0x20
            #expect(DDCProtocol.parseVCPReply(damaged, for: .brightness) == nil)
        }
        for filler: UInt8 in [0x00, 0xFF] {
            #expect(DDCProtocol.parseVCPReply(.init(repeating: filler, count: 11), for: VCPCode(filler)) == nil)
        }
        #expect(DDCProtocol.isNullMessage([0x6E, 0x80, 0xBE, 0, 0]))
        #expect(!DDCProtocol.isNullMessage([0x6E, 0x80, 0x00]))
        #expect(DDCProtocol.parseCapabilitiesFragment(FakeMonitor.reply([0xE3, 0, 0, 0x28, 0xC3]), expectedOffset: 0) == nil)
    }

    @Test func commandsAreNeverReadAndResetsNeedTheirExactValue() throws {
        let rig = Rig()
        for raw: UInt8 in [0x04, 0x05, 0x08, 0x0F, 0xE9, 0xEB, 0xEC] {
            #expect(throws: DDCError.notReadable(VCPCode(raw))) { try rig.channel.readVCP(VCPCode(raw)) }
        }
        #expect(throws: DDCError.refused(VCPCode(0xEB), 8)) { try rig.channel.writeVCP(VCPCode(0xEB), 8) }
        #expect(throws: DDCError.refused(VCPCode(0xEC), 1)) { try rig.channel.writeVCP(VCPCode(0xEC), 1) }
        #expect(throws: DDCError.refused(.restoreFactoryDefaults, 0)) { try rig.channel.writeVCP(.restoreFactoryDefaults, 0) }
        let caps = Capabilities(parsing: "(vcp(04 08 10 EB EC FF))")
        let dump = try rig.channel.dump(identity: .init(vendor: 0x06b3, model: 1, serial: 1, name: "PA27USD"), capabilities: caps)
        #expect(dump.values.map(\.code) == ["0x10", "0xFF"])
        #expect(rig.monitor.writes.map { $0[2] } == [0x10, 0xFF])
    }

    @Test func commandLineWritesMustBeAdvertisedAndInRange() throws {
        let rig = Rig()
        let caps = Capabilities(parsing: "(vcp(08 10 14(05 06) EC(01 FF)))")
        let edge = EDIDIdentity(vendor: 1, model: 1, serial: 1, name: "Other")
        #expect(throws: DDCError.unsupported(.contrast)) { try rig.channel.writeChecked(.contrast, 1, identity: edge, capabilities: caps) }
        #expect(throws: DDCError.refused(.brightness, 101)) { try rig.channel.writeChecked(.brightness, 101, identity: edge, capabilities: caps) }
        #expect(throws: DDCError.refused(.colorPreset, 7)) { try rig.channel.writeChecked(.colorPreset, 7, identity: edge, capabilities: caps) }
        #expect(throws: DDCError.refused(VCPCode(0xEC), 1)) { try rig.channel.writeChecked(VCPCode(0xEC), 1, identity: edge, capabilities: caps) }
        #expect(!rig.monitor.writes.contains { $0[1] == 0x03 })
        try rig.channel.writeChecked(.brightness, 100, identity: edge, capabilities: caps)
        try rig.channel.writeChecked(.restoreColorDefaults, 1, identity: edge, capabilities: caps)
        #expect(rig.monitor.writes.suffix(1) == [DDCProtocol.setVCP(.restoreColorDefaults, 1)])
    }

    @Test func capabilitiesMustBeCompleteAndUsable() throws {
        #expect(try Rig().channel.capabilities().supports(.contrast))
        #expect(throws: DDCError.noReply) { try Rig { FakeMonitor.reply([0xE3, $0[2], $0[3]]) }.channel.capabilities() }
        // A monitor that never ends its string must not be read for ever.
        let endless = Rig { FakeMonitor.reply([0xE3, $0[2], $0[3]] + [UInt8](repeating: 0x41, count: 32)) }
        #expect(throws: DDCError.noReply) { try endless.channel.capabilities() }
        #expect(endless.monitor.writes.count == 128)
    }
}

@Suite struct HeldKeys {
    /// Plays a sequence to its end, returning what was sent and the pauses between.
    private func run(_ keys: inout OSDKeySequence, from first: OSDCommand?, limit: Int) -> (sent: [OSDCommand], waits: [Int]) {
        var sent: [OSDCommand] = [], waits: [Int] = []
        var next = first
        while let command = next, sent.count < limit {
            sent.append(command)
            switch keys.sent(successfully: true) {
            case .send(let queued): next = queued
            case .wait(let pause): waits.append(pause); next = keys.repeatDue()
            case .idle: next = nil
            }
        }
        return (sent, waits)
    }

    @Test func holdingAnArrowRepeatsAndSpeedsUp() {
        var keys = OSDKeySequence()
        let (sent, waits) = run(&keys, from: keys.press(.up, held: true), limit: 20)
        #expect(sent == .init(repeating: .up, count: 20))
        #expect(waits.first == 350)
        #expect(waits.last == 0)
        #expect(waits == waits.sorted(by: >))
    }

    @Test func lettingGoLeavesNothingQueued() {
        var keys = OSDKeySequence()
        _ = keys.press(.down, held: true)
        _ = keys.sent(successfully: true)
        _ = keys.repeatDue()
        keys.release(.down)
        do { let next = keys.sent(successfully: true); #expect(next == .idle) }
        do { let next = keys.repeatDue(); #expect(next == nil) }
    }

    @Test func menuCommandsDoNotRepeat() {
        var keys = OSDKeySequence()
        for command in [OSDCommand.open, .exit, .select, .back] {
            #expect(run(&keys, from: keys.press(command, held: true), limit: 5).sent == [command])
        }
    }

    @Test func tapsQueueUpToTheLimitInOrder() {
        var keys = OSDKeySequence()
        let first = keys.press(.up)
        for command in [OSDCommand.down, .left, .right, .select, .back] {
            let sentNow = keys.press(command)
            #expect(sentNow == nil)
        }
        #expect(run(&keys, from: first, limit: 10).sent == [.up, .down, .left, .right])
        let now = keys.pressRepeating(.up), second = keys.pressRepeating(.up), third = keys.pressRepeating(.up)
        #expect(now == .up && second == nil && third == nil)
        #expect(run(&keys, from: now, limit: 10).sent == [.up, .up])
    }

    @Test func aFailureOrStopEndsTheHold() {
        var keys = OSDKeySequence()
        _ = keys.press(.up, held: true)
        do { let next = keys.sent(successfully: false); #expect(next == .idle) }
        do { let next = keys.repeatDue(); #expect(next == nil) }
        _ = keys.press(.up, held: true)
        keys.stop()
        do { let next = keys.sent(successfully: true); #expect(next == .idle) }
    }

    @Test func aLostKeyUpCannotRepeatForEver() {
        var keys = OSDKeySequence()
        #expect(run(&keys, from: keys.press(.left, held: true), limit: 10_000).sent.count == OSDKeySequence.repeatLimit + 1)
    }

    /// Held keys still obey the bus: the fastest repeat is the gap after a key.
    @Test func heldKeysKeepTheBusGap() throws {
        let rig = Rig()
        for _ in 0..<50 { try rig.channel.press(.up) }
        #expect(rig.smallestGap >= 50)
        // Never two keys without an answer in between.
        let keys = rig.monitor.writes.indices.filter { rig.monitor.writes[$0][2] == 0xEB }
        #expect(keys.count == 50 && zip(keys, keys.dropFirst()).allSatisfy { $1 - $0 == 2 })
    }
}
