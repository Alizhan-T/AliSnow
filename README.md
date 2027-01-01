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
| **Fireflies** | Serene night atmosphere with softly glowing warm-gold and mint fireflies that blink, fade and dart around your cursor. |

---

## Interactive Physics & Santa's Snowplow

<div align="center">
  <img src="docs/images/snowplow-preview.gif" alt="Animated illustration of falling snow and Santa’s plow clearing a drift" width="496" />
  <p>Animated preview using the project’s snowplow sprite.</p>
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

Check the release notes for the signing status of your download: builds without a Developer ID are ad-hoc signed. If you trust this build, launch it once, open **System Settings → Privacy & Security**, and use **Open Anyway** for AliSnow. Developer ID builds can be notarized with the [release signing workflow](docs/distribution.md).

### Step 4 — Optional: Finder Desktop Folders
Snow caps on **open application windows** and **bottom snowdrifts** work immediately with **zero permissions**. If you also want snow to rest on your **Finder desktop folders**, open **Menu Bar → Settings → Surfaces** and click **Request Permission** to enable Accessibility for AliSnow.

### Optional: Install via Personal Homebrew Tap
See the [tap setup and installation guide](docs/homebrew-tap/README.md). The release workflow updates the public tap with the digest of each stable DMG; the cask copy in `docs/homebrew-tap` is a bootstrap snapshot.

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
- **Zero-Work Idle, Lock, Sleep & Fullscreen Suspension:** Turning weather off, locking the screen, putting the display to sleep, switching user sessions, entering a native macOS Fullscreen Space, or covering the display with a fullscreen app/video pauses `MTKView`, orders out the overlay window, removes the global drag event monitor, and stops all periodic timers.
- **Zero-Allocation Hot Path & Native Status Bar:** Uses pre-allocated obstacle scratch buffers inside `SnowRenderer.draw(in:)`, skips `smoothAccumulation` when accumulation is disabled, clamps `preferredFramesPerSecond` to the display refresh rate, guards `@Published` writes against unchanged values, and hosts the Menu Bar HUD lazily via `NSStatusItem` + `NSPopover` (avoiding SwiftUI `MenuBarExtra`'s status-item replicant redraw loop and detaching SwiftUI view graphs when closed).
- **Idle Fast Paths:** Skips obstacle GPU uploads when windows are settled, skips debris compute/render passes when no chunks are airborne, caches Finder icons for 8 s, adds timer coalescing tolerances, and skips IOKit brightness queries when Auto-Comfort is off.

#### Measured Footprint — Before vs After

> These figures were measured on November 30, 2026, before the cursor effects, petal piles and Adaptive Frame Rate in 1.4.0. They have not been repeated for 1.4.0.

Measured on **MacBook Air (Apple M2, 8 GB, macOS 27.2.1, Built-in Liquid Retina 2560×1664 @ 2x, 60 Hz)** using Release builds, **Snow** preset at **60% intensity**, 30 one-second samples per scenario via `top -l 31 -s 1 -pid <pid> -stats pid,command,cpu,mem,threads` (the same process sampler used in [scripts/profile-energy.sh](scripts/profile-energy.sh), run without `sudo powermetrics`):

| Scenario | Before (Median / Mean CPU · RAM) | After (Median / Mean CPU · RAM) | Improvement |
| :--- | :--- | :--- | :--- |
| **Active** (Snow, 60 FPS) | `10.20%` / `9.35%` (peak `12.00%`) · `122 MB` | **`6.20%`** / **`6.27%`** (peak `7.60%`) · `122 MB` | **-39% median CPU** |
| **Eco** (Snow, 30 FPS) | `8.10%` / `6.85%` (peak `10.10%`) · `92 MB` | **`4.00%`** / **`3.98%`** (peak `4.50%`) · `122 MB` | **-51% median CPU** |
| **Paused** (weather off) | `0.00%` / `0.73%` (peak `3.20%`) · `51 MB` | **`0.00%`** / **`0.00%`** (peak **`0.00%`**) · **`20 MB`** | **0.00% peak CPU · -61% RAM** |

---

## Settings and Updates

Snow and Blizzard use an 18-point cursor brush. Move the pointer through a drift or along a window or desktop folder to clear only the touched section. New installations start at 30 FPS. An explicitly saved frame rate is kept, and you can change it under **Settings → Performance**.

AliSnow remembers the last intensity and wind for each weather mode. In Settings, use **Reset This Weather Preset** to restore its defaults. Choose **Check for Updates** to compare your installed version to the newest stable GitHub release (pre-release builds are offered the matching stable release). If **Launch at Login** needs your approval, Settings links straight to **System Settings → Login Items**. The menu and settings are available in English and Russian.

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
Install the Metal toolchain component if Xcode requests it. Press **Cmd + R** — your desktop atmosphere starts immediately and the live weather icon appears in the Menu Bar.

### Build, Test & Package via Terminal
```bash
# Run unit tests (AppSettings, ComfortPolicy, Heightmap, Obstacles, SantaPlow)
xcodebuild -project AliSnow.xcodeproj -scheme AliSnow -configuration Debug -derivedDataPath build/DerivedData test

# Build Universal Release .app (arm64 + x86_64) & package dist/AliSnow-1.4.0.dmg
./scripts/build-dmg.sh 1.4.0
```

> **Metal Shader Loading:** AliSnow prefers precompiled `default.metallib` when available and automatically falls back (with per-device caching) to runtime compilation of bundled `SnowShaders.metal`, surfacing any shader or GPU error directly in the Menu Bar HUD and Settings UI.

### Automated GitHub Releases
Version tags trigger [.github/workflows/release.yml](.github/workflows/release.yml). The workflow tests, builds both architectures, signs and packages the DMG, publishes its SHA-256 digest, and can update the external Homebrew tap. Updates are checked on demand via **Settings → General → Check for Updates** (`ReleaseChecker.swift`). Optional Developer ID notarization requires maintainer credentials (`NOTARIZE_RELEASES=true`). [Distribution configuration](docs/distribution.md) · [Homebrew tap](docs/homebrew-tap/README.md)

---

## Project Structure

```text
AliSnow/
├── AliSnowApp.swift             # Entry point, AppKit status bar host, display-preserving overlay manager
├── WeatherPreset.swift          # 7 weather modes, palettes, defaults, persistent AppSettings
├── ComfortPolicy.swift          # Auto-Comfort & idle/lock/fullscreen suspension policies
├── HeightmapModel.swift         # Pure heightmap accumulation/diffusion/brush model
├── CursorSnowflake.swift        # Sparkling ice-crystal snowflake cursor follower state & uniforms
├── SantaPlowController.swift    # Santa snowplow state machine & procedural CoreGraphics truck sprite
├── ReleaseChecker.swift         # On-demand GitHub Releases version check
├── MenuBarHUDView.swift         # Alcove-inspired dark glass Menu Bar HUD
├── SettingsView.swift           # Native macOS Settings window (General, Surfaces, Performance)
├── DesktopObstacleTracker.swift # Event-driven scanner, fullscreen detector, interpolator & avalanches
├── SnowRenderer.swift           # Metal pipelines, linear sRGB blending, debris physics & shader diagnostics
├── SnowShaders.metal            # 17 GPU kernels/shaders (6-arm crystals, fluff, carving, debris, Santa & cursor flake)
└── Assets.xcassets              # Squircle macOS AppIcon & accent color
AliSnowTests/
├── AliSnowLogicTests.swift      # Unit tests for settings, comfort, geometry, drifts & Santa
└── RegressionTests.swift        # Regression tests (presets, release versions, shader kernels)
AliSnowUITests/
└── MenuTests.swift              # Menu bar → Settings UI smoke test
docs/
├── images/                      # README hero banner, weather grid, app icon & Santa sprite
├── homebrew-tap/                # Personal Homebrew Cask formula & tap guide
├── distribution.md              # Developer ID signing & notarization setup
└── performance.md               # Measurement method and results
scripts/
├── build-dmg.sh                 # Universal Release builder, signer & DMG packager
├── notarize-dmg.sh              # Notarizes and staples a Developer ID DMG
├── profile-energy.sh            # CPU / energy sampling for a running build
└── render-cask.py               # Renders the Homebrew cask for a published DMG
```

## Project resources

[Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [Security reporting](SECURITY.md) · [Performance measurements](docs/performance.md) · [Apache License 2.0](LICENSE)
