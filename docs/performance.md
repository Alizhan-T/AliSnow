# Measuring background cost

The test suite records clock, process CPU and memory metrics for 64 moving-window entries. The Metal integration test dispatches the production collision kernel twice with Reading Focus enabled and compares window deposits. Runners without a Metal device skip that GPU test.

On a physical Mac, launch the Release build and keep other workloads, display configuration, brightness, window layout and Low Power Mode constant. Let the scene settle for a minute. Record the OS, chip, display scale, weather preset, intensity and FPS.

| Scenario | Menu settings | Command |
| --- | --- | --- |
| Active | Snow, 60 FPS | bash scripts/profile-energy.sh active |
| Eco | Same scene, 30 FPS | bash scripts/profile-energy.sh eco |
| Paused | Turn weather off | bash scripts/profile-energy.sh paused |

The script samples AliSnow CPU and resident memory alongside powermetrics for 30 seconds. Process GPU time and energy estimates depend on the hardware and OS. System power is not app-only wattage. Repeat each scenario three times and compare the median on the same Mac. In Instruments, use Metal System Trace to check that the paused renderer submits its last clear frame and then stops. Measurements live in build/profiles.
