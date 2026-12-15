#!/usr/bin/env bash
# Install (or remove) the optional GPU-denoised virtual camera as a systemd
# user service. Run as your normal user; no root needed.
#
# Usage: scripts/denoise-install.sh          install/update and start it
#        scripts/denoise-install.sh --undo   stop it and remove its files
#
# Installs:
#   ~/.local/share/imx471-fix/imx471_denoise.py   (copy of denoise/)
#   ~/.config/imx471-fix/denoise.env              (generated from config.env)
#   ~/.config/systemd/user/$DENOISE_SERVICE       (from denoise/)
# Needs the packages libcamera-gstreamer, pipewire-gstreamer,
# gstreamer1-plugins-bad-free and libva-intel-media-driver. If the private
# libcamera build (scripts/libcamera-build.sh) is installed, the native input
# uses it. Safe to re-run; re-run after changing DENOISE_* in config.env and
# after installing or removing the private libcamera build.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

require_non_root
require_cmd systemctl systemd
require_cmd python3 python3

SHARE="${XDG_DATA_HOME:-$HOME/.local/share}/imx471-fix"
CONF="${XDG_CONFIG_HOME:-$HOME/.config}/imx471-fix"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
SCRIPT_SRC="$PROJECT_ROOT/denoise/imx471_denoise.py"
UNIT_SRC="$PROJECT_ROOT/denoise/$DENOISE_SERVICE"

if [[ ${1:-} == --undo ]]; then
    systemctl --user disable --now "$DENOISE_SERVICE" 2>/dev/null || true
    rm -f "$UNIT_DIR/$DENOISE_SERVICE" "$SHARE/imx471_denoise.py" "$CONF/denoise.env"
    rmdir --ignore-fail-on-non-empty "$SHARE" "$CONF" 2>/dev/null || true
    systemctl --user daemon-reload
    info "removed the denoise service and its files"
    exit 0
fi
[[ $# -eq 0 ]] || die "usage: $0 [--undo]"

require_cmd pw-link pipewire-utils
require_cmd pw-dump pipewire-utils
[[ -f $SCRIPT_SRC && -f $UNIT_SRC ]] || die "missing $SCRIPT_SRC or $UNIT_SRC"

require_cmd v4l2-ctl v4l-utils

gst_env=()
if libcamera_private_installed; then
    info "native input: private libcamera build in $LIBCAMERA_PREFIX"
    mkdir -p -- "$(dirname -- "$LIBCAMERA_GST_REGISTRY")"
    gst_env=(LD_LIBRARY_PATH="$LIBCAMERA_PREFIX/lib" GST_PLUGIN_PATH_1_0="$LIBCAMERA_PREFIX/lib/gstreamer-1.0"
             GST_REGISTRY_1_0="$LIBCAMERA_GST_REGISTRY")
else
    info "native input: Fedora's libcamera (no private build installed)"
fi

info "checking GStreamer elements"
env "${gst_env[@]}" PRIVATE_PREFIX="$LIBCAMERA_PREFIX" python3 - <<'PY' || die "missing GStreamer pieces (see above)"
import sys
import gi
gi.require_version("Gst", "1.0")
from gi.repository import Gst
Gst.init(None)
need = {"libcamerasrc": "libcamera-gstreamer", "pipewiresrc": "pipewire-gstreamer",
        "pipewiresink": "pipewire-gstreamer", "vapostproc": "gstreamer1-plugins-bad-free",
        "appsrc": "gstreamer1-plugins-base", "appsink": "gstreamer1-plugins-base"}
missing = [f"{e} (sudo dnf install {p})" for e, p in need.items() if Gst.ElementFactory.find(e) is None]
for m in missing:
    print("  missing:", m)
if not missing:
    import os
    f = Gst.ElementFactory.find("libcamerasrc").get_plugin().get_filename()
    print("  libcamerasrc:", f)
    if os.environ.get("LD_LIBRARY_PATH") and not f.startswith(os.environ["PRIVATE_PREFIX"] + "/"):
        print("  expected the private build's libcamerasrc")
        sys.exit(1)
sys.exit(1 if missing else 0)
PY
rpm -q libva-intel-media-driver >/dev/null 2>&1 ||
    warn "libva-intel-media-driver not installed; vapostproc needs the Intel VA driver"

install -D -m 0755 "$SCRIPT_SRC" "$SHARE/imx471_denoise.py"
mkdir -p "$CONF"
render_denoise_env >"$CONF/denoise.env.tmp"
chmod 0644 "$CONF/denoise.env.tmp"
mv "$CONF/denoise.env.tmp" "$CONF/denoise.env"
install -D -m 0644 "$UNIT_SRC" "$UNIT_DIR/$DENOISE_SERVICE"
info "installed $SHARE/imx471_denoise.py, $CONF/denoise.env, $UNIT_DIR/$DENOISE_SERVICE"

systemctl --user daemon-reload
systemctl --user enable "$DENOISE_SERVICE"
systemctl --user restart "$DENOISE_SERVICE"

# Wait for the virtual camera node to appear.
for _ in $(seq 1 20); do
    # Not grep -q: it would exit at the first match, pw-dump would get SIGPIPE
    # writing the rest, and pipefail would turn that into a failure.
    if pw-dump 2>/dev/null | grep -F "\"node.name\": \"$DENOISE_NODE_NAME\"" >/dev/null; then
        info "'$DENOISE_NODE_DESCRIPTION' is available; pick it in your app's camera list"
        systemctl --user --no-pager --lines=5 status "$DENOISE_SERVICE" | sed 's/^/        /'
        exit 0
    fi
    sleep 0.5
done
systemctl --user --no-pager --lines=20 status "$DENOISE_SERVICE" || true
die "the virtual camera node did not appear; see: journalctl --user -u $DENOISE_SERVICE"
