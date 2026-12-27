import SwiftUI

/// Every app playing, or that played in the last 10 minutes.
struct SoundSection: View {
    let model: MixerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "Sound", systemImage: "speaker.wave.2.fill")
            if model.permission == .denied {
                permissionBanner
            }
            if model.rows.isEmpty {
                Text("No app has played sound in the last 10 minutes.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
            } else if model.rows.count > 5 {
                ScrollView { rowList }
                    .frame(height: 360)
            } else {
                rowList
            }
        }
        .onAppear { model.setPanelVisible(true) }
        .onDisappear { model.setPanelVisible(false) }
    }

    private var rowList: some View {
        VStack(spacing: 14) {
            ForEach(model.rows) { row in
                AppRow(
                    row: row,
                    onVolume: { model.setVolume($0, for: row.id) },
                    onMute: { model.toggleMute(row.id) },
                    onReset: { model.reset(row.id) })
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 14)
    }

    private var permissionBanner: some View {
        Banner(
            title: "Mixette can't hear the apps",
            message: "Allow it in System Settings › Privacy & Security › Screen & System Audio Recording."
        ) {
            Button("Open Settings") { model.openPermissionSettings() }
            Button("Check Again") { model.refreshPermission() }
        }
    }
}
