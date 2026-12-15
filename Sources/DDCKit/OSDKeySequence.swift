import Foundation

/// Decides when the next key of the monitor's on-screen menu goes out.
///
/// The monitor takes single key presses only, so holding an arrow is a series of them. One
/// press is in flight at a time and the next starts when it has finished: a slow monitor
/// slows the repeat down, and letting go leaves nothing queued.
///
///     state \ event   tap            hold            sent            repeat due   release / stop
///     idle            send           send, held      —               —            —
///     sending         queue (max 3)  queue, held     next, or wait   —            finish this one
///     waiting         send           send, held      —               send         idle
public struct OSDKeySequence: Sendable {
    public enum Next: Equatable, Sendable {
        case send(OSDCommand)
        case wait(milliseconds: Int)
        case idle
    }

    static let queueLimit = 3
    /// Long enough that a tap is never taken for a hold.
    static let firstRepeat = 350
    static let slowRepeats = 6
    static let slowRepeat = 120
    /// Then as fast as the monitor answers after each key, about six a second at best.
    static let fastRepeat = 0
    /// A key-up that never arrives cannot drive the menu for ever.
    static let repeatLimit = 600

    private var isSending = false
    private var queued: [OSDCommand] = []
    private var held: OSDCommand?
    private var repeats = 0

    public init() {}

    public static func canHold(_ command: OSDCommand) -> Bool { [.up, .down, .left, .right].contains(command) }

    /// Returns the command to send now, or nil when it has to wait or is dropped.
    public mutating func press(_ command: OSDCommand, held isHeld: Bool = false) -> OSDCommand? {
        held = isHeld && Self.canHold(command) ? command : nil
        repeats = 0
        guard isSending else {
            isSending = true
            return command
        }
        if queued.count < Self.queueLimit { queued.append(command) }
        return nil
    }

    /// A press from a button that repeats by itself while held. One may wait, so that two quick
    /// clicks both count; the rest are dropped, so at most one step follows the release.
    public mutating func pressRepeating(_ command: OSDCommand) -> OSDCommand? { queued.isEmpty ? press(command) : nil }

    public mutating func sent(successfully: Bool) -> Next {
        isSending = false
        guard successfully else {
            stop()
            return .idle
        }
        if !queued.isEmpty {
            isSending = true
            return .send(queued.removeFirst())
        }
        guard held != nil, repeats < Self.repeatLimit else { return .idle }
        return .wait(milliseconds: repeats == 0 ? Self.firstRepeat : repeats <= Self.slowRepeats ? Self.slowRepeat : Self.fastRepeat)
    }

    public mutating func repeatDue() -> OSDCommand? {
        guard !isSending, let held else { return nil }
        isSending = true
        repeats += 1
        return held
    }

    public mutating func release(_ command: OSDCommand) { if held == command { held = nil } }

    public mutating func stop() {
        held = nil
        queued.removeAll()
    }
}
