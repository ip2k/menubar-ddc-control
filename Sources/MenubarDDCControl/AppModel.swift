import AppKit
import CoreGraphics
import Foundation
import Observation
import DDCKit

/// Every external display, the installed ICC profiles, saved snapshots, and the gamma
/// baselines that software colour is applied on top of.
@MainActor @Observable
final class AppModel {
    var displays: [DisplayModel] = []
    var selectedID: String?
    @ObservationIgnored lazy var remote = ProArtRemote(app: self)
    var profiles: [ICCProfile] = []
    var snapshots: [Snapshot] = [] {
        didSet { save(snapshots, forKey: Keys.snapshots) }
    }

    /// Each display's ramp as ColorSync loaded it (including any calibration curve).
    @ObservationIgnored private var baselines: [CGDirectDisplayID: GammaRamp] = [:]
    /// Whether this process has changed any gamma table; until then nothing needs restoring.
    @ObservationIgnored private var gammaTouched = false
    @ObservationIgnored private var screensAsleep = false
    /// The channels were closed for sleep, so the next scan must open new ones.
    @ObservationIgnored private var needsReconnect = false
    @ObservationIgnored private var connections: Set<UInt64> = []
    @ObservationIgnored private var rescanTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    /// Each display's settings the first time this app ever saw it; never overwritten.
    var originals: [String: OriginalState] = [:] {
        didSet { save(originals, forKey: Keys.originals) }
    }

    struct OriginalState: Codable, Equatable {
        var state: DisplayState
        var profilePath: String?
    }

    private enum Keys {
        static let snapshots = "snapshots"
        static let originals = "originals"
        static func software(_ key: String) -> String { "software.\(key)" }
    }

    init() {
        Self.migrateSettingsFromOldBundleID()
        snapshots = load([Snapshot].self, forKey: Keys.snapshots) ?? []
        originals = load([String: OriginalState].self, forKey: Keys.originals) ?? [:]
        selectedID = UserDefaults.standard.string(forKey: "selectedDisplay")
        rescan()
        reloadProfiles()
        _ = remote
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.scheduleRescan() }
        })
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.screensSlept() }
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.screensAsleep = false
                self?.scheduleRescan()
            }
        })
    }

    var selected: DisplayModel? {
        selectedID.map { id in displays.first { $0.id == id } } ?? displays.first
    }

    // MARK: Displays

    /// Nothing is sent to a sleeping monitor; waking reconnects.
    private func screensSlept() {
        screensAsleep = true
        needsReconnect = true
        rescanTask?.cancel()
        remote.invalidateConnection()
        for model in displays { model.suspend() }
    }

    func scheduleRescan() {
        rescanTask?.cancel()
        guard !screensAsleep else { return }
        rescanTask = Task {
            // Display changes arrive in bursts, and a monitor that is syncing to a new mode
            // should not be asked for dozens of settings meanwhile.
            try? await Task.sleep(for: .seconds(3))
            while displays.contains(where: \.isBusy), !Task.isCancelled { try? await Task.sleep(for: .seconds(1)) }
            guard !Task.isCancelled else { return }
            // macOS posts the same notification when HDR headroom changes, which can be many times
            // a minute. Only a real change is a reason to talk to the monitors.
            if !needsReconnect, DisplayDirectory.connections() == connections { rebaseline() } else { rescan() }
        }
    }

    func select(_ id: String?) {
        guard let id, id != selectedID else { return }
        selectedID = id
        UserDefaults.standard.set(id, forKey: "selectedDisplay")
        reconnectSelected()
    }

    /// Rescan the services without touching the GPU ramps. Only the requested display needs probing.
    func reconnectSelected() {
        let key = selected?.id ?? selectedID
        rescan(reconnecting: key)
    }

    func rescan(reconnecting key: String? = nil) {
        // Replacing a connection would cut a restore or reset off half-way.
        if displays.contains(where: { $0.isBusy && (key == nil || key == $0.id) }) {
            if key == nil {
                needsReconnect = true
                scheduleRescan()
            }
            return
        }
        remote.invalidateConnection()
        if key == nil {
            connections = DisplayDirectory.connections()
            needsReconnect = false
        }
        var next: [DisplayModel] = []
        for display in DisplayDirectory.externalDisplays() where Self.debugShows(display) {
            let model: DisplayModel
            if let existing = displays.first(where: { $0.id == display.persistentKey }) {
                if key == nil || key == existing.id { existing.replace(display: display) }
                // Asked for, or a real change of connection: one careful attempt even if it was being rested.
                if key == nil || key == existing.id { display.ddc?.reconnect() }
                model = existing
            } else {
                let software = load(SoftwareAdjustment.self, forKey: Keys.software(display.persistentKey)) ?? .identity
                // It may have been power-cycled after it stopped answering.
                display.ddc?.reconnect()
                model = DisplayModel(display: display, name: Self.screenName(display.id) ?? display.name, software: software, app: self)
            }
            model.profile = ICCProfiles.current(for: model.displayID)
            next.append(model)
            if key == nil || key == model.id || !displays.contains(where: { $0 === model }) { Task { await model.probe() } }
        }
        for gone in displays where !next.contains(where: { $0 === gone }) { gone.display.ddc?.invalidate() }
        displays = next
        if selectedID == nil { selectedID = next.first?.id }
        if key == nil { rebaseline() }
    }

    /// `--debug-only <name>` limits the app to matching displays, for screenshots.
    private static func debugShows(_ display: ExternalDisplay) -> Bool {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--debug-only"), index + 1 < arguments.count else { return true }
        return display.name.localizedCaseInsensitiveContains(arguments[index + 1])
    }

    private static func screenName(_ id: CGDirectDisplayID) -> String? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }?.localizedName
    }

    // MARK: Software colour

    /// Captures every display's ColorSync ramp and re-applies software adjustments on top.
    /// Runs after anything that makes ColorSync reload ramps: reconnects, wake, profile changes.
    private func rebaseline() {
        if gammaTouched { SoftwareColor.restoreAll() }
        baselines = [:]
        for model in displays {
            baselines[model.displayID] = SoftwareColor.currentRamp(of: model.displayID)
        }
        gammaTouched = false
        for model in displays where !model.software.isIdentity { applySoftware(model) }
    }

    private func applySoftware(_ model: DisplayModel) {
        guard let baseline = baselines[model.displayID] ?? SoftwareColor.currentRamp(of: model.displayID) else { return }
        baselines[model.displayID] = baseline
        SoftwareColor.apply(baseline.applying(model.software), to: model.displayID)
        gammaTouched = true
    }

    func softwareChanged(_ model: DisplayModel) {
        save(model.software, forKey: Keys.software(model.id))
        applySoftware(model)
    }

    // MARK: ICC profiles

    func reloadProfiles() {
        Task {
            profiles = await Task.detached { ICCProfiles.installedDisplayProfiles() }.value
        }
    }

    /// Profiles that name this display come first; macOS also generates one per display it has seen.
    func profileGroups(for model: DisplayModel) -> (matching: [ICCProfile], other: [ICCProfile]) {
        var all = profiles
        if let current = model.profile, !all.contains(where: { $0.url == current.url }) { all.append(current) }
        let matches = { (p: ICCProfile) in
            p.name.localizedCaseInsensitiveContains(model.name) || p.url.lastPathComponent.localizedCaseInsensitiveContains(model.name)
        }
        return (all.filter(matches), all.filter { !matches($0) })
    }

    func assign(_ profile: ICCProfile?, to model: DisplayModel) {
        guard ICCProfiles.assign(profile, to: model.displayID) else {
            model.message = .problem("ColorSync refused the profile")
            return
        }
        Task {
            // ColorSync loads the new profile's calibration curve asynchronously.
            try? await Task.sleep(for: .milliseconds(500))
            model.profile = ICCProfiles.current(for: model.displayID)
            rebaseline()
        }
    }

    func importProfile(from url: URL, for model: DisplayModel) {
        do {
            let installed = try ICCProfiles.install(fileAt: url)
            assign(ICCProfile(url: installed, name: installed.deletingPathExtension().lastPathComponent), to: model)
            reloadProfiles()
        } catch {
            model.message = .problem("Couldn't install the profile: \(error.localizedDescription)")
        }
    }

    // MARK: Original state

    func recordOriginal(_ state: DisplayState, profile: ICCProfile?, for model: DisplayModel) {
        guard originals[model.id] == nil else { return }
        originals[model.id] = OriginalState(state: state, profilePath: profile?.url.path)
    }

    func restoreOriginal(of model: DisplayModel) {
        guard let original = originals[model.id] else { return }
        let profile = original.profilePath.map { ICCProfile(url: URL(fileURLWithPath: $0), name: "") }
        let date = original.state.capturedAt.formatted(date: .abbreviated, time: .shortened)
        model.restore(to: original.state, profile: profile, software: .identity.withReference(model.software.referenceWhitePoint),
                      label: "when first seen (\(date))")
    }

    // MARK: Snapshots

    func saveSnapshot(named name: String, of model: DisplayModel) {
        if let profile = model.proArt {
            model.captureProArtSnapshot(named: name, profile: profile)
        } else { snapshots.append(model.snapshot(named: name)) }
    }

    func apply(_ snapshot: Snapshot) {
        displays.first { $0.id == snapshot.displayKey }?.apply(snapshot)
    }

    func snapshots(for model: DisplayModel) -> [Snapshot] {
        snapshots.filter { $0.displayKey == model.id }
    }

    // MARK: Persistence

    /// The app was called "Xeneon Control" (com.ip2k.XeneonControl) before its first public
    /// release. Copy that version's settings once, so snapshots and first-seen originals survive.
    private static func migrateSettingsFromOldBundleID() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "migratedFromXeneonControl"),
              let old = UserDefaults(suiteName: "com.ip2k.XeneonControl")?.dictionaryRepresentation() else { return }
        for (key, value) in old where key == Keys.snapshots || key == Keys.originals || key.hasPrefix("software.")
            || key == "showsGPUAdjustments" {
            if defaults.object(forKey: key) == nil { defaults.set(value, forKey: key) }
        }
        defaults.set(true, forKey: "migratedFromXeneonControl")
    }

    private func save<T: Encodable>(_ value: T, forKey key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key)
    }

    private func load<T: Decodable>(_ type: T.Type, forKey key: String) -> T? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }
}
