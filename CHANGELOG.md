# Changelog

## Unreleased

- Redesigned **Rain** and **Storm** modes: slender depth-varied raindrops with sharp heads, tapering fading tails, subtle per-drop tilt, cooler soft color, and reduced peak opacity (~0.35–0.44); 36% lighter Rain density and denser Storm without brightness stacking; replaced expanding splash rings with rare 2–3 foreground ballistic micro-droplets (0.20–0.35 s) on surfaces only; toned down bottom/window-top damp sheen; smoothed Storm lightning into a weak non-strobing atmospheric pulse that always disables under Reduce Motion.

## [1.3.3](https://github.com/Alizhan-T/AliSnow/releases/tag/v1.3.3) · 2026-11-30

- Dramatically reduced CPU & idle overhead: replaced SwiftUI `MenuBarExtra` with a lightweight AppKit `NSStatusItem` + lazy `NSPopover`, lowered the overlay level below the Menu Bar, and ordered out hidden overlay windows (0.00% CPU / 20 MB RAM when paused; -39% CPU at 60 FPS, -51% CPU at 30 FPS on Apple M2).
- Automatically suspend rendering, timers, and global drag monitoring on screen lock, display/system sleep, session switch, overlay occlusion, native Fullscreen Spaces, and borderless fullscreen apps/videos.
- Eliminated per-frame obstacle array allocations in `SnowRenderer.draw(in:)`, clamped target FPS to the display's maximum refresh rate, skipped accumulation compute passes when accumulation is off, guarded `@Published` updates against no-op writes, and skipped IOKit brightness queries when Auto-Comfort is disabled.
- Removed unused Sparkle configuration and appcast steps in favor of the built-in manual `ReleaseChecker`.
- Remember intensity and wind for each weather mode, with a per-mode reset.
- Keep Reading Focus independent from landing on windows. Suspend scanning on pause and coordinate CPU writes with GPU frame completion.
- Fix display brightness probing on systems with multiple display services.
- Add a manual release check, Russian interface translations, compiled Metal shaders (with graceful local fallback when Metal Toolchain is absent), pull request checks, rendering benchmarks and distribution tooling.

## [1.3.2](https://github.com/Alizhan-T/AliSnow/releases/tag/v1.3.2) · 2026-11-30

- Added crystalline snow, continuous cursor carving, avalanches and Santa’s snowplow.
- Added Reading Focus interpolation, adaptive comfort and display-aware rendering.
- Reduced idle work in obstacle tracking and debris simulation.

## [1.1.0](https://github.com/Alizhan-T/AliSnow/releases/tag/v1.1.0) and [1.0.0](https://github.com/Alizhan-T/AliSnow/releases/tag/v1.0.0) · 2026-11-25

Both DMG release workflows ran against the same source revision, 33ba714. These builds include seven weather modes, the menu bar HUD and surface accumulation.
