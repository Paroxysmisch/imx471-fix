#!/usr/bin/env bash
# Test for libcamera's GPU-debayer horizontal line artefacts (not a driver
# problem). Run as your normal user; close camera apps (and quit Snapshot,
# which keeps running in the background) first.
#
# Usage: scripts/gpu-lines-test.sh [WIDTHxHEIGHT]...   (default 1920x1080)
#
# Captures processed frames with `cam` at the given output sizes and reports
# rows and columns that differ in colour from their same-parity neighbours
# along most of their length. When the debayer scales 1928x1088 to another
# size, the GPU shader can sample the wrong Bayer row or column and leave thin
# bluish/purple lines (1920x1080: rows ~240 and ~720; 1600x900: column 960).
# Set LIBCAMERA_SOFTISP_MODE=cpu in the environment to test the CPU debayer.
#
# Exits non-zero if lines are found at any size.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

require_non_root
require_cmd cam libcamera-tools
require_cmd python3 python3
python3 -c 'import numpy' 2>/dev/null || die "python3 numpy missing (sudo dnf install python3-numpy)"

SIZES=("$@")
[[ ${#SIZES[@]} -gt 0 ]] || SIZES=(1920x1080)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

info "libcamera $(rpm -q libcamera 2>/dev/null || echo '?'), debayer: ${LIBCAMERA_SOFTISP_MODE:-default (gpu)}"
found=0
for s in "${SIZES[@]}"; do
    [[ $s =~ ^([0-9]+)x([0-9]+)$ ]] || die "bad size '$s' (expected WIDTHxHEIGHT)"
    w=${BASH_REMATCH[1]} h=${BASH_REMATCH[2]}
    d="$TMP/$s"
    mkdir -p "$d"
    if ! LIBCAMERA_LOG_LEVELS='*:ERROR' timeout 90 cam -c 1 \
        -s "role=viewfinder,width=$w,height=$h,pixelformat=ABGR8888" \
        --capture=8 --file="$d/p-#.bin" >"$d/cam.log" 2>&1; then
        tail -3 "$d/cam.log"
        die "capture at $s failed (camera busy? quit Snapshot completely)"
    fi
    if ! python3 - "$d" "$w" "$h" <<'PY'
import glob, sys
import numpy as np

d, W, H = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
files = sorted(glob.glob(d + "/p-*.bin"))[3:]  # skip start-up frames
frames = []
for f in files:
    a = np.fromfile(f, dtype=np.uint8)
    stride = a.size // H
    # ABGR8888 is stored as bytes R, G, B, A
    frames.append(a.reshape(H, stride)[:, :W * 4].reshape(H, W, 4)[:, :, :3].astype(float))
m = np.mean(frames, axis=0)
bg = m[:, :, 2] - m[:, :, 1]  # blue minus green per pixel


def lines(a, n):
    """Indices along axis 0 of a whose colour departs from both same-parity
    neighbours consistently along the line. The outermost 4 are skipped:
    the debayer's border pixels are always slightly off."""
    out = []
    for i in range(4, n - 4):
        dev = a[i] - (a[i - 2] + a[i + 2]) / 2
        agree = max(np.mean(dev > 0), np.mean(dev < 0))
        if agree > 0.75 and abs(dev.mean()) > 1.0:
            out.append(f"{i} ({i / n * 100:.1f}%, {dev.mean():+.0f})")
    return out


rows, cols = lines(bg, H), lines(bg.T, W)
if rows or cols:
    msg = []
    if rows:
        msg.append(f"{len(rows)} line rows: " + ", ".join(rows[:6]) + (" ..." if len(rows) > 6 else ""))
    if cols:
        msg.append(f"{len(cols)} line columns: " + ", ".join(cols[:6]) + (" ..." if len(cols) > 6 else ""))
    print(f"  {W}x{H}: FAIL, " + "; ".join(msg))
    sys.exit(1)
print(f"  {W}x{H}: PASS, no line rows or columns")
PY
    then
        found=1
    fi
done
[[ $found -eq 0 ]] || die "horizontal line artefacts present (libcamera GPU debayer bug; see README 'Known issue')"
info "no line artefacts"
