import AppKit
import Carbon

struct Shortcut: Codable, Equatable {
    var code: UInt32
    var modifiers: UInt32
    var label: String
    static let initial = Shortcut(code: UInt32(kVK_ANSI_M), modifiers: UInt32(controlKey | optionKey), label: "⌃⌥M")

    init(code: UInt32, modifiers: UInt32, label: String) {
        self.code = code
        self.modifiers = modifiers
        self.label = label
    }

    init?(event: NSEvent) {
        let flags = event.modifierFlags
        guard !flags.intersection([.command, .control, .option]).isEmpty,
              let character = event.charactersIgnoringModifiers?.uppercased(), character.count == 1,
              character.rangeOfCharacter(from: .alphanumerics) != nil else { return nil }
        let pairs: [(NSEvent.ModifierFlags, Int, String)] = [
            (.control, controlKey, "⌃"), (.option, optionKey, "⌥"),
            (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")
        ]
        let used = pairs.filter { flags.contains($0.0) }
        self.init(code: UInt32(event.keyCode), modifiers: UInt32(used.reduce(0) { $0 | $1.1 }),
                  label: used.map { $0.2 }.joined() + character)
    }
}

final class GlobalShortcut {
    private var reference: EventHotKeyRef?
    private var handler: EventHandlerRef?
    var pressed: () -> Void = {}
    private(set) var current: Shortcut?

    init() {
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                id.signature == 0x4F534452 && id.id == 1 else { return OSStatus(eventNotHandledErr) }
            Unmanaged<GlobalShortcut>.fromOpaque(context).takeUnretainedValue().pressed()
            return noErr
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    func install(_ shortcut: Shortcut) -> Bool {
        if current == shortcut { return true }
        var replacement: EventHotKeyRef?
        let id = EventHotKeyID(signature: 0x4F534452, id: 1)
        guard handler != nil, RegisterEventHotKey(shortcut.code, shortcut.modifiers, id,
               GetApplicationEventTarget(), 0, &replacement) == noErr else { return false }
        if let reference { UnregisterEventHotKey(reference) }
        reference = replacement
        current = shortcut
        return true
    }

    deinit {
        if let reference { UnregisterEventHotKey(reference) }
        if let handler { RemoveEventHandler(handler) }
    }
}
