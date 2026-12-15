import CoreGraphics
import Foundation
import Observation
import SwiftUI
import DDCKit

/// One external display: its hardware controls (DDC/CI), software colour and ICC profile,
/// and the state it was in when the app launched.
@MainActor @Observable
final class DisplayModel: Identifiable {
    enum Link: Equatable {
        case probing
        case hardware
        /// The connection carries no DDC/CI (e.g. the M1-generation built-in HDMI port).
        case softwareOnly
    }

    /// Controls read on every refresh.
    static let liveCodes: [VCPCode] = [
        .brightness, .contrast, .sharpness, .colorPreset, .colorTemperatureIncrement,
        .colorTemperatureRequest, .redGain, .greenGain, .blueGain, .osdLanguage,
    ]
    /// Read-only facts, read once per probe.
    static let infoCodes: [VCPCode] = [.verticalFrequency, .displayTechnology, .controllerManufacturer, .vcpVersion]
    static let gainCodes: [VCPCode] = [.redGain, .greenGain, .blueGain]
    /// Writing a preset can reset temperature and gains, so they are written after it.
    static let snapshotOrder: [VCPCode] = [
        .colorPreset, .colorTemperatureRequest, .redGain, .greenGain, .blueGain, .brightness, .contrast, .sharpness,
    ]

    private(set) var display: ExternalDisplay
    let name: String
    /// The display's persistent key; a replacement `display` always has the same one.
    let id: String
    var link: Link = .probing
    var capabilities: Capabilities?
    var readings: [VCPCode: VCPReading] = [:]
    var info: [VCPCode: VCPReading] = [:]
    var message: Notice?
    var profile: ICCProfile?
    /// A restore or reset is running; controls are disabled meanwhile.
    var isBusy = false
    /// The last full read of every advertised VCP code (Debug section).
    var lastDump: DDCDump?
    /// Codes the monitor accepted a write for without changing (the Edge's RGB gains).
    var ignoredCodes: Set<VCPCode> = []
    var software: SoftwareAdjustment {
        didSet { if software != oldValue { app?.softwareChanged(self) } }
    }

    /// Hardware settings read before this launch wrote anything. Writes are refused until it exists.
    private(set) var launchState: DisplayState?
    private(set) var launchProfile: ICCProfile?

    @ObservationIgnored weak var app: AppModel?
    @ObservationIgnored private var editedAt: [VCPCode: Date] = [:]
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshCoversEverything = false
    @ObservationIgnored private var suspendsWhenDone = false
    @ObservationIgnored private var probeRetries = 0
    static let probeRetryLimit = 3
    /// Seconds before each further probe. Tests shorten it.
    @ObservationIgnored var probeRetryDelay: (Int) -> Double = { 5 * pow(2, Double($0)) }
    @ObservationIgnored private var rereadTask: Task<Void, Never>?
    @ObservationIgnored private var verifyTasks: [VCPCode: Task<Void, Never>] = [:]

    var displayID: CGDirectDisplayID { display.id }

    init(display: ExternalDisplay, name: String, software: SoftwareAdjustment, app: AppModel?) {
        self.display = display
        id = display.persistentKey
        self.name = name
        self.software = software
        self.app = app
        profile = ICCProfiles.current(for: display.id)
        launchProfile = profile
        if display.quirks.ignoresGainWrites { ignoredCodes.formUnion(Self.gainCodes) }
        configureChannel()
    }

    var proArt: ProArtProfile? { ProArtProfile(identity: display.identity, capabilities: capabilities) }

    /// Capabilities are kept: they belong to the monitor, and reading them takes some thirty exchanges.
    func replace(display newDisplay: ExternalDisplay) {
        display.ddc?.invalidate()
        refreshTask = nil
        rereadTask?.cancel()
        verifyTasks.values.forEach { $0.cancel() }
        readings.removeAll()
        lastDump = nil
        info.removeAll()
        // Such a message was about the old connection.
        if link == .softwareOnly { message = nil }
        link = .probing
        suspendsWhenDone = false
        probeRetries = 0
        display = newDisplay
        configureChannel()
    }

    private func configureChannel() {
        display.ddc?.onWriteError = { [weak self] code, error in
            Task { @MainActor in self?.writeFailed(code, error) }
        }
    }

    /// The value may never have been sent, so reading the old one back does not mean that the
    /// monitor ignores the control.
    private func writeFailed(_ code: VCPCode, _ error: DDCError) {
        verifyTasks[code]?.cancel()
        guard let ddc = display.ddc, isCurrent(ddc) else { return }
        if ddc.restRemaining != nil { return stopUsingHardware() }
        message = .problem("Couldn't set \(code): \(error)")
        editedAt[code] = nil
        scheduleReread()
    }

    // MARK: Reading

    func supports(_ code: VCPCode) -> Bool {
        if let capabilities, !capabilities.vcp.isEmpty { return capabilities.supports(code) && readings[code] != nil }
        return readings[code] != nil
    }

    /// For write-only commands (the restore codes), which never produce a reading.
    func advertises(_ code: VCPCode) -> Bool {
        capabilities?.supports(code) ?? false
    }

    /// Finds out whether the monitor answers, then reads its settings.
    ///
    ///     first answer                     retries left            none left
    ///     sound, or it has capabilities    read the settings       read the settings
    ///     null: there, but not ready       .softwareOnly, retry    read the settings
    ///     ProArt without capabilities      .softwareOnly, retry    read the settings
    ///     garbled or refused               .softwareOnly; retry if it answered before
    ///     displays went to sleep           stay .probing until the rescan after waking
    ///
    /// What is read here becomes the state that Restore Previous Values goes back to, so a read
    /// that was cut short is not used.
    func probe() async {
        guard let ddc = display.ddc else {
            link = .softwareOnly
            return
        }
        link = .probing
        let known = capabilities
        let (caps, failure) = await Task.detached { () -> (Capabilities?, DDCError?) in
            do {
                try ddc.confirmAnswering()
                return (known ?? (try? ddc.capabilities()), nil)
            } catch {
                // Brightness may be the one thing a monitor we know nothing about does not answer.
                if known == nil, let caps = try? ddc.capabilities() { return (caps, nil) }
                return (known, error as? DDCError ?? .noReply)
            }
        }.value
        guard isCurrent(ddc) else { return }
        capabilities = caps
        if probeRetries < Self.probeRetryLimit, failure == .busy || (failure == nil && proArt != nil && caps == nil) {
            return retryLater()
        }
        guard failure == nil || failure == .busy else { return retryLater(only: ddc.hasAnswered) }
        // Read-only, and before `link` becomes `.hardware`, so nothing can have been written yet.
        guard await readSettings(settingCodes, from: ddc), !readings.isEmpty else {
            guard isCurrent(ddc) else { return }
            if probeRetries >= Self.probeRetryLimit, ddc.restRemaining == nil, ddc.hasAccepted {
                message = .problem("\(name) answers, but gives no values for its settings. Click Refresh to try again.")
            }
            return retryLater()
        }
        probeRetries = 0
        if launchState == nil {
            let restorable = proArt?.settings ?? DisplayState.restorableCodes
            let state = DisplayState(values: Dictionary(uniqueKeysWithValues: restorable.compactMap { code in
                readings[code].map { (code.rawValue, $0.current) }
            }))
            if !state.values.isEmpty {
                launchState = state
                app?.recordOriginal(state, profile: launchProfile, for: self)
            }
        }
        link = .hardware
        message = nil
        var infoCodes = Self.infoCodes.filter { caps?.supports($0) ?? true }
        if let firmware = proArt?.firmwareCode, caps?.supports(firmware) ?? true { infoCodes.append(firmware) }
        let facts = await Task.detached { [infoCodes] in ddc.readAll(infoCodes) }.value
        guard isCurrent(ddc) else { return }
        info = facts.values
        if ddc.restRemaining != nil { stopUsingHardware() }
    }

    /// Whether `ddc` is still this display's connection, and open.
    private func isCurrent(_ ddc: DDCChannel) -> Bool { display.ddc === ddc && !ddc.isClosed }

    private func retryLater(only condition: Bool = true) {
        stopUsingHardware()
        if condition { retryProbe() }
    }

    /// The monitor is being rested after invalid replies, or never answered.
    func stopUsingHardware() {
        link = .softwareOnly
        // A connection that refuses every message, like the M1's HDMI port, is not a frozen monitor,
        // even when the same monitor answered over another cable.
        if let ddc = display.ddc, ddc.restRemaining != nil, ddc.hasAnswered, ddc.hasAccepted {
            message = .problem("\(name) stopped giving valid replies, so it is being left alone. If its menu is frozen, switch the monitor off and on at its power switch, then click Refresh.")
        }
    }

    /// The monitor may just be slow to wake, or starting after it was switched off and on: ask again
    /// a few times, ever less often. One that is being rested is left alone until the rest is over,
    /// and is then asked only whether it answers.
    private func retryProbe() {
        guard let ddc = display.ddc, probeRetries < Self.probeRetryLimit else { return }
        let delay = max(probeRetryDelay(probeRetries), ddc.restRemaining.map { $0 + 1 } ?? 0)
        probeRetries += 1
        Task {
            try? await Task.sleep(for: .seconds(delay))
            if isCurrent(ddc), link == .softwareOnly { await probe() }
        }
    }

    /// The displays are going to sleep: close the connection until the rescan after waking.
    /// A restore or reset is left to finish, as half of one is worse, and the connection closed then.
    func suspend() {
        guard !isBusy else {
            suspendsWhenDone = true
            return
        }
        display.ddc?.invalidate()
        rereadTask?.cancel()
        verifyTasks.values.forEach { $0.cancel() }
        if link == .hardware { link = .probing }
    }

    /// Ends a busy period. Returns false if the displays went to sleep meanwhile.
    @discardableResult private func finishBusy() -> Bool {
        isBusy = false
        guard suspendsWhenDone else { return true }
        suspendsWhenDone = false
        suspend()
        return false
    }

    private var settingCodes: [VCPCode] {
        Set(Self.liveCodes + (proArt?.settings ?? [])).sorted().filter { code in
            capabilities.map { $0.vcp.isEmpty || $0.supports(code) } ?? true
        }
    }

    /// Re-reads the controls, keeping values the user changed in the last moment so a slider
    /// being dragged does not jump back. `everything` includes the settings only the Settings
    /// window shows. Callers share a read already under way instead of adding another.
    /// `afterChange` is for callers that just wrote: an older read would not show the result.
    func refresh(everything: Bool = true, afterChange: Bool = false) async {
        guard link == .hardware, let ddc = display.ddc else { return }
        while let running = refreshTask {
            let sufficient = !afterChange && (refreshCoversEverything || !everything)
            await running.value
            if sufficient || display.ddc !== ddc { return }
        }
        guard link == .hardware else { return }
        let codes = everything ? settingCodes : settingCodes.filter { Self.liveCodes.contains($0) }
        refreshCoversEverything = everything
        let task = Task {
            _ = await readSettings(codes, from: ddc)
            if display.ddc === ddc { refreshTask = nil }
        }
        refreshTask = task
        await task.value
    }

    /// Returns false when the monitor stopped answering or the connection was replaced.
    private func readSettings(_ codes: [VCPCode], from ddc: DDCChannel) async -> Bool {
        let fresh = await Task.detached { ddc.readAll(codes) }.value
        guard isCurrent(ddc) else { return false }
        guard ddc.restRemaining == nil else {
            stopUsingHardware()
            return false
        }
        guard fresh.isComplete else { return false }
        let cutoff = Date.now.addingTimeInterval(-1.5)
        for code in fresh.unanswered where (editedAt[code] ?? .distantPast) < cutoff { readings[code] = nil }
        for (code, reading) in fresh.values where (editedAt[code] ?? .distantPast) < cutoff { readings[code] = reading }
        syncReferenceWhitePoint()
        return true
    }

    private func scheduleReread(after delay: Duration = .milliseconds(600)) {
        rereadTask?.cancel()
        rereadTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await refresh(afterChange: true)
        }
    }

    /// The white the monitor's current preset produces, which the GPU white point shifts from.
    var presetKelvin: Int? {
        guard let request = readings[.colorTemperatureRequest]?.current else { return nil }
        return ColorTemperature.kelvin(forRequest: request, increment: max(value(.colorTemperatureIncrement), 1))
    }

    private func syncReferenceWhitePoint() {
        guard let kelvin = presetKelvin.map(Double.init), kelvin != software.referenceWhitePoint else { return }
        let unshifted = abs(software.whitePoint - software.referenceWhitePoint) < 1
        software.referenceWhitePoint = kelvin
        if unshifted { software.whitePoint = kelvin }
    }

    // MARK: Writing

    func value(_ code: VCPCode) -> Int { readings[code]?.current ?? 0 }
    func maximum(_ code: VCPCode) -> Int { max(readings[code]?.maximum ?? 100, 1) }

    func binding(_ code: VCPCode) -> Binding<Double> {
        Binding(get: { Double(self.value(code)) }, set: { self.set(code, Int($0.rounded())) })
    }

    /// The monitor's built-in white points: its colour-temperature presets, coolest last.
    var hardwareWhitePoints: [(preset: UInt8, kelvin: Int)] {
        (capabilities?.vcp[.colorPreset] ?? []).compactMap { p in VCPNames.presetKelvin(p).map { (p, $0) } }
            .sorted { $0.kelvin < $1.kelvin }
    }

    var isUserPresetActive: Bool {
        readings[.colorPreset].map { VCPNames.isUserPreset(UInt8(clamping: $0.current)) } ?? false
    }

    var canWrite: Bool { link == .hardware && launchState != nil && !isBusy }

    /// User-preset values saved just before switching away from it, so they can be put back.
    @ObservationIgnored private var userPresetState: DisplayState?

    func setField(_ code: VCPCode, mask: Int, bits: Int) {
        guard canWrite, let profile = proArt, let ddc = display.ddc else { return }
        isBusy = true
        Task {
            defer { finishBusy() }
            do {
                let observed = try await Task.detached {
                    try ddc.editField(code, mask: mask, bits: bits, profile: profile)
                }.value
                guard display.ddc === ddc else { return }
                readings[code] = observed
                editedAt[code] = .now
                message = observed.current & mask == bits ? nil : .problem("The monitor kept a different value for \(profile.name(code)).")
            } catch {
                guard display.ddc === ddc else { return }
                if ddc.restRemaining != nil { return stopUsingHardware() }
                readings[code] = nil
                message = .problem("Couldn’t verify \(profile.name(code)). Refresh to read it again.")
            }
        }
    }

    func set(_ code: VCPCode, _ value: Int) {
        guard canWrite, !ignoredCodes.contains(code), let ddc = display.ddc else { return }
        if proArt == nil, code == .colorPreset, selectPreset(UInt8(clamping: value)) { return }
        let clamped: Int
        if let profile = proArt {
            guard let reading = readings[code], profile.accepts(code, value: value, reading: reading) else { return }
            clamped = value
        } else {
            clamped = min(max(value, 0), readings[code]?.maximum ?? Int(UInt16.max))
        }
        readings[code, default: VCPReading(current: clamped, maximum: Int(UInt16.max))].current = clamped
        editedAt[code] = .now
        message = nil
        ddc.enqueueWrite(code, UInt16(clamped))
        if code == .colorPreset || code == proArt?.preset {
            cancelVerification()
            scheduleReread()
        }
        scheduleVerify(code, clamped)
    }

    /// Handles preset changes that leave or return to a User preset. Returns false when the
    /// ordinary write path should handle the change.
    ///
    /// On the Xeneon Edge some preset changes reset User 1's calibrated gains (and its
    /// brightness and contrast), and gain writes are ignored, so leaving it records its values
    /// and returning runs the verified restore, which falls back to restore colour defaults (0x08).
    private func selectPreset(_ preset: UInt8) -> Bool {
        let current = UInt8(clamping: value(.colorPreset))
        if isUserPresetActive, !VCPNames.isUserPreset(preset) {
            userPresetState = DisplayState(values: Dictionary(uniqueKeysWithValues:
                DisplayState.restorableCodes.filter { $0 != .colorTemperatureRequest }.compactMap { code in
                    readings[code].map { (code.rawValue, $0.current) }
                }))
            return false
        }
        guard VCPNames.isUserPreset(preset), preset != current else { return false }
        var saved = userPresetState ?? launchState.flatMap { state in
            state[.colorPreset].map { VCPNames.isUserPreset(UInt8(clamping: $0)) } == true ? state : nil
        }
        guard saved != nil, saved?[.colorPreset] == Int(preset) else { return false }
        saved?.values[VCPCode.colorTemperatureRequest.rawValue] = nil
        readings[.colorPreset]?.current = Int(preset)
        restore(to: saved, profile: profile, software: software, label: "\(VCPNames.colorPreset(preset))")
        return true
    }

    private func cancelVerification() {
        verifyTasks.values.forEach { $0.cancel() }
        verifyTasks.removeAll()
    }

    /// Reads a control back once the writes stop. A monitor that acknowledges a write but keeps
    /// its old value (the Edge's RGB gains) gets that control disabled rather than a slider that lies.
    private func scheduleVerify(_ code: VCPCode, _ written: Int) {
        guard let ddc = display.ddc else { return }
        verifyTasks[code]?.cancel()
        verifyTasks[code] = Task {
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            let reply = await Task.detached { try? ddc.readVCP(code) }.value
            guard !Task.isCancelled, display.ddc === ddc else { return }
            guard let actual = reply else {
                if ddc.restRemaining != nil { return stopUsingHardware() }
                if let proArt {
                    readings[code] = nil
                    message = .problem("Couldn’t verify \(proArt.name(code)). Refresh to read it again.")
                }
                return
            }
            let observed = proArt?.settingValue(code, raw: actual.current) ?? actual.current
            guard observed != written, readings[code]?.current == written else { return }
            readings[code] = actual
            if code == .colorPreset { return }
            if proArt == nil { ignoredCodes.insert(code) }
            message = .problem("\(name) ignores changes to \(Self.title(of: code)) over DDC/CI.")
        }
    }

    static func title(of code: VCPCode) -> String {
        switch code {
        case .brightness: "brightness"
        case .contrast: "contrast"
        case .sharpness: "sharpness"
        case .colorPreset: "the colour preset"
        case .colorTemperatureRequest: "the preset white point"
        case .redGain: "red gain"
        case .greenGain: "green gain"
        case .blueGain: "blue gain"
        case .osdLanguage: "the menu language"
        default: "VCP \(code)"
        }
    }

    // MARK: GPU adjustments

    /// Whether GPU adjustments are applied. Switching them off keeps the slider values, so
    /// switching back on restores the same adjustment.
    var gpuEnabled: Bool {
        get { software.enabled }
        set { software.enabled = newValue }
    }

    /// Returns every GPU control to its default, leaving GPU adjustments switched on or off as they are.
    func resetGPUValues() {
        var next = SoftwareAdjustment.identity.withReference(software.referenceWhitePoint)
        next.enabled = software.enabled
        software = next
    }

    // MARK: Restore

    /// Whether anything differs from how the display was when the app launched.
    var differsFromLaunch: Bool {
        // Before launch no software adjustment was active: macOS drops them when a process exits.
        if !software.isIdentity || profile?.url != launchProfile?.url { return true }
        guard let launchState else { return false }
        let now = DisplayState(values: Dictionary(uniqueKeysWithValues: readings.map { ($0.key.rawValue, $0.value.current) }))
        let userPreset = launchState[.colorPreset].map { VCPNames.isUserPreset(UInt8(clamping: $0)) } ?? false
        return launchState.differences(from: now).contains { !(userPreset && $0 == .colorTemperatureRequest) }
    }

    /// Puts the monitor, the software adjustment and the ICC profile back as they were at launch.
    func restorePreviousValues() {
        restore(to: launchState, profile: launchProfile, software: .identity.withReference(software.referenceWhitePoint),
                label: "before launch")
    }

    func restore(to state: DisplayState?, profile targetProfile: ICCProfile?, software targetSoftware: SoftwareAdjustment, label: String) {
        software = targetSoftware
        if targetProfile?.url != profile?.url { app?.assign(targetProfile, to: self) }
        guard link == .hardware, let state, let ddc = display.ddc else { return }
        let profile = proArt
        let allowColorDefaults = advertises(.restoreColorDefaults)
        runExclusive {
            let report = await Task.detached { ddc.restore(state, allowColorDefaults: allowColorDefaults, profile: profile) }.value
            if report.succeeded {
                self.message = .info("Restored the settings from \(label).")
            } else {
                let names = report.mismatches.map { Self.title(of: $0.code) }.joined(separator: ", ")
                self.message = .problem("Couldn't restore \(names).")
            }
        }
    }

    func resetToFactoryDefaults() {
        software = SoftwareAdjustment.identity.withReference(software.referenceWhitePoint)
        guard link == .hardware, let ddc = display.ddc else { return }
        let caps = capabilities
        runExclusive {
            let sent = await Task.detached { (try? ddc.resetToFactoryDefaults(capabilities: caps)) != nil }.value
            self.message = !sent ? .problem("The monitor didn't accept the factory reset.") : .info("Factory reset requested. Restore Previous Values can reapply settings captured at launch.")
        }
    }

    /// Sends one MCCS restore command (0x04, 0x05 or 0x08), then re-reads everything.
    func restore(_ command: VCPCode) {
        guard link == .hardware, let ddc = display.ddc else { return }
        runExclusive {
            let sent = await Task.detached { (try? ddc.writeVCP(command, 1)) != nil }.value
            try? await Task.sleep(for: .seconds(2.5))
            self.message = sent ? nil : .problem("The monitor didn't accept the restore command.")
        }
    }

    // MARK: Debug

    /// Reads every code the monitor advertises into `lastDump`. Read-only.
    func readAllValues() {
        guard link == .hardware, let ddc = display.ddc else { return }
        let identity = display.identity, caps = capabilities
        runExclusive {
            let dump = await Task.detached { try? ddc.dump(identity: identity, capabilities: caps) }.value
            guard self.display.ddc === ddc else { return }
            guard let dump else {
                self.lastDump = nil
                self.message = .problem("The monitor stopped answering before every value was read. Nothing was kept.")
                return
            }
            self.lastDump = dump.values.isEmpty ? nil : dump
            self.message = dump.values.isEmpty ? .problem("No valid settings replies.")
                : .info("Read \(dump.values.count) values. \(dump.unanswered.count) unanswered.")
        }
    }

    /// Writes a saved dump's writable settings back, then verifies them.
    func writeBack(_ dump: DDCDump) {
        guard dump.matches(display.identity) else {
            message = .problem("That file is from \(dump.display.name ?? "another monitor") (model \(dump.display.model)), not this one; nothing was written.")
            return
        }
        guard !dump.restorableState.values.isEmpty else {
            message = .problem("This backup has no writable settings.")
            return
        }
        restore(to: dump.restorableState, profile: profile, software: software,
                label: "the file saved \(dump.capturedAt.formatted(date: .abbreviated, time: .shortened))")
    }

    /// Runs `body` with the controls disabled, then re-reads everything.
    private func runExclusive(_ body: @escaping @MainActor () async -> Void) {
        guard !isBusy, let ddc = display.ddc else { return }
        isBusy = true
        cancelVerification()
        Task {
            await Task.detached { ddc.drain() }.value
            await body()
            editedAt = [:]
            if !suspendsWhenDone { await refresh(afterChange: true) }
            finishBusy()
        }
    }

    // MARK: Snapshots

    func captureProArtSnapshot(named name: String, profile: ProArtProfile) {
        guard canWrite, let ddc = display.ddc else { return }
        runExclusive {
            let captured = await Task.detached { try? ddc.captureState(profile: profile) }.value
            guard self.display.ddc === ddc, let (state, missing) = captured, !state.values.isEmpty else {
                self.message = .problem("Couldn't read all the monitor settings, so no snapshot was saved.")
                return
            }
            var snapshot = self.snapshot(named: name)
            snapshot.hardware = state.values
            self.app?.snapshots.append(snapshot)
            let omitted = missing.isEmpty ? "" : " Not included, as the monitor gave no value: \(missing.map(profile.name).joined(separator: ", "))."
            self.message = .info("Saved \(state.values.count) monitor settings.\(omitted)")
        }
    }

    func snapshot(named name: String) -> Snapshot {
        var hardware: [UInt8: Int] = [:]
        for code in proArt?.settings ?? Self.snapshotOrder where supports(code) {
            if proArt != nil { hardware[code.rawValue] = value(code); continue }
            if Self.gainCodes.contains(code), !isUserPresetActive { continue }
            if code == .colorTemperatureRequest, isUserPresetActive { continue }
            hardware[code.rawValue] = value(code)
        }
        return Snapshot(name: name, displayKey: id, displayName: self.name, hardware: hardware,
                        software: software, profilePath: profile?.url.path)
    }

    func apply(_ snapshot: Snapshot) {
        let targetProfile = snapshot.profilePath.map { ICCProfile(url: URL(fileURLWithPath: $0), name: "") } ?? profile
        restore(to: DisplayState(values: snapshot.hardware), profile: targetProfile, software: snapshot.software,
                label: "“\(snapshot.name)”")
    }
}

extension SoftwareAdjustment {
    /// No adjustment, with the white point sitting at `kelvin` (the preset's own white).
    func withReference(_ kelvin: Double) -> SoftwareAdjustment {
        var copy = SoftwareAdjustment.identity
        copy.referenceWhitePoint = kelvin
        copy.whitePoint = kelvin
        return copy
    }
}

/// A line of feedback under the controls: information, or a problem the user should know about.
struct Notice: Equatable {
    var text: String
    var isProblem: Bool

    static func info(_ text: String) -> Notice { Notice(text: text, isProblem: false) }
    static func problem(_ text: String) -> Notice { Notice(text: text, isProblem: true) }
}

struct Snapshot: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var displayKey: String
    var displayName: String
    var hardware: [UInt8: Int]
    var software: SoftwareAdjustment
    var profilePath: String?
}
