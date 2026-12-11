import AppKit
import DDCKit
import SwiftUI

@MainActor @Observable
final class ProArtRemote {
    private weak var app: AppModel?
    @ObservationIgnored private var window: NSWindow?
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private let shortcut = GlobalShortcut()
    @ObservationIgnored private let bus = DispatchQueue(label: "MenubarDDCControl.OSD")
    @ObservationIgnored private var session = Operation()
    var recording = false
    var shortcutTitle = "Set Shortcut…"
    var feedback = ""

    init(app: AppModel) {
        self.app = app
        let saved = UserDefaults.standard.data(forKey: "proArtOpenShortcut")
        let choice = saved.flatMap { try? JSONDecoder().decode(Shortcut.self, from: $0) } ?? .initial
        if shortcut.install(choice) { shortcutTitle = choice.label }
        shortcut.pressed = { [weak self] in
            guard let self, self.app?.selected?.proArt != nil, !self.recording else { return }
            self.show()
            self.send(.open)
        }
    }

    func show() {
        guard let app else { return }
        if window == nil {
            let view = NSHostingView(rootView: ProArtPad(app: app, remote: self))
            let panel = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                                 styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            panel.contentView = view
            panel.title = "ProArt OSD Remote"
            panel.isReleasedWhenClosed = false
            panel.center()
            window = panel
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, window.isKeyWindow,
                      event.window === window else { return event }
                return self.handle(event)
            }
        }
        feedback = ""
        recording = false
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func invalidateConnection() {
        session.cancel()
        session = Operation()
        feedback = ""
    }

    func send(_ command: OSDCommand) {
        guard let model = app?.selected, model.proArt != nil, let channel = model.display.ddc,
              !model.isBusy else { return }
        let session = self.session
        bus.async { [weak self] in
            guard !session.isCancelled else { return }
            let message: String
            do {
                try channel.writeVCP(VCPCode(0xeb), command.rawValue)
                message = "\(command.title) requested."
            } catch { message = "DDC write failed: \(error)" }
            Task { @MainActor [weak self] in
                guard self?.app?.selected === model, model.display.ddc === channel else { return }
                self?.feedback = message
            }
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        if recording {
            if event.keyCode == 53 { recording = false; return nil }
            guard let choice = Shortcut(event: event), shortcut.install(choice) else {
                feedback = "Choose an available shortcut with Control, Option or Command."
                return nil
            }
            UserDefaults.standard.set(try? JSONEncoder().encode(choice), forKey: "proArtOpenShortcut")
            shortcutTitle = choice.label
            recording = false
            feedback = "Shortcut saved."
            return nil
        }
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return event }
        let keys: [UInt16: OSDCommand] = [46: .open, 7: .exit, 53: .back, 51: .back, 36: .select,
                                          76: .select, 123: .left, 124: .right, 125: .down, 126: .up]
        guard let command = keys[event.keyCode] else { return event }
        if !event.isARepeat { send(command) }
        return nil
    }
}

struct OpenOSDButton: View {
    let app: AppModel
    var body: some View {
        Button("Show OSD Remote…") { app.remote.show() }
            .help("Open the keypad for the selected ProArt monitor")
    }
}

private struct ProArtPad: View {
    let app: AppModel
    @Bindable var remote: ProArtRemote

    private func key(_ command: OSDCommand, _ symbol: String) -> some View {
        Button { remote.send(command) } label: {
            Image(systemName: symbol).frame(width: 44, height: 32)
        }
        .accessibilityLabel(command.title).help(command.title)
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Picker("Monitor", selection: Binding(get: { app.selected?.id }, set: {
                    app.select($0)
                    remote.feedback = ""
                })) {
                    if app.selected?.proArt == nil { Text("Choose a ProArt").tag(app.selected?.id) }
                    ForEach(app.displays.filter { $0.proArt != nil }) { Text($0.name).tag(Optional($0.id)) }
                }
                RefreshDisplayButton(app: app)
            }
            Group {
                Button("Open Menu") { remote.send(.open) }.buttonStyle(.borderedProminent)
                VStack(spacing: 6) {
                    key(.up, "chevron.up")
                    HStack { key(.left, "chevron.left"); key(.select, "return"); key(.right, "chevron.right") }
                    key(.down, "chevron.down")
                }
                HStack {
                    Button("Back (Esc)") { remote.send(.back) }
                    Button("Exit OSD (X)") { remote.send(.exit) }
                }
            }
            .disabled(app.selected?.proArt == nil || app.selected?.display.ddc == nil || app.selected?.isBusy == true)
            HStack {
                Text("Global open shortcut")
                Spacer()
                Button(remote.recording ? "Cancel recording" : remote.shortcutTitle) { remote.recording.toggle() }
            }
            let status = app.selected?.link == .hardware ? "Monitor answered DDC." :
                (app.selected?.link == .probing ? "Checking DDC…" : "No verified DDC reply.")
            VStack(alignment: .leading, spacing: 4) {
                Text(status)
                if remote.recording { Text("Press a shortcut, or Esc to cancel.") }
                else if !remote.feedback.isEmpty { Text(remote.feedback) }
            }
            .foregroundStyle(Theme.secondaryText)
            .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
        }
        .padding(20).frame(width: 350).foregroundStyle(Theme.text).tint(Theme.accent).background(Theme.base)
        .onChange(of: app.selected?.id) { remote.feedback = ""; remote.recording = false }
    }
}
