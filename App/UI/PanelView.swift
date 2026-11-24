import SwiftUI

/// The menu bar panel: displays on top, apps below.
struct PanelView: View {
    let mixer: MixerModel
    let brightness: BrightnessModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DisplaySection(model: brightness)
            Divider()
            SoundSection(model: mixer)
            Divider()
            HStack {
                Text("Right-click an app to reset it to 100%")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .frame(width: 340)
    }
}

struct SectionHeader: View {
    let title: LocalizedStringKey
    let systemImage: String

    var body: some View {
        Label(title, systemImage: systemImage)
            .font(.headline)
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 10)
    }
}

/// A warning with its actions, for a missing grant.
struct Banner<Actions: View>: View {
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    @ViewBuilder let actions: Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.medium))
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack { actions }
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }
}
