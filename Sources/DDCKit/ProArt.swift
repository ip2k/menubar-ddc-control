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

    public var preset: VCPCode { VCPCode(0xe3) }

    /// The PA27USD SDK reads the scaler revision from the maximum word of Get VCP FF.
    /// The current word identifies the panel. Keep this query outside writable settings.
    public var firmwareCode: VCPCode? { model == "PA27USD" ? VCPCode(0xff) : nil }

    public func scalerVersion(_ reading: VCPReading?) -> String? {
        guard firmwareCode != nil, let reading, (1...999).contains(reading.maximum) else { return nil }
        return String(format: "MCM%03d", reading.maximum)
    }

    private static let presetVariants = [0x0f01, 0x0f02, 0x1001, 0x1002, 0x1303, 0x1304, 0x1401, 0x1402]

    private static let names: [UInt8: String] = [
        0x60: "Input source", 0x62: "Volume", 0x6b: "Backlight", 0x6c: "Red black level",
        0x6e: "Green black level", 0x70: "Blue black level", 0x72: "Gamma", 0x8a: "Saturation",
        0x90: "Hue", 0xaa: "Orientation", 0xd6: "Power mode", 0xe0: "Trace Free",
        0xe1: "Power saving", 0xe4: "Input range", 0xe6: "Blue light filter",
        0xe7: "Alignment overlay", 0xea: "FPS counter", 0xf2: "Black level (signal)",
        0xf4: "PIP/PBP mode", 0xf5: "PIP/PBP input sources", 0xf6: "PIP/PBP secondary sources",
        0xf7: "PIP/PBP size and audio", 0xf8: "PIP/PBP colour setting", 0xfb: "Shortcut assignments",
        0x52: "Active control", 0xc0: "Display usage time", 0xeb: "OSD navigation",
        0xec: "Reset command", 0xed: "Proximity sensor", 0x0f: "Calibration controller",
        0xe9: "Sensor reading", 0xff: "Firmware information", 0xfc: "Feature flags", 0xfd: "Ambient light and uniformity",
        0xef: "Monitor support flags", 0xe5: "Dimming control", 0xf9: "OLED screen move"
    ]

    public func name(_ code: VCPCode) -> String {
        if code == preset { return "ProArt preset" }
        return Self.names[code.rawValue] ?? VCPNames.featureName(code)
    }

    // Mode and picture precede luminance. Input and power can take the link offline.
    public var settings: [VCPCode] {
        let extra: [UInt8] = [0x6b, 0x6c, 0x6e, 0x70, 0x72, 0x8a, 0x90, 0xe0, 0xe1, 0xe4,
                               0xaa, 0xe5, 0xe6, 0xe7, 0xea, 0xed, 0xf2, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8, 0xf9, 0xfb, 0xfc, 0xfd,
                               0x62, 0x60, 0xd6]
        let ordered = [preset] + DisplayState.restorableCodes + extra.map { VCPCode($0) }
        return ordered.filter { caps?.supports($0) == true }
    }

    /// Return nil for a continuous setting. ASUS writes ordinary E3 preset indices in the high byte.
    public func choices(_ code: VCPCode) -> [Int]? {
        if code.rawValue == 0x72 { return [0x5000, 0x6400, 0x7800, 0x8c00, 0xa000] }
        if isPacked(code) || mask(for: code) != nil || [.brightness, .contrast, .sharpness].contains(code) { return nil }
        // A bare D6 advertisement supplies no restorable power states.
        if code.rawValue == 0xd6 { return (caps?.vcp[code] ?? []).filter { (1...4).contains($0) }.map(Int.init) }
        guard let options = caps?.vcp[code], !options.isEmpty else { return nil }
        if code == preset {
            let bases = options.map { Int($0) << 8 }
            return (bases + Self.presetVariants.filter { bases.contains($0 & 0xff00) }).sorted()
        }
        return options.map(Int.init)
    }

    public func settingValue(_ code: VCPCode, raw: Int) -> Int {
        if code == preset {
            // HDR variants have meaningful low bytes.
            if Self.presetVariants.contains(raw) { return raw }
            return raw & 0xff00
        }
        return raw
    }

    public static let sensorBits = [(0x0100, "Uniformity compensation"), (0x0800, "Ambient brightness"),
                                    (0x1000, "Ambient colour temperature")]

    /// Maximum is a supported-bit mask for the two flag registers.
    public func mask(for code: VCPCode) -> Int? {
        switch code.rawValue {
        case 0xfd: return 0x1900
        case 0xfc: return 0xffff
        default: return nil
        }
    }

    public func isPacked(_ code: VCPCode) -> Bool {
        [0xe5, 0xf5, 0xf6, 0xf7, 0xf8, 0xfb].contains(code.rawValue)
    }

    /// Overlay only bits the monitor supports. Reserved bits remain exactly as read.
    public func mergedValue(_ wanted: Int, for code: VCPCode, reading: VCPReading) -> Int {
        guard let mask = mask(for: code) else { return wanted }
        let editable = mask & reading.maximum
        return (reading.current & ~editable) | (wanted & editable)
    }

    func fieldValue(_ code: VCPCode, mask: Int, bits: Int, reading: VCPReading) -> Int? {
        if let flags = self.mask(for: code) {
            guard mask > 0, mask.nonzeroBitCount == 1, flags & reading.maximum & mask == mask else { return nil }
        } else {
            guard isPacked(code), mask == 0xff || mask == 0xff00 else { return nil }
        }
        guard bits & ~mask == 0 else { return nil }
        let value = (reading.current & ~mask) | bits
        return accepts(code, value: value, reading: reading) ? value : nil
    }

    public func accepts(_ code: VCPCode, value: Int, reading: VCPReading) -> Bool {
        guard settings.contains(code), UInt16(exactly: value) != nil else { return false }
        if let mask = mask(for: code) {
            return mask & reading.maximum != 0 && mergedValue(value, for: code, reading: reading) == value
        }
        if isPacked(code) {
            let high = value >> 8, low = value & 255
            if [0xf5, 0xf6, 0xfb].contains(code.rawValue) {
                let source = code.rawValue == 0xfb ? code : VCPCode(0x60)
                let advertised = (caps?.vcp[source] ?? []).map(Int.init)
                // A monitor may report an inactive or fixed source in one half of a pair.
                return (high == reading.current >> 8 || advertised.contains(high)) &&
                       (low == reading.current & 255 || advertised.contains(low))
            }
            return high <= reading.maximum >> 8 && low <= reading.maximum & 255
        }
        if let choices = choices(code) {
            return choices.contains(value)
        }
        return value <= reading.maximum && reading.maximum > 0
    }

    public func label(_ code: VCPCode, value: Int) -> String {
        if code.rawValue == 0x72 { return String(format: "%.1f", 1 + Double(value >> 8) / 100) }
        if code == .osdLanguage { return VCPNames.osdLanguage(UInt8(clamping: value)) }
        if code == .colorPreset { return VCPNames.colorPreset(UInt8(clamping: value)) }
        if code.rawValue == 0x60, let name = [0x0f: "DisplayPort", 0x11: "HDMI 1", 0x12: "HDMI 2", 0x15: "Thunderbolt"][value] { return name }
        if code.rawValue == 0xaa, let name = [1: "Landscape", 2: "Portrait (90°)", 3: "Landscape (180°)", 4: "Portrait (270°)"][value] { return name }
        if code.rawValue == 0xd6, let label = [1: "On", 2: "Standby", 3: "Suspend", 4: "Off"][value] { return label }
        return String(format: "0x%02X", value)
    }
}

extension DDCChannel {
    /// A fresh read is required before each restore write. Imported files cannot grant write access.
    func restoreProArt(_ state: DisplayState, profile: ProArtProfile) -> RestoreReport {
        profile.restore(state, read: readVCP) { code, value in
            try writeVCP(code, UInt16(value))
            Thread.sleep(forTimeInterval: code == profile.preset ? 1 : 0.25)
        }
    }
}

extension ProArtProfile {
    func restore(_ state: DisplayState, read: (VCPCode) throws -> VCPReading,
                 write: (VCPCode, Int) throws -> Void) -> RestoreReport {
        let profile = self
        var report = RestoreReport()
        var final: [UInt8: Int] = [:]
        let allowed = profile.settings
        for raw in state.values.keys.sorted() where !allowed.contains(VCPCode(raw)) {
            report.mismatches.append(.init(code: VCPCode(raw), wanted: state.values[raw]!, actual: nil))
        }
        for code in allowed {
            guard let saved = state[code] else { continue }
            guard UInt16(exactly: saved) != nil else {
                report.mismatches.append(.init(code: code, wanted: saved, actual: nil))
                continue
            }
            let previous = try? read(code)
            let decoded = profile.settingValue(code, raw: saved)
            let wanted = previous.map { profile.mergedValue(decoded, for: code, reading: $0) } ?? decoded
            var actual = previous.map { profile.settingValue(code, raw: $0.current) }
            if actual != wanted, let previous, profile.accepts(code, value: wanted, reading: previous) {
                do {
                    try write(code, wanted)
                    actual = try profile.settingValue(code, raw: read(code).current)
                } catch { actual = nil }
            }
            final[code.rawValue] = actual
            if actual != wanted { report.mismatches.append(.init(code: code, wanted: wanted, actual: actual)) }
        }
        // A later edit can change a previously restored value (for example a colour preset).
        for code in allowed where final[code.rawValue] != nil && !report.mismatches.contains(where: { $0.code == code }) {
            let expected = final[code.rawValue]!
            let observed = (try? read(code)).map { profile.settingValue(code, raw: $0.current) }
            final[code.rawValue] = observed
            if observed != expected { report.mismatches.append(.init(code: code, wanted: expected, actual: observed)) }
        }
        report.final = DisplayState(values: final)
        return report
    }
}
