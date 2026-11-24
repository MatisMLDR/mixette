import SwiftUI

@main
struct MixetteApp: App {
    @State private var mixer = MixerModel()
    @State private var brightness = BrightnessModel()

    var body: some Scene {
        MenuBarExtra {
            PanelView(mixer: mixer, brightness: brightness)
        } label: {
            // Template glyphs (Assets.xcassets): a fader and a sun, slashed while an app is muted.
            Image(mixer.hasMutedRow ? "MenuBarIconMuted" : "MenuBarIcon", label: Text("Mixette"))
        }
        .menuBarExtraStyle(.window)
    }
}
