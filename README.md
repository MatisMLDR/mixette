<div align="center">

<img src="docs/assets/icon.png" alt="Mixette app icon" width="128" height="128">

# Mixette

**The volume of each app and the brightness of each display, from the macOS menu bar.**

Turn one app down without touching the others, iOS simulators included.<br>
Dim each display on its own, and let the brightness keys follow your pointer.

[![Download](https://img.shields.io/github/v/release/MatisMLDR/mixette?label=download&color=5B3FD0)](https://github.com/MatisMLDR/mixette/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![macOS 26+](https://img.shields.io/badge/macOS-26%2B-black?logo=apple)
![Apple silicon](https://img.shields.io/badge/Apple%20silicon-arm64-black)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)

[Features](#features) · [Install](#install) · [Permissions](#permissions) · [How it works](#how-it-works) · [Build from source](#build-from-source)

<img src="docs/assets/panel.png" alt="The Mixette panel: a brightness slider for each display, then a volume slider for an iOS simulator, Spotify and a muted browser" width="386">

</div>

## Features

### Sound

- **A volume slider and a mute button for each app** that played sound in the last 10 minutes.
- **iOS simulators are listed one by one**, under their device name, so you can mute the iPhone and keep the iPad.
- Helper processes count as their app: Chrome's helpers are Chrome, Safari's web content is Safari.
- Each app's volume is remembered and applied again whenever it plays.
- Right-click an app to put it back to 100%. An app at 100% is left completely alone.

### Brightness

- **A brightness slider for each display.**
- External displays are dimmed by macOS, so 40% looks the same on every brand and model.
- Prefer the real backlight? Right-click a display and choose **Display backlight (DDC)**.
- The built-in display and Apple displays use the system brightness.
- **The brightness keys adjust the display under the pointer**, in 5% steps (1% with Option+Shift), with a smooth fade and an indicator on that display.

### And

- English and French interface.
- No network access, no account, no analytics. Audio is processed live on your Mac and never recorded.

## Install

1. Download **Mixette-x.y.z.dmg** from the [latest release](https://github.com/MatisMLDR/mixette/releases/latest).
2. Open it and drag **Mixette** into **Applications**.
3. Open Mixette. Its icon, a fader and a sun, appears in the menu bar.

The app is signed with a Developer ID and notarized by Apple.

**Requirements:** macOS 26 Tahoe or later, on an Apple silicon Mac.

## Permissions

| Permission | What for | When |
| --- | --- | --- |
| **System Audio Recording** | Reading an app's sound to play it back at the volume you chose | The first time you set an app below 100% |
| **Accessibility** (optional) | Letting the brightness keys adjust the display under the pointer | When you click **Allow** in the panel |

Both can be changed later in **System Settings › Privacy & Security**.

## How it works

**Volume.** Mixette follows Core Audio's process list to see which apps are playing. When you set an app below 100%, it creates a private [process tap](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps) that mutes that app, and a private aggregate device made of the current output and the tap. The tapped sound is played back at your volume, with a short ramp so changes never click. Taps are rebuilt when the app starts new processes or the output device changes, and removed when the app is back at 100%.

**Simulators.** Apps running in an iOS simulator play straight to the Mac's Core Audio, each as its own process. Mixette groups them by the simulator they descend from and names the row after its device.

**Brightness.** External displays are dimmed by scaling their gamma table, with a floor at 10%. macOS restores the tables when Mixette quits. Display backlight control writes the standard DDC/CI brightness setting (VCP 0x10) over the display's I²C channel. Mixette never reads over DDC: many displays do not answer, and some stop obeying after reads. The built-in display uses DisplayServices.

## Build from source

You need Xcode 26 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
brew install xcodegen
git clone https://github.com/MatisMLDR/mixette.git
cd mixette
xcodegen generate
open Mixette.xcodeproj
```

`project.yml` signs with the maintainer's Developer ID. To build on your Mac, put your own team in `DEVELOPMENT_TEAM`, or sign ad hoc:

```sh
xcodebuild -project Mixette.xcodeproj -scheme Mixette -configuration Release \
  -derivedDataPath build CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= build
open build/Build/Products/Release/Mixette.app
```

With an ad hoc signature, macOS asks for the permissions again after each build.

| Command | What it does |
| --- | --- |
| `scripts/build-app.sh` | Release build, installed in `/Applications` and relaunched |
| `Tests/run.sh` | Standalone checks: process grouping, recency, the audio renderer, DDC packets, brightness steps |
| `log stream --predicate 'subsystem == "app.matis.mixette"' --level info` | Live log: playing apps, taps, levels, displays |

## Contributing

Issues and pull requests are welcome. Interface text lives in `App/Localizable.xcstrings`, with English as the source language: a new translation is a good first contribution.

Releases are built with `scripts/release.sh`, which signs, notarizes and publishes the DMG. See the comment at the top of the script.

## License

[MIT](LICENSE)
