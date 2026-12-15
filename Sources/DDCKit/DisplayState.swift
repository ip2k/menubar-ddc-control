import Foundation

/// A monitor's writable settings at one moment, read without writing anything.
public struct DisplayState: Codable, Equatable, Sendable {
    public var values: [UInt8: Int]
    public var displayKey: String?
    public var capturedAt: Date

    public init(values: [UInt8: Int], capturedAt: Date = .now) {
        self.values = values
        self.capturedAt = capturedAt
    }

    /// The settings a restore writes back.
    public static let restorableCodes: [VCPCode] = [
        .colorPreset, .colorTemperatureRequest, .redGain, .greenGain, .blueGain,
        .brightness, .contrast, .sharpness, .osdLanguage,
    ]

    public subscript(code: VCPCode) -> Int? { values[code.rawValue] }

    /// Codes whose current value differs from this state.
    public func differences(from other: DisplayState) -> [VCPCode] {
        values.keys.sorted().map { VCPCode($0) }.filter { other[$0] != self[$0] }
    }
}

/// What a restore or reset managed to do, checked by reading every value back.
public struct RestoreReport: Sendable, Equatable {
    public struct Mismatch: Sendable, Equatable {
        public var code: VCPCode
        public var wanted: Int
        public var actual: Int?
    }

    public var mismatches: [Mismatch] = []
    /// VCP 0x08 was sent because the monitor ignored direct gain writes.
    public var usedColorDefaults = false
    public var final: DisplayState?

    public var succeeded: Bool { mismatches.isEmpty }
}

extension DDCChannel {
    /// Reads every restorable setting. Never writes. Throws if the read was cut short; `missing`
    /// lists the settings the monitor gave no value for, which depends on its current mode.
    public func captureState(profile: ProArtProfile? = nil, supported: (VCPCode) -> Bool = { _ in true }) throws -> (state: DisplayState, missing: [VCPCode]) {
        let reading = readAll((profile?.settings ?? DisplayState.restorableCodes).filter(supported))
        guard reading.isComplete else { throw DDCError.incomplete }
        let values = reading.values.map { ($0.key.rawValue, $0.value.current) }
        return (DisplayState(values: Dictionary(uniqueKeysWithValues: values)), reading.unanswered.sorted())
    }

    private func current(_ code: VCPCode) -> Int? { try? readVCP(code).current }

    /// Writes `value` unless it is already set, then reads it back. A setting that cannot be read
    /// is not written.
    private func writeVerified(_ code: VCPCode, _ value: Int, settle: TimeInterval = 0.3) -> Bool {
        guard let now = current(code) else { return false }
        if now == value { return true }
        guard (try? writeVCP(code, UInt16(clamping: value))) != nil else { return false }
        Thread.sleep(forTimeInterval: settle)
        return current(code) == value
    }

    /// Puts the monitor back into `state`. Order matters: selecting a preset can reset the
    /// temperature and gains, so the preset goes first and luminance last. Some monitors
    /// (the Xeneon Edge) ignore direct gain writes; their calibrated gains come back only
    /// through "restore colour defaults" (0x08), which is tried when `allowColorDefaults` is set.
    /// Blocking; call off the main thread.
    public func restore(_ state: DisplayState, allowColorDefaults: Bool, profile: ProArtProfile? = nil) -> RestoreReport {
        waitForOSD()
        if let profile { return restoreProArt(state, profile: profile) }
        var report = RestoreReport()

        if let preset = state[.colorPreset] {
            _ = writeVerified(.colorPreset, preset, settle: 1.0)
        }
        let userPreset = state[.colorPreset].map { VCPNames.isUserPreset(UInt8(clamping: $0)) } ?? false
        // In a User preset 0x0C is not independent: writing it would select another preset.
        if !userPreset, let temperature = state[.colorTemperatureRequest] {
            _ = writeVerified(.colorTemperatureRequest, temperature)
        }

        let gains: [VCPCode] = [.redGain, .greenGain, .blueGain].filter { state[$0] != nil }
        let gainsMatch = { gains.allSatisfy { self.current($0) == state[$0] } }
        if !gainsMatch() {
            for code in gains { _ = writeVerified(code, state[code]!) }
            // Not when the gains are unreadable: that says nothing about whether they are wrong.
            if !gainsMatch(), allowColorDefaults, gains.allSatisfy({ current($0) != nil }) {
                _ = try? writeVCP(.restoreColorDefaults, 1)
                report.usedColorDefaults = true
                Thread.sleep(forTimeInterval: 2.5)
                if let preset = state[.colorPreset] { _ = writeVerified(.colorPreset, preset, settle: 1.0) }
            }
        }

        for code in [VCPCode.brightness, .contrast, .sharpness, .osdLanguage] {
            if let value = state[code] { _ = writeVerified(code, value) }
        }

        let final = DisplayState(values: Dictionary(uniqueKeysWithValues: DisplayState.restorableCodes
            .filter { state[$0] != nil }.compactMap { code in current(code).map { (code.rawValue, $0) } }))
        report.final = final
        for code in state.values.keys.sorted().map({ VCPCode($0) }) where final[code] != state[code] {
            if code == .colorTemperatureRequest, userPreset { continue }
            report.mismatches.append(.init(code: code, wanted: state[code]!, actual: final[code]))
        }
        return report
    }

    /// MCCS factory reset (0x04) followed by restore colour defaults (0x08), which on the Xeneon
    /// Edge is what brings back its factory-calibrated gains. Throws if a command failed, but
    /// always tries both: the first may have worked all the same, and the second puts the gains right.
    /// Blocking; call off the main thread.
    public func resetToFactoryDefaults(capabilities: Capabilities?) throws {
        let advertises = { (code: VCPCode) in capabilities?.supports(code) ?? true }
        var failure: Error?
        waitForOSD()
        if advertises(.restoreFactoryDefaults) {
            do { try writeVCP(.restoreFactoryDefaults, 1) } catch { failure = error }
            Thread.sleep(forTimeInterval: 3)
        }
        if advertises(.restoreColorDefaults) {
            do { try writeVCP(.restoreColorDefaults, 1) } catch { failure = failure ?? error }
            Thread.sleep(forTimeInterval: 2.5)
        }
        if let failure { throw failure }
    }
}
