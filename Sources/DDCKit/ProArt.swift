import Foundation

public enum OSDCommand: UInt16, CaseIterable, Sendable {
    case exit = 0, open, up, down, right, left, select, back

    public var title: String {
        switch self {
        case .exit: "Exit OSD"
        case .open: "Open Menu"
        case .up: "Up"
        case .down: "Down"
        case .right: "Right"
        case .left: "Left"
        case .select: "Select"
        case .back: "Back"
        }
    }
}

/// The ProArt models with a known OSD protocol. Capabilities and readings still vary by mode.
public struct ProArtProfile: Sendable {
    public let model: String
    public let caps: Capabilities?

    public init?(identity: EDIDIdentity, capabilities: Capabilities? = nil) {
        guard identity.vendor == 0x06b3, let name = identity.name,
              ["PA27USD", "PA32QCV"].contains(name) else { return nil }
        model = name
        caps = capabilities
    }

    public var preset: VCPCode { VCPCode(caps?.supports(VCPCode(0xdc)) == true ? 0xdc : 0xe3) }

    private static let names: [UInt8: String] = [
        0x60: "Input source", 0x62: "Volume", 0x6b: "Backlight", 0x6c: "Red black level",
        0x6e: "Green black level", 0x70: "Blue black level", 0x72: "Gamma", 0x8a: "Saturation",
        0x90: "Hue", 0xaa: "Orientation", 0xd6: "Power mode", 0xe0: "Trace Free",
        0xe1: "Power saving", 0xe4: "Input range", 0xe6: "Blue light filter",
        0xe7: "Alignment overlay", 0xea: "FPS counter", 0xf2: "Black level (signal)",
        0xf4: "PIP/PBP mode", 0xf5: "PIP/PBP input sources", 0xf6: "PIP/PBP secondary sources",
        0xf7: "PIP/PBP size and audio", 0xf8: "PIP/PBP colour setting", 0xfb: "Shortcut assignments",
        0x52: "Active control", 0xc0: "Display usage time", 0xeb: "OSD navigation",
        0xec: "Reset command", 0xfc: "Feature flags", 0xfd: "Feature commands"
    ]

    public func name(_ code: VCPCode) -> String {
        if code == preset { return "ProArt preset" }
        return Self.names[code.rawValue] ?? VCPNames.featureName(code)
    }

    // Mode and picture precede luminance. Input and power can take the link offline.
    public var settings: [VCPCode] {
        let extra: [UInt8] = [0x6b, 0x6c, 0x6e, 0x70, 0x72, 0x8a, 0x90, 0xe0, 0xe1, 0xe4,
                               0xe6, 0xe7, 0xea, 0xf2, 0xf4, 0x62, 0x60, 0xd6]
        let ordered = [preset] + DisplayState.restorableCodes + extra.map { VCPCode($0) }
        return ordered.filter { caps?.supports($0) == true }
    }

    /// Return nil for a continuous setting. ASUS writes ordinary E3 preset indices in the high byte.
    public func choices(_ code: VCPCode) -> [Int]? {
        if code.rawValue == 0x72 { return [0x5000, 0x6400, 0x7800, 0x8c00, 0xa000] }
        if [.brightness, .contrast, .sharpness].contains(code) { return nil }
        guard let advertised = caps?.vcp[code], !advertised.isEmpty else { return nil }
        // D6=05 is a write-only power-off command, never a state to replay.
        let options = advertised.filter { code.rawValue != 0xd6 || $0 != 5 }
        return options.map { code == preset && code.rawValue == 0xe3 ? Int($0) << 8 : Int($0) }
    }

    public func settingValue(_ code: VCPCode, raw: Int) -> Int {
        if code == preset && code.rawValue == 0xe3 {
            // HDR variants have meaningful low bytes.
            if [0x1400, 0x1401, 0x1402, 0x1303, 0x1304].contains(raw) { return raw }
            return raw & 0xff00
        }
        return raw
    }

    public func accepts(_ code: VCPCode, value: Int, reading: VCPReading) -> Bool {
        guard settings.contains(code), UInt16(exactly: value) != nil else { return false }
        if let choices = choices(code) {
            if code == preset && code.rawValue == 0xe3 &&
                [0x1401, 0x1402, 0x1303, 0x1304].contains(value) { return choices.contains(value & 0xff00) }
            return choices.contains(value)
        }
        return value <= reading.maximum && reading.maximum > 0
    }

    public func label(_ code: VCPCode, value: Int) -> String {
        if code.rawValue == 0x72 { return String(format: "%.1f", 1 + Double(value >> 8) / 100) }
        if code == .osdLanguage { return VCPNames.osdLanguage(UInt8(clamping: value)) }
        if code == .colorPreset { return VCPNames.colorPreset(UInt8(clamping: value)) }
        if code.rawValue == 0xd6, let label = [1: "On", 2: "Standby", 3: "Suspend", 4: "Off"][value] { return label }
        if code.rawValue == 0xe1 { return value == 0 ? "Off" : "On" }
        return String(format: "0x%02X", value)
    }
}

extension DDCChannel {
    /// A fresh read is required before each restore write. Imported files cannot grant write access.
    func restoreProArt(_ state: DisplayState, profile: ProArtProfile) -> RestoreReport {
        var report = RestoreReport()
        var final: [UInt8: Int] = [:]
        let allowed = profile.settings
        for raw in state.values.keys.sorted() where !allowed.contains(VCPCode(raw)) {
            report.mismatches.append(.init(code: VCPCode(raw), wanted: state.values[raw]!, actual: nil))
        }
        for code in allowed {
            guard let saved = state[code] else { continue }
            let wanted = profile.settingValue(code, raw: saved)
            let previous = try? readVCP(code)
            var actual = previous.map { profile.settingValue(code, raw: $0.current) }
            if actual != wanted, let previous, profile.accepts(code, value: wanted, reading: previous) {
                do {
                    try writeVCP(code, UInt16(wanted))
                    Thread.sleep(forTimeInterval: code == profile.preset ? 1 : 0.25)
                    actual = try profile.settingValue(code, raw: readVCP(code).current)
                } catch { actual = nil }
            }
            final[code.rawValue] = actual
            if actual != wanted { report.mismatches.append(.init(code: code, wanted: wanted, actual: actual)) }
        }
        report.final = DisplayState(values: final)
        return report
    }
}
