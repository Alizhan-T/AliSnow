#!/usr/bin/env bash
# Run while AliSnow is open. Outputs contain system-level power estimates.
set -euo pipefail
mode="${1:-active}"
[[ "$mode" =~ ^(active|paused|eco)$ ]] || { echo "Use active, paused or eco"; exit 2; }
pid="$(pgrep -x AliSnow | head -1 || true)"
[[ -n "$pid" ]] || { echo "AliSnow is not running. Launch it first, then rerun this script." >&2; exit 1; }
out="build/profiles/$mode-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$out"
system_profiler SPHardwareDataType SPDisplaysDataType | sed '/Serial Number/d; /UUID/d; /UDID/d' > "$out/hardware.txt"
sw_vers >> "$out/hardware.txt"
# Cache sudo authorization before starting both measurements.
sudo -v
top -l 31 -s 1 -pid "$pid" -stats pid,command,cpu,mem,threads > "$out/process.txt" &
sample=$!
trap 'kill "$sample" 2>/dev/null || true' EXIT
sudo powermetrics -i 1000 -n 30 --show-process-energy --show-process-gpu > "$out/power.txt"
wait "$sample"
echo "$out"
