# Changelog

## [1.4.0](https://github.com/Alizhan-T/AliSnow/releases/tag/v1.4.0) · 2027-01-01

Includes everything prepared for 1.3.3, which was never published.

### New

- Weather changes and the on/off switch fade smoothly: particles thin out one by one, drifts sink, and the next weather gathers in. Lock, sleep and fullscreen still hide the overlay at once.
- Sakura and Autumn pile up as individual overlapping petals and leaves on the bottom edge, windows and folders, and falling ones share the same shapes.
- Fireflies have a soft halo and a natural rhythm: they light up, fade and dart to a new spot in the dark.
- A sparkling ice-crystal snowflake floats after the cursor in Snow and Blizzard modes: it spins, leans into its motion, flashes when it catches the light, twinkles at the tips and sheds a little snow dust when flying fast. Off by default. Turn it on in Settings → **Snowflake Follows Cursor**.
- A seasonal icon sits next to the cursor and matches the weather, and snow, petals, leaves or droplets trail behind it. Turn either off in the menu: **Cursor Icon** and **Cursor Trail**.

### Performance

- Adaptive Frame Rate: after 3 seconds without cursor or window movement, a display drops to 20 FPS (30 FPS in Blizzard, Rain and Storm) and returns to the target rate on movement. Turn it off in Settings → Performance.
- Debris and the cursor trail simulate and draw only the slots in use instead of all 2048 on every frame.

### Fixed

- Weather now hides over native fullscreen apps and video on MacBooks with a notch.
- Turning weather off no longer makes it flash brighter or snaps the snow off windows.
- Windows below a maximized background window collect snow again, and weather keeps falling beneath stacked windows.
- Fireflies stay visible over windows with Reading Focus on.
- Snow on a window or folder no longer shows through other windows in front of it, and nothing lands on covered edges.
- Switching Spaces or bringing a window to the front no longer sets off avalanches from every covered window.
- Snow falls right after a window is closed or minimized with the mouse instead of hanging in the air for up to 2.5 seconds.
- Storm streaks were drawn upside down; the bright head now leads the fall.
- A light left wind in Blizzard no longer blows to the right.
- Petals and leaves from the cursor and avalanches use the new shapes instead of round blobs.
- The Cursor Icon button no longer looks active in weather where nothing is shown.
- Fixed Auto-Comfort never reacting to low screen brightness on Apple silicon.
- Reduce Motion now always calms the animation and disables lightning, even with Auto-Comfort off.
- Fixed animation losing precision and eventually freezing after days of continuous running.

### Prepared for 1.3.3

- Settings changes and slider drags no longer query display brightness through IOKit; the comfort environment is cached and refreshed by the comfort timer and by power, accessibility, wake and unlock events.
- **Check for Updates** works in pre-release builds (`1.4.0-beta.1`) and explains GitHub rate limits.
- **Launch at Login** reflects the real login item state, asks for approval in System Settings when macOS requires it, and shows registration errors.
- The particle readout no longer depends on display order.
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
