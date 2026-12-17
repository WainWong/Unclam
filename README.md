<div align="center">
  <img src="docs/icon.png" width="128" height="128" alt="Unclam App Icon" />
  <h1>Unclam</h1>
  <p>
    <strong>Keep your MacBook lid open. Turn the built-in display off.</strong><br />
    A lightweight native macOS menu-bar utility for Apple Silicon MacBooks that cleanly soft-disconnects the built-in display whenever an external monitor is connected — while preserving True Tone, Touch ID, and open-lid ergonomics.
  </p>
  <p>
    <a href="https://github.com/WainWong/Unclam/releases">
      <img src="https://img.shields.io/badge/version-0.2.4-2B50EC?style=flat-square" alt="Version 0.2.4" />
    </a>
    <img src="https://img.shields.io/badge/macOS-14%2B-1D3B94?style=flat-square" alt="macOS 14+" />
    <img src="https://img.shields.io/badge/Apple_Silicon-arm64-29B6F6?style=flat-square" alt="Apple Silicon" />
    <img src="https://img.shields.io/badge/Swift-6.0-F25C36?style=flat-square" alt="Swift 6.0" />
    <a href="LICENSE">
      <img src="https://img.shields.io/badge/license-MIT-1C5C59?style=flat-square" alt="MIT License" />
    </a>
  </p>
  <p>
    <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a>
  </p>
</div>

---

## Why Unclam?

Traditional macOS clamshell mode forces you to close your MacBook lid, which disables the built-in True Tone ambient light sensor, blocks Touch ID / keyboard / trackpad, hurts thermal airflow, and puts your Mac to sleep the moment your external display powers off.

**Unclam** solves this cleanly in software: keep your MacBook lid open on your desk, and Unclam removes the built-in panel from macOS's active display topology whenever a physical external monitor is online — then restores it automatically the instant you unplug or power off the monitor.

---

## Key Features

- **True Soft-Disconnect (No Cursor Drift, No Mirroring Hack)**: Removes the built-in display directly from the active desktop topology rather than dimming backlight to zero or mirroring displays — zero invisible screen edges, zero aspect-ratio black bars, and full True Tone preservation on your external monitor.
- **Unmistakable Menu-Bar UI**: Pure vector `20×18pt` monochrome template icons reflect your live physical screen state at a glance (external only / dual display / built-in only), show your connected monitor's real name (e.g., `U2790B`), and ship with native `English` & `简体中文` localization.
- **Four-Layer Anti-Lockout Safety Net**:
  1. **Session-only changes (`.forSession`)** expire when you log out or restart.
  2. **Display checks before and after disconnect** require an awake physical external monitor. With the lid open, Unclam tries to restore the built-in display immediately when the last monitor disconnects. After display-only sleep, it allows 0.8 seconds for the monitor to reconnect and checks immediately on unlock. After system sleep, Unclam first tries to restore the built-in display. It waits for an unlocked session, an awake built-in panel, and an awake physical monitor with a stable display configuration for 1.8 seconds before switching back.
  3. **15-second first-disconnect confirmation** pauses single-external mode and attempts to restore the built-in display if the countdown expires or the configuration becomes invalid. If the Mac is asleep, recovery waits until it wakes.
  4. **Zero-Permission Global Rescue Hotkey (`⌃⌥⌘U`) + CLI `--restore`**: Uses Carbon `RegisterEventHotKey` (requires zero Accessibility or Input Monitoring permissions) so pressing `Control + Option + Command + U` immediately restores the built-in display and pauses single-external mode at any time.
- **Ultra-Lightweight Native AppKit**: Native arm64 binary, no Dock icon (`LSUIElement`), zero third-party dependencies, native macOS 26+ layered Liquid Glass (`Default` / `Dark` / `Clear`) app icon in Releases, and builds cleanly locally with Command Line Tools alone (no full `Xcode.app` required).

---

## Download & Install

1. Download the latest `Unclam-v*-macos-arm64.zip` from [GitHub Releases](https://github.com/WainWong/Unclam/releases/latest).
2. Double-click the `.zip` archive to extract `Unclam.app` and drag it into `/Applications`.
3. Because this free open-source release uses ad-hoc signing (not notarized with a paid Apple Developer ID), macOS Gatekeeper may block the first launch from a browser download. Remove the quarantine attribute once in Terminal, then open Unclam normally:

```bash
xattr -dr com.apple.quarantine /Applications/Unclam.app
open /Applications/Unclam.app
```

---

## Build from Source

Requires **macOS 14+** and **Xcode Command Line Tools** (`xcode-select --install`).

```bash
# 1. Run simulated display tests for disconnect, recovery, sleep and wake
swift test

# 2. Build and ad-hoc sign dist/Unclam.app (Release, arm64)
chmod +x Scripts/build-app.sh
./Scripts/build-app.sh

# 3. Install into /Applications (required for native Launch at Login)
cp -R dist/Unclam.app /Applications/
open /Applications/Unclam.app
```

> **Optional**: To regenerate `Resources/AppIcon.icns` or `docs/icon.png` from the lossless pure-vector CoreGraphics source, run `swift Scripts/generate-app-icon.swift`.

---

## CLI Diagnostics & Emergency Restore

The bundled executable also serves as a CLI diagnostic and emergency recovery tool:

```bash
# Inspect current display topology, safety guards, and persisted preferences
/Applications/Unclam.app/Contents/MacOS/Unclam --status

# Force-restore the built-in display, pause single-external mode, and sync the live menu-bar app
/Applications/Unclam.app/Contents/MacOS/Unclam --restore
```

---

## Hardware & System Notes

- **A black external screen with only the pointer visible** can still appear awake to macOS. Unclam cannot verify that the desktop is visible. Press `⌃⌥⌘U` to pause automatic switching and restore the built-in display. Once you can use the built-in display, try reconnecting the external video cable.
- **Use Extended Display Mode**: Keep `System Settings → Displays` set to **Extended Display** (not Mirroring) so your external monitor and built-in display keep their native aspect ratios.
- **Brief Brightness Ramp on Re-Enable**: When the built-in display powers back on from a soft-disconnect, Apple's Display Coprocessor (DCP) briefly brings the panel up at its hardware default brightness (~`0.1–0.3s`) before macOS restores your saved brightness level.
- **Battery Power**: Best used while plugged into AC or USB-C PD monitor power; on pure battery with the built-in panel disconnected, prolonged screen lock may still trigger `powerd` system sleep.

---

## License

[MIT](LICENSE) © 2026 wainwong
