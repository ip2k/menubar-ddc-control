import SwiftUI
import DDCKit

struct RefreshDisplayButton: View {
    let app: AppModel
    var body: some View {
        Button { app.reconnectSelected() } label: { Image(systemName: "arrow.clockwise") }
            .accessibilityLabel("Refresh displays and reconnect")
            .help("Refresh displays and reconnect")
            .disabled(app.displays.contains { $0.isBusy })
    }
}

struct ProArtSettings: View {
    let model: DisplayModel
    let profile: ProArtProfile

    var body: some View {
        ThemedSection("ProArt monitor settings") {
            ForEach(profile.settings, id: \.self) { code in
                let title = profile.name(code)
                if let reading = model.readings[code] {
                    if let mask = profile.mask(for: code) {
                        let bits = code.rawValue == 0xfd ? ProArtProfile.sensorBits :
                            (0..<16).map { (1 << $0, String(format: "Feature flag 0x%04X", 1 << $0)) }
                        ForEach(bits.filter { $0.0 & mask & reading.maximum != 0 }, id: \.0) { bit, name in
                            Toggle(name, isOn: Binding(get: { reading.current & bit != 0 }, set: { enabled in
                                let current = model.value(code)
                                model.set(code, enabled ? current | bit : current & ~bit)
                            }))
                        }
                    } else if profile.isPacked(code) {
                        PackedSetting(model: model, profile: profile, code: code, reading: reading)
                    } else if let options = profile.choices(code) {
                        let current = profile.settingValue(code, raw: reading.current)
                        Picker(title, selection: Binding(get: { current }, set: { model.set(code, $0) })) {
                            if !options.contains(current) { Text(profile.label(code, value: current)).tag(current) }
                            ForEach(options, id: \.self) { Text(profile.label(code, value: $0)).tag($0) }
                        }
                    } else if reading.maximum > 0 {
                        VCPSlider(model: model, code: code, title: title)
                    } else {
                        LabeledContent(title, value: String(reading.current))
                    }
                } else {
                    LabeledContent(title, value: "No reply")
                        .foregroundStyle(Theme.secondaryText)
                }
            }
        }
        .disabled(!model.canWrite)
    }
}

/// Paired ASUS registers contain two independent bytes. Keep the other half on each edit.
private struct PackedSetting: View {
    let model: DisplayModel
    let profile: ProArtProfile
    let code: VCPCode
    let reading: VCPReading

    var body: some View {
        DisclosureGroup(profile.name(code)) {
            ForEach([8, 0], id: \.self) { shift in
                let current = (reading.current >> shift) & 255
                let maximum = (reading.maximum >> shift) & 255
                let advertised = options
                let allowed = advertised.isEmpty ? Array(0...maximum) : advertised
                let options = Array(Set(allowed + [current])).sorted()
                Picker(shift == 8 ? "High byte" : "Low byte", selection: Binding(get: { current }, set: {
                    let other = model.value(code) & ~(255 << shift)
                    model.set(code, other | ($0 << shift))
                })) {
                    ForEach(options, id: \.self) { Text(String(format: "0x%02X", $0)).tag($0) }
                }
            }
        }
    }

    private var options: [Int] {
        let source: VCPCode
        switch code.rawValue {
        case 0xf5, 0xf6: source = VCPCode(0x60)
        case 0xfb: source = code
        default: return []
        }
        return (profile.caps?.vcp[source] ?? []).map(Int.init)
    }
}
