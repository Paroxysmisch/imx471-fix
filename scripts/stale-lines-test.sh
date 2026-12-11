#!/usr/bin/env bash
# Objective test for the IPU7 stale-cache-line bug (the coloured dashes).
# Run as your normal user; close camera apps first.
#
# Usage: scripts/stale-lines-test.sh [FRAMES]     (default 40)
#
# Captures raw Bayer frames with `cam` (role=raw), so the CPU reads each
# buffer, then counts for each frame the share of 64-byte blocks that are
# bit-identical to the same block 1..8 frames earlier. Sensor noise makes
# genuine repeats rare and equal at every distance. A stale cache line is an
# exact copy of the block from that buffer's previous use, so the bug shows
# up as an excess at one distance: the buffer count (4 with libcamera; the
# patch author measured 7.3% there on an unpatched driver).
#
# Exits non-zero if any distance exceeds the median of the others by more
# than 0.1 percentage points.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

require_non_root
require_cmd cam libcamera-tools
require_cmd python3 python3
python3 -c 'import numpy' 2>/dev/null || die "python3 numpy missing (sudo dnf install python3-numpy)"

FRAMES=${1:-40}
[[ $FRAMES =~ ^[0-9]+$ && $FRAMES -ge 16 ]] || die "FRAMES must be a number >= 16"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

info "capturing $FRAMES raw frames (wave a hand in front of the camera for a harder test)"
if ! timeout 120 cam -c 1 -s role=raw --capture="$FRAMES" --file="$TMP/f-#.bin" >"$TMP/cam.log" 2>&1; then
    tail -5 "$TMP/cam.log"
    die "cam capture failed (is another app using the camera?)"
fi
n=$(compgen -G "$TMP/f-*.bin" | wc -l)
[[ $n -ge 16 ]] || die "only $n frames captured"

info "driver: intel_ipu7_isys taint '$(cat /sys/module/intel_ipu7_isys/taint 2>/dev/null || echo ?)' (O = DKMS build, otherwise Fedora's)"
python3 - "$TMP" <<'PY'
import glob, sys
import numpy as np

files = sorted(glob.glob(sys.argv[1] + "/f-*.bin"))
frames = [np.fromfile(f, dtype=np.uint8) for f in files]
n = min(len(f) for f in frames) // 64 * 64
keys = [np.ascontiguousarray(f[:n]).view(np.dtype((np.void, 64))) for f in frames]
skip = 8  # ignore start-up frames
print(f"{len(frames)} frames, {n // 64} blocks of 64 bytes")
means = {}
for lag in range(1, 9):
    r = [np.mean(keys[i] == keys[i - lag]) for i in range(max(skip, lag), len(keys))]
    means[lag] = 100 * float(np.mean(r))
    print(f"  {lag} frame(s) back: {means[lag]:7.3f}% identical blocks (max {100 * max(r):.3f}%)")
bad = []
for lag, m in means.items():
    others = sorted(v for k, v in means.items() if k != lag)
    median = others[len(others) // 2]
    if m - median > 0.1:
        bad.append((lag, m, median))
if bad:
    for lag, m, med in bad:
        print(f"FAIL: excess at {lag} frame(s) back: {m:.3f}% vs {med:.3f}% elsewhere -> stale cache lines")
    sys.exit(1)
print("PASS: no excess repeats at any distance -> no stale cache lines detected")
PY
