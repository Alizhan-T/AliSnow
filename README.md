# AliSnow

A native macOS atmospheric weather overlay powered by **Metal** and **SwiftUI** — designed with an Alcove-inspired dark glass Menu Bar HUD, 7 GPU-accelerated weather vibes, crisp 1px linear-blended rendering, Eye Comfort & Reading Focus, and live snow/petal accumulation on screen edges, windows, and Finder desktop folders.

## Weather Modes

| Mode | Visual Vibe & Physics |
| :--- | :--- |
| **Snow** | Crisp 1px anti-aliased snowflakes with foreground crystal glint, depth parallax, and sculpted snowdrifts. |
| **Blizzard** | Gusting horizontal wind waves with energy-conserving velocity stretch (anti-strobe) and rapid drift buildup. |
| **Rain** | Subpixel-stable rain streaks, invisible **cursor umbrella shield**, reflective water sheen, and splash bursts. |
| **Storm** | Heavy downpour with wind gusts, intense splashes, and comfort-aware atmospheric lightning flashes. |
| **Sakura** | Tumbling cherry blossom petals with 3D flutter oscillation and crisp pink fallen petal carpets. |
| **Autumn** | Warm gold, amber, and crimson falling leaves gliding gently onto ledges and the bottom edge. |
| **Fireflies** | Crisp warm-gold and mint night orbs pulsing gently and swirling around your cursor. |

## Features

- **Crisp Retina & 1x Rendering** — exact native physical pixel `drawableSize` (no upscaling blur), DPI-consistent logical particle sizing, analytic 1px `fwidth` edges, and gamma-correct linear sRGB premultiplied alpha blending (`.bgra8Unorm_srgb`).
- **Eye Comfort & Reading Focus** — quick **Comfort** toggle and **Eye Comfort** softening slider in the Menu Bar HUD, plus smooth **Reading Focus** that gently fades weather particles over open application windows with event-driven & interpolated tracking (no jumping while dragging windows).
- **Auto-Comfort** — automatically softens contrast, speed, and intensity at night (21:00–07:00), at low screen brightness, under macOS **Reduce Motion** (also disables storm flashes), and in **Low Power Mode**.
- **Alcove-Style Menu Bar HUD & Settings** — dark translucent glass popover with dynamic mode-tinted glow, tactile weather cards, intensity/wind/comfort sliders, quick toggles, live shader/GPU error reporting, and a native Settings window (`General`, `Surfaces`, `Performance`).
- **Surface Accumulation & Collisions** — snowdrifts, fallen petals/leaves, and rain splashes collect along the bottom edge of the screen, on top of open application windows (zero permissions needed), and on **Finder desktop folders** (via Accessibility permission). Display changes preserve existing snowdrifts per `CGDirectDisplayID`.
- **Zero-Idle Efficiency** — Metal compute + instanced quad rendering, real `MTKView` suspension when paused (**0% CPU/GPU**), and automatic 30 FPS throttling in Low Power Mode.
- **App Sandbox Disabled** — ready for direct macOS distribution and Finder desktop integration.

## Installation / Установка

Grab the latest Universal macOS `.dmg` (Apple Silicon & Intel) from [GitHub Releases](https://github.com/Alizhan-T/AliSnow/releases/latest), open it, and drag **AliSnow** into **Applications**.

### Why AliSnow is not notarized / Почему приложение не нотаризовано
AliSnow is a free, open-source indie project signed with a local **ad-hoc signature** (`codesign --force --deep --sign -`) rather than a paid Apple Developer Program (\$99/year) notarization certificate. Every line of source code is public in this repository, and you can inspect or build it from scratch with Xcode at any time.

### First Launch on macOS / Первый запуск на macOS
1. Open `AliSnow-<version>.dmg` and drag **AliSnow** to **Applications** (*Программы*).
2. Launch **AliSnow**. macOS Gatekeeper will warn that the app is not notarized — click **Done** (*Готово*).
3. Open **System Settings → Privacy & Security** (*Системные настройки → Конфиденциальность и безопасность*), scroll down, click **Open Anyway** (*«Всё равно открыть»*) next to AliSnow, and confirm with your password or Touch ID.
4. **Fallback (Terminal):** if the button does not appear, clear the quarantine attribute manually:
   ```bash
   xattr -dr com.apple.quarantine /Applications/AliSnow.app
   ```

### Homebrew (Personal Tap)
A ready-to-use Cask formula and setup guide for a personal Homebrew tap are located in [docs/homebrew-tap/](docs/homebrew-tap/README.md).

### Releasing & Sparkle EdDSA Updates
Pushing any `v*` tag (e.g., `git tag v1.2.0 && git push origin v1.2.0`) triggers [`.github/workflows/release.yml`](.github/workflows/release.yml):
- Runs unit tests (`AliSnowTests`), builds a Universal (`arm64` + `x86_64`) Release `.app` with `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` derived from the tag, ad-hoc signs it, packages the `.dmg`, computes `SHA256SUMS.txt`, and publishes a GitHub Release with auto-generated changelog and first-launch instructions.
- **Optional Sparkle EdDSA signing:** configure repository secret `SPARKLE_PRIVATE_KEY` and repository variable `SPARKLE_PUBLIC_KEY` (injected into `Info.plist` as `SUPublicEDKey`) to automatically sign releases and publish `appcast.xml`.

## Requirements

- macOS 14.0+
- Xcode 16+ (Apple Silicon & Intel)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) *(optional, for regenerating `.xcodeproj` from `project.yml`)*

## Getting Started

### Using Xcode
```bash
open AliSnow.xcodeproj
```
Press **Cmd + R** — your desktop atmosphere starts immediately and the live weather icon appears in the Menu Bar.

### Using Terminal (`xcodebuild`)
```bash
xcodebuild -project AliSnow.xcodeproj -scheme AliSnow -configuration Debug -derivedDataPath build/DerivedData build
open build/DerivedData/Build/Products/Debug/AliSnow.app
```

### Running Unit Tests
```bash
xcodebuild -project AliSnow.xcodeproj -scheme AliSnow -configuration Debug -derivedDataPath build/DerivedData test
```

### Build Release `.dmg` Installer & Install to `/Applications`
```bash
./scripts/build-dmg.sh 1.0.0
```
This produces a Universal (`arm64` + `x86_64`) Release build and packages `dist/AliSnow-1.0.0.dmg` with an `Applications` drag-and-drop shortcut. To install directly on your Mac:
```bash
rm -rf /Applications/AliSnow.app && cp -R build/ReleaseBuild/Build/Products/Release/AliSnow.app /Applications/AliSnow.app
```

> **Note:** AliSnow prefers precompiled `default.metallib` when available and falls back (with per-device caching) to runtime compilation of `SnowShaders.metal` if the offline Metal Toolchain is not installed, surfacing any shader error directly in the HUD and Settings UI.

## Project Structure

```text
AliSnow/
├── AliSnowApp.swift             # Entry point, MenuBarExtra, Settings window, display-preserving overlay manager
├── WeatherPreset.swift          # 7 weather modes, palettes, defaults, persistent AppSettings
├── ComfortPolicy.swift          # Auto-Comfort rules (Night, Low Brightness, Reduce Motion, Low Power)
├── HeightmapModel.swift         # Pure heightmap accumulation/diffusion/brush model
├── MenuBarHUDView.swift         # Alcove-inspired dark glass Menu Bar HUD
├── SettingsView.swift           # Native macOS Settings window (General, Surfaces, Performance)
├── DesktopObstacleTracker.swift # Event-driven scanner & smooth interpolator for windows & Finder icons
├── SnowRenderer.swift           # Metal pipelines, linear sRGB blending, native DPI sync & shader diagnostics
├── SnowShaders.metal            # 7-mode GPU physics, fwidth 1px AA, Reading Focus, snowdrifts & lightning
└── Assets.xcassets              # App icon and accent color assets
AliSnowTests/
└── AliSnowLogicTests.swift      # Unit tests for settings, comfort policy, heightmap & obstacle geometry
AliSnow.xcodeproj/               # macOS SwiftUI Xcode project (App Sandbox disabled)
project.yml                      # XcodeGen specification
```
