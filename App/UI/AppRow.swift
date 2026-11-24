import SwiftUI

/// One app: icon, name, status, then mute button, slider and percentage.
struct AppRow: View {
    let row: MixerRow
    let onVolume: @MainActor @Sendable (Double) -> Void
    let onMute: @MainActor @Sendable () -> Void
    let onReset: @MainActor @Sendable () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                icon
                    .frame(width: 22, height: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    status
                }
                Spacer(minLength: 4)
                Group {
                    if row.setting.muted {
                        Text("Muted")
                    } else {
                        Text(row.setting.volume, format: .percent.precision(.fractionLength(0)))
                    }
                }
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Button(action: onMute) {
                    Image(systemName: row.setting.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .foregroundStyle(row.setting.muted ? Color.red : Color.primary)
                        .frame(width: 22)
                }
                .buttonStyle(.borderless)
                .help(row.setting.muted ? Text("Unmute") : Text("Mute"))
                Slider(value: Binding(get: { row.setting.volume }, set: onVolume), in: 0...1)
                    .controlSize(.small)
                    .opacity(row.setting.muted ? 0.4 : 1)
            }
        }
        .contextMenu {
            Button("Reset to 100%", action: onReset)
        }
    }

    @ViewBuilder private var icon: some View {
        if let path = row.iconPath {
            Image(nsImage: IconCache.icon(for: path))
                .resizable()
        } else {
            Image(systemName: "gearshape.fill")
                .resizable()
                .scaledToFit()
                .padding(3)
                .foregroundStyle(.secondary)
        }
    }

    private var status: some View {
        HStack(spacing: 4) {
            if row.recency == .playing {
                Circle().fill(.green).frame(width: 6, height: 6)
            }
            Text(statusText)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(.system(size: 11))
        .foregroundStyle(row.failure == nil ? Color.secondary : Color.orange)
        .help(row.failure ?? "")
    }

    private var statusText: String {
        if row.failure != nil { return String(localized: "Can't adjust the volume") }
        guard let detail = row.detail else { return row.recency.label }
        return "\(row.recency.label) · \(detail)"
    }
}
