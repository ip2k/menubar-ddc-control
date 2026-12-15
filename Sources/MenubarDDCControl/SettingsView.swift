import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers
import DDCKit

struct SettingsView: View {
    @Bindable var app: AppModel
    let updates: UpdateChecker

    @AppStorage("settingsTab") private var tab = 0

    var body: some View {
        TabView(selection: $tab) {
            DisplaysPane(app: app)
                .tabItem { Label("Displays", systemImage: "display") }
                .tag(0)
            SnapshotsPane(app: app)
                .tabItem { Label("Snapshots", systemImage: "camera.filters") }
                .tag(1)
            GeneralPane(app: app, updates: updates)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(2)
        }
        .frame(minWidth: 760, minHeight: 560)
        .background(Theme.base)
        .toolbarBackground(Theme.base, for: .windowToolbar)
        .toolbarBackground(.visible, for: .windowToolbar)
        .tint(Theme.accent)
    }
}

// MARK: Displays

struct DisplaysPane: View {
    @Bindable var app: AppModel

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack { Text("Displays"); Spacer(); RefreshDisplayButton(app: app) }.padding(.horizontal)
            List(selection: Binding(get: { app.selected?.id }, set: { app.select($0) })) {
                ForEach(app.displays) { model in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.name)
                        LinkBadge(link: model.link)
                    }
                    .padding(.vertical, 3)
                    .tag(Optional(model.id))
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .background(Theme.surface)
            .foregroundStyle(Theme.text)
            }
            .frame(width: 200)
            Divider()
            if let model = app.selected {
                DisplayDetail(app: app, model: model)
            } else {
                ContentUnavailableView("No External Display", systemImage: "display.trianglebadge.exclamationmark",
                                       description: Text("Connect a monitor to adjust it here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

struct DisplayDetail: View {
    let app: AppModel
    let model: DisplayModel
    @State private var importsProfile = false

    var body: some View {
        Form {
            if let message = model.message {
                ThemedSection { NoticeLabel(notice: message) }
            }
            if model.proArt != nil {
                ThemedSection("Physical menu") { OpenOSDButton(app: app) }
            }
            switch model.link {
            case .probing:
                ThemedSection {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Reading the display's capabilities…")
                    }
                }
            case .hardware:
                if let profile = model.proArt {
                    ProArtSettings(model: model, profile: profile)
                } else { hardwareSections }
            case .softwareOnly:
                ThemedSection {
                    Text("No verified DDC/CI reply from this display. Click Refresh to reconnect. If the monitor menu is available, check that DDC/CI is enabled.")
                        .foregroundStyle(Theme.secondaryText)
                } header: {
                    Text("Hardware controls unavailable")
                }
            }
            profileSection
            ThemedSection {
                GPUAdjustments(model: model) { SoftwareSliders(model: model) }
            } header: {
                Text("GPU adjustments")
            } footer: {
                FooterText("Off by default. When on, applied by the graphics card on top of the monitor and the colour profile's calibration. The white point moves from the preset's own white in 10 K steps; D50–D93 are the CIE daylight illuminants. It works on any connection and can dim below the backlight's minimum, but costs contrast, and it lasts only while Menubar DDC Control is running.")
            }
            resetSection
            if model.link == .hardware { DebugSection(model: model) }
            infoSection
        }
        .formStyle(.grouped)
        .themedForm()
        .task(id: model.id) { await model.refresh() }
        .id(model.id)
        .fileImporter(isPresented: $importsProfile, allowedContentTypes: [UTType(filenameExtension: "icc") ?? .data, UTType(filenameExtension: "icm") ?? .data]) { result in
            if case .success(let url) = result {
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                app.importProfile(from: url, for: model)
            }
        }
    }

    @ViewBuilder private var hardwareSections: some View {
        ThemedSection("Picture (monitor, DDC/CI)") {
            if model.supports(.brightness) {
                VCPSlider(model: model, code: .brightness, title: "Brightness", systemImage: "sun.max")
            }
            if model.supports(.contrast) {
                VCPSlider(model: model, code: .contrast, title: "Contrast", systemImage: "circle.lefthalf.filled")
            }
            if model.supports(.sharpness) {
                VCPSlider(model: model, code: .sharpness, title: "Sharpness", systemImage: "rhombus")
            }
        }
        ThemedSection {
            if model.supports(.colorPreset) {
                PresetPicker(model: model)
                if !model.hardwareWhitePoints.isEmpty { HardwareWhitePointPicker(model: model) }
            }
            if DisplayQuickControls.hasGains(model) { GainSliders(model: model) }
        } header: {
            Text("Colour (monitor, DDC/CI)")
        } footer: {
            FooterText("Settings stored in the monitor itself, before any colour profile. To calibrate, choose these first, then profile the display with your colorimeter.")
        }
        if model.supports(.osdLanguage), let languages = model.capabilities?.vcp[.osdLanguage], !languages.isEmpty {
            ThemedSection("On-screen menu") {
                Picker("Language", selection: Binding(
                    get: { UInt8(clamping: model.value(.osdLanguage)) },
                    set: { model.set(.osdLanguage, Int($0)) }
                )) {
                    ForEach(languages, id: \.self) { Text(VCPNames.osdLanguage($0)).tag($0) }
                }
            }
        }
    }

    @ViewBuilder private var profileSection: some View {
        let groups = app.profileGroups(for: model)
        ThemedSection {
            Picker("Profile", selection: Binding(
                get: { model.profile?.url },
                set: { url in
                    guard let url, url != model.profile?.url else { return }
                    app.assign(app.profiles.first { $0.url == url } ?? ICCProfile(url: url, name: ""), to: model)
                }
            )) {
                if !groups.matching.isEmpty {
                    Section("For this display") {
                        ForEach(groups.matching) { Text($0.name).tag(Optional($0.url)) }
                    }
                }
                Section("Other profiles") {
                    ForEach(groups.other) { Text($0.name).tag(Optional($0.url)) }
                }
            }
            HStack {
                Button("Import Profile…") { importsProfile = true }
                Button("Use Factory Profile") { app.assign(nil, to: model) }
                Spacer()
                Button("Open ColorSync Utility") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/ColorSync Utility.app"))
                }
            }
        } header: {
            Text("Colour profile (ICC)")
        } footer: {
            if let path = model.profile?.url.path {
                FooterText(path).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var resetSection: some View {
        ThemedSection {
            RestoreButtons(model: model)
            if let original = app.originals[model.id] {
                Button("Restore Values from When First Seen") { app.restoreOriginal(of: model) }
                    .disabled(model.isBusy)
                    .help("Recorded \(original.state.capturedAt.formatted(date: .abbreviated, time: .shortened)), the first time Menubar DDC Control saw this display")
            }
            if model.advertises(.restoreColorDefaults) {
                Button("Restore Colour Defaults Only") { model.restore(.restoreColorDefaults) }
                    .disabled(model.isBusy)
            }
        } header: {
            Text("Restore")
        } footer: {
            if let launch = model.launchState {
                FooterText("Previous values were read, without changing anything, at \(launch.capturedAt.formatted(date: .omitted, time: .shortened)) when Menubar DDC Control started. Every restore reads each value back and reports any the monitor refused.")
            }
        }
    }

    @ViewBuilder private var infoSection: some View {
        ThemedSection("Information") {
            LabeledContent("Manufacturer", value: "\(model.display.identity.manufacturerID) (\(model.display.identity.vendor))")
            LabeledContent("Model / serial", value: "\(model.display.identity.model) / \(model.display.identity.serial)")
            if let caps = model.capabilities {
                LabeledContent("Controller", value: [caps.model, caps.fields["type"]].compactMap { $0 }.joined(separator: ", "))
                LabeledContent("MCCS version", value: caps.mccsVersion ?? "—")
            }
            if let profile = model.proArt, let code = profile.firmwareCode {
                LabeledContent("Scaler firmware", value: profile.scalerVersion(model.info[code]) ?? "Unavailable")
                Link("ASUS firmware downloads", destination: URL(string: "https://www.asus.com/supportonly/pa27usd/helpdesk_bios/")!)
                    .foregroundStyle(Theme.link)
                Link("MCM103 update guide for Windows", destination: URL(string: "https://dlcdnets.asus.com/pub/ASUS/LCD%20Monitors/PA27USD/PA27USD_FW_OneKey_Update_SOP.pdf?model=PA27USD")!)
                    .foregroundStyle(Theme.link)
            }
            if let refresh = model.info[.verticalFrequency] {
                LabeledContent("Refresh rate", value: String(format: "%.2f Hz", Double(refresh.current) / 100))
            }
            if let technology = model.info[.displayTechnology] {
                LabeledContent("Panel", value: VCPNames.displayTechnology(technology.current))
            }
            if let caps = model.capabilities, !caps.raw.isEmpty {
                DisclosureGroup("Capabilities string") {
                    Text(caps.raw)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

// MARK: Snapshots

struct SnapshotsPane: View {
    @Bindable var app: AppModel
    @State private var newName = ""

    var body: some View {
        Form {
            if let model = app.selected {
                ThemedSection {
                    HStack {
                        TextField("Name", text: $newName, prompt: Text("Evening, Photo editing…"))
                        Button("Save Current Settings") {
                            app.saveSnapshot(named: newName.trimmingCharacters(in: .whitespaces), of: model)
                            newName = ""
                        }
                        .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty || model.link == .probing || (model.proArt != nil && !model.canWrite))
                    }
                } header: {
                    Text("New snapshot of \(model.name)")
                } footer: {
                    if model.proArt != nil { FooterText("Reads the selected ProArt’s current restorable settings and saves them with its colour profile and software adjustment.") } else { FooterText("A snapshot records the monitor's preset, white point, gains, brightness, contrast and sharpness, plus the software adjustment and colour profile.") }
                }
            }
            ThemedSection("Saved") {
                if app.snapshots.isEmpty {
                    Text("No snapshots yet.").foregroundStyle(Theme.secondaryText)
                }
                ForEach(app.snapshots) { snapshot in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(snapshot.name)
                            Text(snapshot.displayName).font(.caption).foregroundStyle(Theme.secondaryText)
                        }
                        Spacer()
                        Button("Apply") { app.apply(snapshot) }
                            .disabled(!app.displays.contains { $0.id == snapshot.displayKey })
                        Button(role: .destructive) {
                            app.snapshots.removeAll { $0.id == snapshot.id }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .accessibilityLabel("Delete \(snapshot.name)")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .themedForm()
    }
}

// MARK: General

struct GeneralPane: View {
    let app: AppModel
    @Bindable var updates: UpdateChecker
    @State private var launchesAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        Form {
            ThemedSection {
                Toggle("Open at login", isOn: $launchesAtLogin)
                    .onChange(of: launchesAtLogin) { _, enabled in
                        do {
                            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                            loginError = nil
                        } catch {
                            loginError = error.localizedDescription
                            launchesAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }
                if let loginError {
                    Text(loginError).font(.caption).foregroundStyle(Theme.gold)
                }
            } footer: {
                FooterText("Software adjustments only apply while the app runs, so opening it at login keeps them in place.")
            }
            ThemedSection {
                Button("Rescan Displays") { app.rescan() }
                Button("Reload Colour Profiles") { app.reloadProfiles() }
            }
            UpdatesSection(updates: updates)
            AboutSection()
        }
        .formStyle(.grouped)
        .themedForm()
    }
}

/// Section footer text, leading-aligned: grouped forms otherwise right-align wrapped footers.
struct FooterText: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Reads every DDC/CI value into a table, saves it as JSON, and writes a saved file back.
struct DebugSection: View {
    let model: DisplayModel
    @State private var pendingLoad: DDCDump?
    @State private var loadError: String?

    var body: some View {
        ThemedSection {
            HStack(spacing: 8) {
                Button("Read All DDC Values") { model.readAllValues() }
                Button("Save as JSON…") { save() }
                    .disabled(model.lastDump == nil)
                Spacer()
                Button("Load JSON and Write Back…") { load() }
            }
            .disabled(model.isBusy)
            if let loadError {
                Text(loadError).font(.caption).foregroundStyle(Theme.gold)
            }
            if let dump = model.lastDump {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                    GridRow {
                        Text("Code"); Text("Name"); Text("Value"); Text("Max"); Text("Written back")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.secondaryText)
                    ForEach(dump.values, id: \.code) { value in
                        GridRow {
                            Text(value.code).monospaced()
                            Text(value.name)
                            Text(String(value.current)).monospacedDigit().gridColumnAlignment(.trailing)
                            Text(String(value.maximum)).monospacedDigit().foregroundStyle(Theme.secondaryText).gridColumnAlignment(.trailing)
                            Image(systemName: value.restorable ? "checkmark" : "minus")
                                .foregroundStyle(value.restorable ? Theme.text : Theme.muted)
                                .accessibilityLabel(value.restorable ? "Written back" : "Read only")
                        }
                        .font(.callout)
                    }
                }
                .textSelection(.enabled)
                if !dump.unanswered.isEmpty {
                    Text("No reply: \(dump.unanswered.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText)
                }
            }
        } header: {
            Text(model.proArt == nil ? "Debug" : "ProArt backup and restore")
        } footer: {
            if model.proArt != nil { FooterText("Read all advertised controls and save a JSON backup. Restore applies the supported settings and checks each reply. Commands and diagnostic values are for reference.") } else { FooterText("Reading changes nothing. Loading a file writes back only the settings marked ✓ (preset, gains, brightness, contrast, sharpness, menu language) in the same verified order as Restore, and only onto the same monitor model. Read-only values such as the refresh rate are recorded for reference.") }
        }
        .confirmationDialog(pendingLoad.map { "Write \($0.restorableState.values.count) settings to \(model.name)?" } ?? "",
                            isPresented: Binding(get: { pendingLoad != nil }, set: { if !$0 { pendingLoad = nil } })) {
            Button("Write Back") {
                if let dump = pendingLoad { model.writeBack(dump) }
                pendingLoad = nil
            }
        } message: {
            if let dump = pendingLoad {
                Text("From a file saved \(dump.capturedAt.formatted(date: .abbreviated, time: .shortened)). Each value is read back afterwards, and any the monitor refuses are listed.")
            }
        }
    }

    private func save() {
        guard let dump = model.lastDump, let data = try? DDCDump.encoder.encode(dump) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        let stamp = dump.capturedAt.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)).replacingOccurrences(of: ":", with: "")
        panel.nameFieldStringValue = "\(model.name) DDC \(stamp).json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try data.write(to: url) } catch { loadError = "Couldn't save: \(error.localizedDescription)" }
    }

    private func load() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            pendingLoad = try DDCDump.decoder.decode(DDCDump.self, from: Data(contentsOf: url))
            loadError = nil
        } catch {
            loadError = "That isn't a Menubar DDC Control DDC file: \(error.localizedDescription)"
        }
    }
}

struct UpdatesSection: View {
    @Bindable var updates: UpdateChecker

    var body: some View {
        ThemedSection {
            Toggle("Check for updates automatically (weekly)", isOn: $updates.checksAutomatically)
            HStack(spacing: 12) {
                Button("Check Now") { Task { await updates.check(userInitiated: true) } }
                    .disabled(updates.status == .checking)
                statusText
                Spacer()
            }
            if let last = updates.lastChecked {
                LabeledContent("Last checked", value: last.formatted(date: .abbreviated, time: .shortened))
            }
        } header: {
            Text("Updates")
        } footer: {
            FooterText("Asks GitHub for the latest release of \(UpdateChecker.repository). Nothing is downloaded or installed without you choosing to\(UpdateChecker.installedWithHomebrew ? "; this copy came from Homebrew, so updates use brew upgrade" : "").")
        }
    }

    @ViewBuilder private var statusText: some View {
        switch updates.status {
        case .idle: EmptyView()
        case .checking: ProgressView().controlSize(.small)
        case .upToDate: Text("You're up to date.").foregroundStyle(Theme.secondaryText)
        case .available(let version): Text("Version \(version) is available.")
        case .failed(let reason): Text("Couldn't check: \(reason)").foregroundStyle(Theme.gold)
        }
    }
}

/// Exactly which build this is: the values scripts/build-app.sh stamped into Info.plist.
struct AboutSection: View {
    private let info = Bundle.main.infoDictionary ?? [:]

    var body: some View {
        ThemedSection("About") {
            LabeledContent("Version", value: "\(string("CFBundleShortVersionString")) (build \(string("CFBundleVersion")))")
            LabeledContent("Commit") {
                let commit = string("DDCGitCommit")
                HStack(spacing: 6) {
                    if commit.count == 40, let url = URL(string: "https://github.com/\(UpdateChecker.repository)/commit/\(commit)") {
                        Link(String(commit.prefix(12)), destination: url).monospaced().tint(Theme.link)
                    } else {
                        Text(commit).monospaced()
                    }
                    if info["DDCGitDirty"] as? Bool == true {
                        Text("+ local changes").foregroundStyle(Theme.secondaryText)
                    }
                }
                .textSelection(.enabled)
            }
            LabeledContent("Built", value: "\(string("DDCBuildDate")), \(string("DDCBuildOrigin"))")
            LabeledContent("Source") {
                Link("github.com/\(UpdateChecker.repository)", destination: URL(string: "https://github.com/\(UpdateChecker.repository)")!)
                    .tint(Theme.link)
            }
            LabeledContent("Licence", value: "MIT")
            Text("Not affiliated with or endorsed by CORSAIR. XENEON is a trademark of CORSAIR MEMORY, Inc.")
                .font(.caption)
                .foregroundStyle(Theme.secondaryText)
        }
    }

    private func string(_ key: String) -> String {
        (info[key] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "unknown (development build)"
    }
}
