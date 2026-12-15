#!/usr/bin/env bash
# Measure the IMX471's lens shading (darker, tinted corners) from a flat field
# and write the soft ISP's LSC table into LIBCAMERA_TUNING_FILE_REL. Only the
# private libcamera build (scripts/libcamera-build.sh) supports LSC.
#
# Usage: scripts/lsc-calibrate.sh           capture a flat field and fit
#        scripts/lsc-calibrate.sh --refit   fit again from the last capture
#                                           (work/lsc-flat.npz), e.g. after
#                                           changing LSC_LUMA_STRENGTH
#
# Before running, make the camera see an even white field: hold 3-4 layers of
# plain white printer paper flat against the lens, and tilt the lid so the
# camera faces an evenly lit ceiling or a bright, overcast window. No shadows
# or edges on the paper; keep still for ~15 s. Close camera apps first (the
# denoise service is fine while idle).
#
# Sets the sensor's exposure/gain while capturing raw frames and restores
# them afterwards. Then rebuild/reinstall: scripts/libcamera-build.sh
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

require_non_root
require_cmd v4l2-ctl v4l-utils
require_cmd python3 python3
python3 -c 'import numpy, yaml' 2>/dev/null || die "python3 numpy/yaml missing (sudo dnf install python3-numpy python3-pyyaml)"
FIT="$PROJECT_ROOT/scripts/lsc_fit.py"
SAVED="$WORK_DIR/lsc-flat.npz"

if [[ ${1:-} == --refit ]]; then
    [[ -f $SAVED ]] || die "no saved flat field ($SAVED); run without --refit first"
    python3 "$FIT" refit "$SAVED" "$LSC_LUMA_STRENGTH" "$LSC_CT" "$LIBCAMERA_TUNING_FILE"
    info "now run scripts/libcamera-build.sh to install it"
    exit 0
fi
[[ $# -eq 0 ]] || die "usage: $0 [--refit]"
libcamera_private_installed || die "the private libcamera build is not installed; run scripts/libcamera-build.sh"
cam() { LD_LIBRARY_PATH="$LIBCAMERA_PREFIX/lib" LIBCAMERA_LOG_LEVELS='*:ERROR' "$LIBCAMERA_PREFIX/bin/cam" "$@"; }

dev=$(find_sensor_subdev) || die "IMX471 sensor subdevice not found"
get() { v4l2-ctl -d "$dev" --get-ctrl "$1" | awk '{print $2}'; }
saved_exposure=$(get exposure)
saved_again=$(get analogue_gain)
restore() {
    v4l2-ctl -d "$dev" --set-ctrl "exposure=$saved_exposure,analogue_gain=$saved_again" || true
    v4l2-ctl -d "$dev" --set-ctrl "vertical_blanking=$SENSOR_VBLANK,digital_gain=$SENSOR_DIGITAL_GAIN" || true
}
TMP=$(mktemp -d)
trap 'restore; rm -rf "$TMP"' EXIT

# Raw stream geometry, e.g. "0: 1928x1088-SRGGB10/RAW"
geom=$(cam -c 1 -s role=raw -I 2>/dev/null | sed -n 's/^0: \([0-9]*\)x\([0-9]*\)-S\([RGB]\{4\}\)10\/RAW$/\1 \2 \3/p')
read -r width height order <<<"$geom"
[[ -n ${order:-} ]] || die "could not read the raw stream format (camera busy? expected 10-bit Bayer)"
black=$(python3 -c '
import sys, yaml
algos = yaml.safe_load(open(sys.argv[1]))["algorithms"]
bl = next((a["BlackLevel"] or {}).get("blackLevel") for a in algos if "BlackLevel" in a)
print(bl / 64)' "$LIBCAMERA_TUNING_FILE")
info "raw ${width}x${height} $order, black level $black (10-bit), sensor $dev"

capture() {
    rm -f "$TMP"/f-*.bin
    cam -c 1 -s role=raw --capture="$1" --file="$TMP/f-#.bin" >"$TMP/cam.log" 2>&1 ||
        { tail -3 "$TMP/cam.log"; die "raw capture failed (camera busy?)"; }
}

# Paper lets little light through: allow long frames (a few fps is fine for
# a still target), then analogue gain. Averaging and the smooth fit absorb
# the extra noise. Sony's gain code: gain = 1024 / (1024 - code).
v4l2-ctl -d "$dev" --set-ctrl "vertical_blanking=$LSC_VBLANK,digital_gain=256,analogue_gain=0"
max_exposure=$(v4l2-ctl -d "$dev" --list-ctrls | sed -n 's/.* exposure .*max=\([0-9]*\).*/\1/p')
max_again=$(v4l2-ctl -d "$dev" --list-ctrls | sed -n 's/.* analogue_gain .*max=\([0-9]*\).*/\1/p')
exposure=$saved_exposure again=0 ok=0
for _ in 1 2 3 4 5 6 7 8; do
    v4l2-ctl -d "$dev" --set-ctrl "exposure=$exposure,analogue_gain=$again"
    capture 6
    lvl=$(python3 "$FIT" level "$TMP" "$width" "$height" "$order" "$black")
    info "exposure $exposure, analogue gain code $again: brightest greens at $(awk -v l="$lvl" 'BEGIN{printf "%.0f", l*100}')% of range"
    if awk -v l="$lvl" 'BEGIN{exit !(l >= 0.55 && l <= 0.85)}'; then
        ok=1
        break
    fi
    # Wanted total change, then exposure first and gain for the rest
    read -r exposure again < <(awk -v e="$exposure" -v c="$again" -v l="$lvl" -v me="$max_exposure" -v mc="$max_again" 'BEGIN{
        f = 0.7 / (l > 0.005 ? l : 0.005); g = 1024 / (1024 - c) * e * f;   # exposure x gain wanted
        ne = (g > me) ? me : int(g); if (ne < 1) ne = 1;
        ng = g / ne; if (ng < 1) ng = 1;
        nc = int(1024 - 1024 / ng + 0.5); if (nc > mc) nc = mc; if (nc < 0) nc = 0;
        print ne, nc }')
done
[[ $ok -eq 1 ]] || die "could not reach a usable level (last: exposure $exposure, gain code $again); change the lighting"

info "capturing the flat field (keep still)"
capture 24
mkdir -p -- "$WORK_DIR"
python3 "$FIT" fit "$TMP" "$width" "$height" "$order" "$black" "$LSC_LUMA_STRENGTH" "$LSC_CT" "$LIBCAMERA_TUNING_FILE" "$SAVED"
info "now run scripts/libcamera-build.sh to install it (then restart the denoise service if it's streaming)"
