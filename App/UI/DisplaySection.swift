import SwiftUI

/// One brightness slider per display.
struct DisplaySection: View {
    let model: BrightnessModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "Displays", systemImage: "sun.max.fill")
            VStack(spacing: 14) {
                ForEach(model.displays) { display in
                    DisplayRowView(
                        display: display,
                        onBrightness: { model.setBrightness($0, for: display.id) },
                        onControl: { model.setControl($0, for: display.id) })
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, model.keysAllowed ? 6 : 12)
            if model.keysAllowed {
                Text("The brightness keys adjust the display under the pointer.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
            } else {
                Banner(
                    title: "Brightness keys",
                    message: "To make them adjust the display under the pointer, allow Mixette in System Settings › Privacy & Security › Accessibility."
                ) {
                    Button("Allow") { model.requestKeysAccess() }
                }
            }
        }
        .onAppear {
            model.refreshNative()
            model.refreshTrust()
        }
    }
}

private struct DisplayRowView: View {
    let display: DisplayRow
    let onBrightness: @MainActor @Sendable (Double) -> Void
    let onControl: @MainActor @Sendable (DisplayRow.Control) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: display.isBuiltin ? "laptopcomputer" : "display")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(display.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    Text(method)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Group {
                    if display.isKnown {
                        Text(display.brightness, format: .percent.precision(.fractionLength(0)))
                    } else {
                        Text(verbatim: "?")
                            .help("This display doesn't report its brightness: it shows after the first change.")
                    }
                }
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Image(systemName: "sun.min")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 22)
                Slider(value: Binding(get: { display.brightness }, set: onBrightness), in: 0...1)
                    .controlSize(.small)
                Image(systemName: "sun.max")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .contextMenu {
            if display.control != .native {
                Button {
                    onControl(.ddc)
                } label: {
                    if display.control == .ddc {
                        Label("Display backlight (DDC)", systemImage: "checkmark")
                    } else {
                        Text("Display backlight (DDC)")
                    }
                }
                .disabled(!display.hasDDC)
                Button {
                    onControl(.software)
                } label: {
                    if display.control == .software {
                        Label("Dim the image (macOS)", systemImage: "checkmark")
                    } else {
                        Text("Dim the image (macOS)")
                    }
                }
            }
        }
    }

    private var method: LocalizedStringKey {
        switch display.control {
        case .native: return "System brightness"
        case .ddc: return "Display backlight"
        case .software: return "Dimmed by macOS"
        }
    }
}
