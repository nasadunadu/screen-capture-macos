<p align="center">
  <img src="ScreenCapture/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-256.png" width="116" alt="Screen Capture app icon">
</p>

<h1 align="center">Screen Capture for macOS</h1>

<p align="center">
  <strong>Native, private-by-design screenshot &amp; scrolling long-capture utility for Apple Silicon.</strong><br>
  Built with pure Swift, AppKit &amp; ScreenCaptureKit — 100% on-device, zero ads, zero paywalls, Apple Notarized.
</p>

<p align="center">
  <a href="https://github.com/nasadunadu/screen-capture-macos/releases/latest"><img src="https://img.shields.io/github/v/release/nasadunadu/screen-capture-macos?style=flat-square&amp;label=Release&amp;color=5A46E8" alt="Latest Release"></a>
  <a href="https://github.com/nasadunadu/screen-capture-macos/releases/latest"><img src="https://img.shields.io/github/downloads/nasadunadu/screen-capture-macos/total?style=flat-square&amp;label=Downloads&amp;color=059669" alt="Total Downloads"></a>
  <a href="https://github.com/nasadunadu/screen-capture-macos/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/nasadunadu/screen-capture-macos/ci.yml?branch=main&amp;style=flat-square&amp;label=CI" alt="CI Status"></a>
  <img src="https://img.shields.io/badge/Platform-macOS%2014%E2%80%9327%20%7C%20Apple%20Silicon-1E293B?style=flat-square" alt="Platform">
  <img src="https://img.shields.io/badge/Gatekeeper-Apple%20Notarized-2563EB?style=flat-square" alt="Apple Notarized">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-Apache%202.0-64748B?style=flat-square" alt="License"></a>
</p>

<p align="center">
  <a href="https://github.com/nasadunadu/screen-capture-macos/releases/latest/download/ScreenCapture-0.6.1-macos-arm64.dmg"><strong>⬇️ Download DMG (v0.6.1 · Apple Silicon)</strong></a>
  &nbsp;·&nbsp;
  <a href="#install"><strong>🍺 Install via Homebrew</strong></a>
  &nbsp;·&nbsp;
  <a href="README.zh-CN.md"><strong>简体中文文档</strong></a>
  &nbsp;·&nbsp;
  <a href="docs/PRIVACY.md">Privacy</a>
  &nbsp;·&nbsp;
  <a href="CHANGELOG.md">Changelog</a>
</p>

<p align="center">
  <img src="docs/images/hero-showcase-en.svg" width="100%" alt="Screen Capture v0.6.1 — Region Annotation, Privacy Redaction &amp; 60fps Scrolling Long Capture">
</p>

> 💡 **If Screen Capture saves you from bloated screenshot subscriptions or scrolling-stitch failures, please click ⭐ Star at the top-right to help more Mac users discover it!**

---

## Why Screen Capture?

Many macOS screenshot utilities start simple and gradually turn into bloated subscription suites with cloud accounts, intrusive background daemons, or brittle scrolling capture that stalls whenever a webpage has a sticky header or footer.

**Screen Capture** focuses relentlessly on the **two everyday jobs you actually need**:
1. **Instant Retina Screenshots & Inline Annotation** (`Command-4`) — Select, adjust with 4-corner purple rulers, annotate with precision vector tools, and copy/save lossless PNGs in milliseconds.
2. **Rock-Solid Scrolling Long Capture** (`Command-5`) — Live split-screen preview with automatic sticky header/footer deduplication, `1:1` native-pixel vertical seam refinement, and fast-scroll lookahead recovery.

### How It Compares

| Dimension | **Screen Capture (`v0.6.1`)** | macOS Built-in (`Cmd+Shift+4`) | Freemium Tools (`iShot / Xnip`) | Commercial Tools (`CleanShot X / Shottr`) |
| :--- | :--- | :--- | :--- | :--- |
| **Price & License** | **100% Free & Open Source (`Apache-2.0`)** | Free (System Built-in) | Closed-source Freemium / VIP Paywalls | Paid License (\$12–\$29+) / Closed-source |
| **Scrolling Long Capture** | **Yes — 60fps Subpixel Zero-Ghosting + Retina Live Preview** | ❌ Not supported | ⚠️ Often stalls or duplicates sticky footers / watermarked | ✅ Supported |
| **Inline Annotation & Redaction** | **Flat-Icon Glass Strip + Pixelate/Blur/Solid Redaction** | Separate slow Markup preview window | Heavy multi-row legacy toolbar | Modern floating toolbar |
| **`WindowServer` 120Hz Stability** | **Process-level `SCContentFilter` + Deferred Panel Retire** | Native | Legacy window filters prone to macOS 26/27 layer crashes | Varies |
| **Privacy & Network Boundary** | **Zero Network Access · 100% Local RAM** | Local | Often bundles analytics / cloud login | Optional cloud upload |
| **Apple Notarization** | **Developer ID Signed & Stapled** | System | App Store / Direct | Direct |

---

## Install

### Option 1: Homebrew Cask (Recommended for Developers)

```sh
brew tap nasadunadu/tap https://github.com/nasadunadu/screen-capture-macos.git
brew install --cask screencapture
```

### Option 2: Direct DMG Download

1. Download **[ScreenCapture-0.6.1-macos-arm64.dmg](https://github.com/nasadunadu/screen-capture-macos/releases/latest/download/ScreenCapture-0.6.1-macos-arm64.dmg)** (or the fallback `.zip` from [GitHub Releases](https://github.com/nasadunadu/screen-capture-macos/releases/latest)).
2. Open the DMG and drag **ScreenCapture** into **Applications**.
3. Launch **ScreenCapture** — it is signed with an Apple Developer ID and notarized by Apple, so Gatekeeper opens it cleanly without terminal workarounds.

---

## Key Highlights in `v0.6.1`

- **Direct Save-to-Local on Scrolling Long Capture (`LongCaptureActionBarView`)**:
  - Adds a dedicated **Save to Local** action beside Cancel and Confirm on the long-capture bar, caches the stitched full-resolution image across `NSSavePanel` cancellations so captures are never lost on `Escape`, and honors `copyAfterSave`.
- **60fps Subpixel Zero-Ghosting Long Capture Engine (`ScrollStitcher`)**:
  - Upgrades live scrolling capture to 60 fps with consistent BGRA/color-space normalization across Frame 0 and stream frames.
  - Evaluates 5-phase subpixel shifts (`-0.5` to `+0.5`) at 1:1 native resolution with gradient-weighted foreground scoring, peak-uniqueness checks, and clean interior seam selection (`chooseCleanInteriorSeam`) to eliminate text-stroke cuts, floating-button artifacts, and sticky-footer drift.
- **Retina-Sharp Live Rolling Side Preview (`LongCapturePreviewBuilder`)**:
  - Anchors horizontal preview width to the container's physical Retina pixels (`1.15x` native pass-through) and slices tall output into GPU-safe `2,048 px` tiles, rendering only the rolling visible window with zero blurriness regardless of scroll length.
- **Privacy Redaction Engine & Flat Toolbar Icons (`RedactionRenderer`)**:
  - Full-resolution Display P3 / sRGB privacy redaction supporting **Pixelate**, **Blur**, **Solid Black**, and **Solid White** in both **Rectangle** and **Brush** modes, paired with crisp flat `@1x`/`@2x` toolbar icon assets.
- **Strict Local-Only Architecture & 145 Automated Tests**: No WebViews, no accounts, no analytics, no cloud uploads, and zero third-party runtime dependencies — verified by 145 deterministic unit and real-world stress tests.

<p align="center">
  <img src="docs/images/settings.png" width="820" alt="Native Screen Capture settings with editable shortcuts">
</p>
<p align="center"><em>Native SwiftUI settings with click-to-record global shortcuts, output format controls, and permission diagnostics.</em></p>

---

## Default Shortcuts

| Action | Default Shortcut | Customizable |
| :--- | :--- | :--- |
| **Region Capture &amp; Annotation** | `Command-4` | ✅ Yes (**Settings → 截图**) |
| **Scrolling Long Capture** | `Command-5` | ✅ Yes (**Settings → 截图**) |
| **Cancel Active Capture / Export** | `Escape` | Built-in global safety key |

---

## System Requirements

- **Hardware**: **Apple Silicon (`arm64` — M1 / M2 / M3 / M4 / M5) Mac**. *(Intel Mac users can continue using the universal [v0.4.14 release](https://github.com/nasadunadu/screen-capture-macos/releases/tag/v0.4.14)).*
- **OS**: **macOS 14.0 (Sonoma) or later**, compatible with macOS 14–26 and macOS 27.
- **Permission**: macOS Screen Recording permission (requested only when your first capture starts; the app never records audio or video).

---

## Build &amp; Validate from Source

Open `ScreenCapture.xcodeproj` in Xcode 27+ and press `Command-R`, or build without code signing from the terminal:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project ScreenCapture.xcodeproj \
  -scheme ScreenCapture \
  -destination 'platform=macOS' \
  CODE_SIGNING_ALLOWED=NO build
```

Run the full validation suite (property-list lint, 145 deterministic unit tests, static analysis, `arm64` Release build, and DMG/ZIP packaging smoke test):

```sh
./scripts/ci.sh
```

---

## Repository Layout

- `ScreenCapture/App` — Silent menu-bar and Dock lifecycle management
- `ScreenCapture/Capture` — `SCContentFilter` display capture and adjustable selection overlay
- `ScreenCapture/Annotation` — Non-destructive vector annotation canvas and compact floating toolbar
- `ScreenCapture/LongCapture` — Stream collection, sticky-edge overlap matching, and `1:1` pixel stitching
- `ScreenCapture/Services` — Export pipeline, permission recovery, and global Carbon/AppKit hotkeys
- `ScreenCapture/Settings` — Local `UserDefaults` preferences and shortcut recorder
- `ScreenCaptureTests` — 145 deterministic unit and regression tests
- `Casks/screencapture.rb` — Official Homebrew Cask formula

## Contributing &amp; License

Read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request, and report security or privacy concerns via [SECURITY.md](SECURITY.md). Licensed under the [Apache License 2.0](LICENSE).
