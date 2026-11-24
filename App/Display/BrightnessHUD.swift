import AppKit
import SwiftUI

/// The overlay shown on the display whose brightness the keys just changed,
/// in its top-right corner like the system's own, then faded out.
@MainActor final class BrightnessHUD {
    @Observable final class State {
        var name = ""
        var value = 0.0
        var visible = false
    }

    private let state = State()
    private var panel: NSPanel?
    private var hideTask: Task<Void, Never>?
    private static let size = CGSize(width: 300, height: 64)

    func show(on screen: NSScreen, name: String, value: Double) {
        let panel = panel ?? makePanel()
        self.panel = panel
        let frame = screen.visibleFrame
        panel.setFrame(
            CGRect(
                x: frame.maxX - Self.size.width - 12, y: frame.maxY - Self.size.height - 12,
                width: Self.size.width, height: Self.size.height),
            display: false)
        withAnimation(.snappy(duration: 0.2)) {
            state.name = name
            state.value = value
            state.visible = true
        }
        panel.orderFrontRegardless()

        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeOut(duration: 0.3)) { self.state.visible = false }
            try? await Task.sleep(for: .seconds(0.35))
            guard !Task.isCancelled else { return }
            self.panel?.orderOut(nil)
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: CGRect(origin: .zero, size: Self.size), styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: HUDView(state: state))
        return panel
    }
}

private struct HUDView: View {
    let state: BrightnessHUD.State

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: state.value < 0.34 ? "sun.min.fill" : "sun.max.fill")
                .font(.system(size: 20, weight: .semibold))
                .symbolRenderingMode(.hierarchical)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(state.name)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Spacer()
                    Text(state.value, format: .percent.precision(.fractionLength(0)))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText(value: state.value))
                }
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.primary.opacity(0.15))
                        Capsule().fill(.primary)
                            .frame(width: max(6, geometry.size.width * state.value))
                    }
                }
                .frame(height: 6)
            }
        }
        .padding(.horizontal, 16)
        .frame(width: 300, height: 64)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        .opacity(state.visible ? 1 : 0)
        .scaleEffect(state.visible ? 1 : 0.94)
    }
}
