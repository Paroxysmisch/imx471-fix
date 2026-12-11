#!/usr/bin/env bash
# Test for libcamera's GPU-debayer horizontal line artefacts (not a driver
# problem). Run as your normal user; close camera apps (and quit Snapshot,
# which keeps running in the background) first.
#
# Usage: scripts/gpu-lines-test.sh [WIDTHxHEIGHT]...   (default 1920x1080)
#
# Captures processed frames with `cam` at the given output sizes and reports
# rows that differ in colour from their same-parity neighbours across most of
# the width. When the debayer scales 1928x1088 to another size, the GPU shader
# can sample the wrong Bayer row and leave thin bluish/purple lines (at
# 1920x1080: rows ~240 and ~720). Set LIBCAMERA_SOFTISP_MODE=cpu in the
# environment to test the CPU debayer instead.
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
hits = []
for y in range(3, H - 3):
    dev = bg[y] - (bg[y - 2] + bg[y + 2]) / 2
    agree = max(np.mean(dev > 0), np.mean(dev < 0))
    if agree > 0.75 and abs(dev.mean()) > 1.0:
        hits.append(f"{y} ({y / H * 100:.1f}%, {dev.mean():+.0f})")
if hits:
    print(f"  {W}x{H}: FAIL, {len(hits)} line rows: " + ", ".join(hits[:9]) + (" ..." if len(hits) > 9 else ""))
    sys.exit(1)
print(f"  {W}x{H}: PASS, no line rows")
PY
    then
        found=1
    fi
done
[[ $found -eq 0 ]] || die "horizontal line artefacts present (libcamera GPU debayer bug; see README 'Known issue')"
info "no line artefacts"
