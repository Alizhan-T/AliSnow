<div align="center">

<img src="docs/images/app-icon.png" alt="AliSnow App Icon" width="112" height="112" />

# AliSnow

**Native macOS atmospheric desktop weather powered by Metal & SwiftUI**

*Crystalline 6-arm snowflakes, rain umbrella cursor, sakura petals, fireflies, window snow avalanches & Santa's snowplow — all GPU-accelerated with an Alcove-inspired dark glass Menu Bar HUD.*

<p>
  <a href="https://github.com/Alizhan-T/AliSnow/releases/latest">
    <img src="https://img.shields.io/github/v/release/Alizhan-T/AliSnow?style=for-the-badge&logo=apple&label=Download%20DMG&color=2563EB" alt="Download Latest Release" />
  </a>
  <img src="https://img.shields.io/badge/macOS-14.0%2B-111827?style=for-the-badge&logo=macos&logoColor=white" alt="macOS 14.0+" />
  <img src="https://img.shields.io/badge/Universal-Apple%20Silicon%20%26%20Intel-1F2937?style=for-the-badge" alt="Universal Binary" />
  <img src="https://img.shields.io/badge/Swift%206-Metal%20GPU-F05138?style=for-the-badge&logo=swift&logoColor=white" alt="Swift 6 + Metal" />
</p>

<br />

<img src="docs/images/hero-banner.jpg" alt="AliSnow Desktop Showcase" width="100%" />

</div>

---

## 7 Atmospheric Weather Modes

<div align="center">
  <img src="docs/images/weather-modes.jpg" alt="AliSnow Weather Modes — Snow, Rain Umbrella, Sakura, Fireflies" width="100%" />
</div>

<br />

| Mode | Visual Craft & Physics |
| :--- | :--- |
| **Snow** | Multi-variety snowflakes — 6-arm dendritic ice crystals, irregular cottony fluff, and hex prisms (never flat round dots) with crystalline bottom snowdrifts. |
| **Blizzard** | Gusting wind waves with energy-conserving velocity stretch (anti-strobe) and fast drift buildup. |
| **Rain** | Subpixel-stable diagonal rain streaks, an invisible **cursor umbrella shield**, crisp water-line sheen, and splash bursts. |
| **Storm** | Heavy downpour with wind gusts, intense splashes, and comfort-aware atmospheric lightning edge flashes. |
| **Sakura** | Tumbling cherry blossom petals with 3D flutter oscillation and soft pink fallen petal carpets. |
| **Autumn** | Warm gold, amber, and crimson falling leaves gliding gently onto ledges and the bottom edge. |
| **Fireflies** | Serene night atmosphere with pulsing warm-gold and mint bokeh orbs swirling around your cursor. |

---

## Interactive Physics & Santa's Snowplow

<div align="center">
  <img src="docs/images/santa-snowplow.png" alt="Santa Snowplow Truck" width="320" />
</div>

- **Continuous Cursor Snow Carving:** Sweep your cursor across bottom snowdrifts or window/folder snow caps — carving runs along the continuous `[prevMouse, mouse]` motion segment so even a fast swipe cuts a clean trench in one pass and kicks up a directional plume of snow clumps & powder.
- **Window-Close & Shake Snow Avalanches:** Let snow accumulate on top of any open window, then close (`Cmd + W`), minimize, hide, or shake it — the entire snow cap breaks into physical chunks that tumble downward under gravity, bounce off lower windows, and pile into the bottom snowdrift.
- **Santa's Red Snowplow Truck:** When bottom snowdrifts grow deep (or anytime you press **Santa** in the Menu Bar HUD), Santa drives across the bottom edge with gifts in the truck bed, glowing headlight cone, blinking amber roof beacon, and a curved golden blade throwing a fountain of snow as he clears the drifts.

---

## Crisp Rendering & Eye Comfort

Designed to look sharp without fatiguing your eyes during long coding or reading sessions:

- **Native Physical Pixels & 1px Edges:** Locks `MTKView.drawableSize` to exact `convertToBacking` pixels on both Retina and 1x external monitors (no upscaling blur) with analytic 1px `fwidth` edges and true gamma-correct linear blending (`.bgra8Unorm_srgb` + `srgbToLinear`).
- **Reading Focus:** Smoothly dims particles over open application windows with event-driven & per-frame interpolated obstacle tracking — zero jumping when dragging windows.
- **Eye Comfort & Auto-Comfort:** Quick **Comfort** toggle and softening slider in the Menu Bar HUD, plus automatic comfort adaptation at **Night (21:00–07:00)**, at **Low Screen Brightness**, under macOS **Reduce Motion** (slows motion & disables storm lightning), and in **Low Power Mode**.
- **Display-Preserving Overlays:** Reconciles overlay windows by `CGDirectDisplayID` so changing display layout or scaling preserves accumulated snowdrifts.

---

## How to Download & Open on Your Mac

### Step 1 — Download the latest `.dmg`
1. Open [**GitHub Releases (Latest)**](https://github.com/Alizhan-T/AliSnow/releases/latest).
2. Under **Assets**, download **`AliSnow-<version>.dmg`** (Universal binary for both Apple Silicon M1–M4 and Intel Macs, macOS 14.0+).

### Step 2 — Install into Applications
1. Double-click the downloaded `AliSnow-*.dmg`.
2. Drag **AliSnow** into the **Applications** (*Программы*) folder.
3. Eject the disk image and open **AliSnow** from **Applications** or **Spotlight** (`Cmd + Space` → `AliSnow`).

### Step 3 — Allow First Launch (Gatekeeper)

> **Why does macOS show a warning on first launch?**
> AliSnow is a free, open-source indie project signed with a local **ad-hoc signature** (`codesign --force --deep --sign -`) rather than a paid Apple Developer Program (\$99/year) notarization certificate. Every line of source code is public right here in this repository — you can inspect everything or build it yourself with Xcode.

1. Launch **AliSnow** once. macOS will show a Gatekeeper dialog — click **Done** (*Готово*).
2. Open **System Settings → Privacy & Security** (*Системные настройки → Конфиденциальность и безопасность*).
3. Scroll down to the Security section, click **Open Anyway** (*«Всё равно открыть»*) next to **AliSnow**, and confirm with Touch ID or your password.
4. **Alternative (Terminal one-liner):** If the button doesn't appear, clear the quarantine attribute directly:
   ```bash
   xattr -dr com.apple.quarantine /Applications/AliSnow.app
   open /Applications/AliSnow.app
   ```

### Step 4 — Optional: Finder Desktop Folders
Snow caps on **open application windows** and **bottom snowdrifts** work immediately with **zero permissions**. If you also want snow to rest on your **Finder desktop folders**, open **Menu Bar → Settings → Surfaces** and click **Request Permission** to enable Accessibility for AliSnow.

### Optional: Install via Personal Homebrew Tap
See [docs/homebrew-tap/README.md](docs/homebrew-tap/README.md) for the Cask formula (`docs/homebrew-tap/Casks/alisnow.rb`) and tap setup instructions.

---

## Architecture & GPU Pipeline

```mermaid
flowchart LR
    A["DesktopObstacleScanner<br/>(Windows + Cached Finder Icons)"] --> B["ObstacleInterpolator<br/>(Smooth Glide + Avalanche Events)"]
    C["AppSettings + ComfortPolicy<br/>(Night · Brightness · Reduce Motion · Low Power)"] --> D["SnowRenderer (Metal)"]
    B --> D
    E["SantaPlowState<br/>(Auto / Manual Plow)"] --> D

    subgraph GPU["Metal GPU Frame (Single Command Buffer)"]
        direction TB
        G1["Compute: updateWeather<br/>(7 modes + segment cursor wake)"] --> G2["Compute: updateDebris<br/>(Gravity, bounce & redeposit)"]
        G2 --> G3["Compute: smoothAccumulation<br/>(Segment carving + Santa blade + diffusion)"]
        G3 --> G4["Render (.bgra8Unorm_srgb linear)<br/>Lightning -> Drifts -> Caps -> Crystals -> Debris -> Santa"]
    end

    D --> GPU
```

### Performance & Efficiency
- **Idle-Zero Pause:** Turning snow off renders one transparent clear frame and suspends `MTKView` (`0% CPU / 0% GPU`).
- **Idle Fast Paths:** Skips obstacle GPU uploads when windows are settled, skips debris compute/render passes when no chunks are airborne, caches Finder icons for 8s, and scans fast (120 ms) only while dragging windows.
- **Measured Footprint (Apple M2):** **~3.5–4.5% CPU** at 60 FPS (**~2% CPU** at 30 FPS Eco), **~125 MB RAM** (primarily the full-screen transparent `MTKView` drawables).

---

## Build from Source & Tests

### Requirements
- macOS 14.0+
- Xcode 16+ (Apple Silicon & Intel)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) *(optional, for regenerating `.xcodeproj` from `project.yml`)*

### Run in Xcode
```bash
git clone https://github.com/Alizhan-T/AliSnow.git
cd AliSnow
open AliSnow.xcodeproj
```
Press **Cmd + R** — your desktop atmosphere starts immediately and the live weather icon appears in the Menu Bar.

### Build, Test & Package via Terminal
```bash
# Run unit tests (AppSettings, ComfortPolicy, Heightmap, Obstacles, SantaPlow)
xcodebuild -project AliSnow.xcodeproj -scheme AliSnow -configuration Debug -derivedDataPath build/DerivedData test

# Build Universal Release .app (arm64 + x86_64) & package dist/AliSnow-1.3.2.dmg
./scripts/build-dmg.sh 1.3.2
```

> **Metal Shader Loading:** AliSnow prefers precompiled `default.metallib` when available and automatically falls back (with per-device caching) to runtime compilation of bundled `SnowShaders.metal`, surfacing any shader or GPU error directly in the Menu Bar HUD and Settings UI.

### Automated GitHub Releases & Sparkle EdDSA
Pushing any `v*` tag (`git tag -a v1.3.2 -m "AliSnow v1.3.2" && git push origin v1.3.2`) triggers [`.github/workflows/release.yml`](.github/workflows/release.yml): runs unit tests, builds a Universal ad-hoc signed `.app`, packages `AliSnow-<version>.dmg` + `SHA256SUMS.txt`, optionally signs with Sparkle EdDSA (`SPARKLE_PRIVATE_KEY` secret + `SPARKLE_PUBLIC_KEY` variable → `appcast.xml`), and publishes a GitHub Release with changelog and first-launch instructions.

---

## Project Structure

```text
AliSnow/
├── AliSnowApp.swift             # Entry point, MenuBarExtra, Settings window, display-preserving overlay manager
├── WeatherPreset.swift          # 7 weather modes, palettes, defaults, persistent AppSettings
├── ComfortPolicy.swift          # Auto-Comfort rules (Night, Low Brightness, Reduce Motion, Low Power)
├── HeightmapModel.swift         # Pure heightmap accumulation/diffusion/brush model
├── SantaPlowController.swift    # Santa snowplow state machine & procedural CoreGraphics truck sprite
├── MenuBarHUDView.swift         # Alcove-inspired dark glass Menu Bar HUD
├── SettingsView.swift           # Native macOS Settings window (General, Surfaces, Performance)
├── DesktopObstacleTracker.swift # Event-driven scanner, smooth interpolator & avalanche triggers
├── SnowRenderer.swift           # Metal pipelines, linear sRGB blending, debris physics & shader diagnostics
├── SnowShaders.metal            # 15 GPU kernels/shaders (6-arm crystals, fluff, carving, debris & Santa)
├── Info.plist                   # Sparkle SUFeedURL & SUPublicEDKey configuration
└── Assets.xcassets              # Squircle macOS AppIcon & accent color
AliSnowTests/
└── AliSnowLogicTests.swift      # 9 XCTest unit tests covering settings, comfort, heightmap, obstacles & Santa
docs/
├── images/                      # README hero banner, weather grid, app icon & Santa sprite
└── homebrew-tap/                # Personal Homebrew Cask formula & tap guide
scripts/
└── build-dmg.sh                 # Universal Release builder, ad-hoc signer & DMG packager
```
