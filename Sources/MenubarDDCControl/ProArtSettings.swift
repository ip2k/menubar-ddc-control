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
                    if let options = profile.choices(code) {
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
