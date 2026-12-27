# Changelog

All notable changes to Mixette are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [1.0.2]

### Changed

- Audio taps now suspend their real-time IOProc after 3 seconds of silence and release after 60 seconds, eliminating background audio CPU usage for idle apps
- Disable unused microphone input streams on duplex output devices (such as AirPods and USB headsets) when tapping audio
- Vectorize steady-state audio rendering with SIMD4 and skip redundant buffer zeroing
- Eliminate idle background polling timers for Accessibility trust, recency labels when the panel is closed, and tap level logging when no tap is active
- Disable the global keyboard event tap when only the built-in display is connected, and fast-path reject regular keystrokes
- Reduce Core Audio IPC calls by refreshing only processes whose state changed and ignoring Mixette's own process
- Coalesce `UserDefaults` writes while dragging volume and brightness sliders
- Downsample and bound cached app icons, cache process bundle and simulator lookups, and reuse gamma table buffers during fades

### Fixed

- Prevent an infinite permission prompt loop if System Audio Recording stays undecided
- Detect brightness keys even when the pointer is at the top or right edge of an external display
- Detect Accessibility permission revocation and cleanly tear down the event tap
- Retry tap creation after resetting a failed app back to 100 %
- Remove silent apps immediately from the panel when reset to 100 %
- Clean up dead process entries in `ProcessMonitor` and disconnected displays in `GammaDimmer`
- Avoid duplicate gamma reapplications and overlapping post-wake reapply tasks
- Remove floating-point drift on volume ramps and fix missing SF Symbol warnings in the display context menu

## [1.0.1]

### Fixed

- Backlight control (DDC) of two identical displays: the slider and the brightness keys now change the display they belong to, not the other one
- Two identical displays each keep their own brightness and method

## [1.0.0]

First public release.

- Volume slider and mute button for each app that played sound in the last 10 minutes
- iOS simulators listed one by one, under their device name
- Settings remembered per app and applied again whenever it plays
- Brightness slider for each display: external displays dimmed by macOS, so a percentage looks the same on every brand
- Optional hardware backlight control over DDC, chosen per display from its right-click menu
- The brightness keys adjust the display under the pointer in 5 % steps (1 % with Option+Shift), with a short fade and an indicator on that display
- English and French interface
