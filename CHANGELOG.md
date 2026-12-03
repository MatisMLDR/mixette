# Changelog

All notable changes to Mixette are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project uses [Semantic Versioning](https://semver.org/).

## [Unreleased]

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
