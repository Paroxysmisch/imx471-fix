# shellcheck shell=bash disable=SC2034  # variables are used by the scripts that source this
# Shared helpers. Source this file; it is not meant to be executed.
#   . "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"          (from scripts/)
#   . "$(dirname -- "${BASH_SOURCE[0]}")/scripts/lib.sh"  (from the root)

set -euo pipefail

PROJECT_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORK_DIR="$PROJECT_ROOT/work"

# shellcheck source=../config.env
. "$PROJECT_ROOT/config.env"

SRC_DIR="$PROJECT_ROOT/$SRC_DIR_REL"
PATCH_FILE="$PROJECT_ROOT/$PATCH_FILE_REL"
UDEV_RULE="$PROJECT_ROOT/$UDEV_RULE_REL"
TUNING_FILE="$PROJECT_ROOT/$TUNING_FILE_REL"
DKMS_CONF="$PROJECT_ROOT/dkms/dkms.conf"
DEPMOD_CONF_SRC="$PROJECT_ROOT/dkms/depmod.conf"
DRACUT_CONF_SRC="$PROJECT_ROOT/dkms/dracut.conf"
FEDORA_SOURCE_RECORD="$PROJECT_ROOT/src/FEDORA-SOURCE"
LIBCAMERA_PATCH_DIR="$PROJECT_ROOT/$LIBCAMERA_PATCH_DIR_REL"
LIBCAMERA_TUNING_FILE="$PROJECT_ROOT/$LIBCAMERA_TUNING_FILE_REL"
LIBCAMERA_SRC="$PROJECT_ROOT/$LIBCAMERA_SRC_REL"
LIBCAMERA_BUILD="$PROJECT_ROOT/$LIBCAMERA_BUILD_REL"
LIBCAMERA_PREFIX="${XDG_DATA_HOME:-$HOME/.local/share}/$LIBCAMERA_PREFIX_SUBDIR"
# Written into the prefix after a successful install: commit and patch hashes.
LIBCAMERA_STAMP="$LIBCAMERA_PREFIX/IMX471-FIX-BUILD"

# Line separating our provenance note from the verbatim upstream patch.
PATCH_NOTE_END="# ==== END OF NOTE: everything below is the unmodified download ===="

info() { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

require_root() {
    [[ $EUID -eq 0 ]] || die "$(basename -- "$0") needs root. Run: sudo $0"
}

require_non_root() {
    [[ $EUID -ne 0 ]] || die "$(basename -- "$0") must run as your normal user, not root."
}

# require_cmd <command> <package-that-provides-it>
require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "'$1' not found. Install it with: sudo dnf install $2"
}

# Print the upstream part of the stored patch (everything after the note).
patch_body() {
    [[ -f $PATCH_FILE ]] || die "$PATCH_FILE_REL not found; run scripts/fetch-patch.sh"
    grep -qxF "$PATCH_NOTE_END" "$PATCH_FILE" || die "$PATCH_FILE_REL has no provenance note end marker"
    sed "1,/^$(sed 's/[][\.*^$/]/\\&/g' <<<"$PATCH_NOTE_END")\$/d" "$PATCH_FILE"
}

# Check that the stored patch body is byte-identical to the verified download.
verify_patch_file() {
    local actual
    actual=$(patch_body | sha256sum | cut -d' ' -f1)
    [[ $actual == "$PATCH_SHA256" ]] ||
        die "$PATCH_FILE_REL body SHA-256 is $actual, expected $PATCH_SHA256 (config.env)"
}

# Running kernel without the architecture suffix, e.g. 7.3.8-200.fc44
kver_to_vr() {
    local kver=$1
    printf '%s\n' "${kver%.*}"
}

kernel_matches_dkms_regex() {
    [[ $1 =~ $DKMS_KERNEL_REGEX ]]
}

# ---------------------------------------------------------------------------
# Renderers for files generated from config.env (see scripts/render.sh)
# ---------------------------------------------------------------------------
render_dkms_conf() {
    local i
    cat <<EOF
# Generated from config.env by scripts/render.sh. Do not edit by hand.
PACKAGE_NAME="$DKMS_NAME"
PACKAGE_VERSION="$DKMS_VERSION"
# This frozen copy of Fedora's 7.3 driver must not be built for other kernels.
BUILD_EXCLUSIVE_KERNEL="$DKMS_KERNEL_REGEX"
AUTOINSTALL="yes"
MAKE[0]="make -C \${kernel_source_dir} M=\${dkms_tree}/\${PACKAGE_NAME}/\${PACKAGE_VERSION}/build $DKMS_KCONFIG modules"
EOF
    for i in "${!DKMS_MODULES[@]}"; do
        cat <<EOF
BUILT_MODULE_NAME[$i]="${DKMS_MODULES[$i]}"
# Fedora's dkms forces /extra regardless; depmod.conf gives extra/ priority.
DEST_MODULE_LOCATION[$i]="/extra"
EOF
    done
}

render_depmod_conf() {
    local m
    cat <<EOF
# Generated from config.env by scripts/render.sh. Do not edit by hand.
# Installed as $DEPMOD_CONF by $DKMS_NAME (imx471-fix).
# Fedora's dkms installs modules into /lib/modules/<kver>/extra/, which
# without this file has the same depmod priority as Fedora's kernel/ copy.
# Module names must match the file names (hyphens, no extension).
EOF
    for m in "${DKMS_MODULES[@]}"; do
        printf 'override %s * extra\n' "$m"
    done
}

render_dracut_conf() {
    local m names=""
    for m in "${DKMS_MODULES[@]}"; do names+=" ${m//-/_}"; done
    cat <<EOF
# Generated from config.env by scripts/render.sh. Do not edit by hand.
# Installed as $DRACUT_CONF by $DKMS_NAME (imx471-fix).
# dracut's kernel-modules-extra copies modules named in depmod.d "override"
# lines into the initramfs. The IPU7 driver does not declare its firmware, so
# there it probes before the root filesystem (and /lib/firmware) is mounted
# and fails with -ENOENT. Keep it out; it loads from the root fs as before.
omit_drivers+="$names "
EOF
}

# GStreamer registry for processes that use the private libcamera build, so
# that they do not keep rewriting the default one.
LIBCAMERA_GST_REGISTRY="${XDG_CACHE_HOME:-$HOME/.cache}/imx471-fix/gstreamer-registry.bin"

libcamera_private_installed() {
    [[ -f $LIBCAMERA_STAMP ]]
}

# systemd EnvironmentFile for the denoise service. Values are single-quoted
# (no escape processing), which keeps the backslash in DENOISE_LIBCAMERA_ID.
render_denoise_env() {
    local k
    echo "# Generated from config.env by scripts/denoise-install.sh. Do not edit by hand."
    for k in DENOISE_LIBCAMERA_ID DENOISE_NATIVE_SIZE DENOISE_SOURCE_NODE DENOISE_SHARED_SIZE \
             DENOISE_NODE_NAME DENOISE_NODE_DESCRIPTION DENOISE_PRIORITY DENOISE_WIDTH DENOISE_HEIGHT DENOISE_FPS \
             DENOISE_FORMAT DENOISE_STRENGTH DENOISE_STOP_DELAY; do
        env_line "$k" "${!k}"
    done
    # libcamera logs a lot at INFO; keep the journal readable.
    env_line LIBCAMERA_LOG_LEVELS '*:ERROR'
    if libcamera_private_installed; then
        echo "# Native input: private libcamera build (scripts/libcamera-build.sh),"
        echo "# which denoises and scales on the GPU itself (libcamera/patches/)."
        env_line DENOISE_NATIVE_DENOISER libcamera
        env_line LD_LIBRARY_PATH "$LIBCAMERA_PREFIX/lib"
        env_line GST_PLUGIN_PATH_1_0 "$LIBCAMERA_PREFIX/lib/gstreamer-1.0"
        env_line GST_REGISTRY_1_0 "$LIBCAMERA_GST_REGISTRY"
        env_line DENOISE_SENSOR_NAME_GLOB "$SENSOR_NAME_GLOB"
        env_line DENOISE_SENSOR_NATIVE_CTRLS "digital_gain=$DENOISE_NATIVE_DIGITAL_GAIN"
        env_line DENOISE_SENSOR_RESTORE_CTRLS "vertical_blanking=$SENSOR_VBLANK,digital_gain=$SENSOR_DIGITAL_GAIN"
    else
        env_line DENOISE_NATIVE_DENOISER vaapi
    fi
}

env_line() {
    [[ $2 != *\'* ]] || die "$1 must not contain a single quote"
    printf "%s='%s'\n" "$1" "$2"
}

render_udev_rule() {
    cat <<EOF
# Generated from config.env by scripts/render.sh. Do not edit by hand.
# IMX471 sensor: double the frame length (more exposure headroom) and 2x digital gain.
ACTION=="add", SUBSYSTEM=="video4linux", KERNEL=="v4l-subdev*", ATTR{name}=="$SENSOR_NAME_GLOB", RUN+="/usr/bin/v4l2-ctl -d \$devnode --set-ctrl vertical_blanking=$SENSOR_VBLANK,digital_gain=$SENSOR_DIGITAL_GAIN"
EOF
}

# Fail if a committed generated file differs from what config.env produces.
check_rendered() {
    local ok=1
    diff -u "$DKMS_CONF" <(render_dkms_conf) >&2 || ok=0
    diff -u "$DEPMOD_CONF_SRC" <(render_depmod_conf) >&2 || ok=0
    diff -u "$DRACUT_CONF_SRC" <(render_dracut_conf) >&2 || ok=0
    diff -u "$UDEV_RULE" <(render_udev_rule) >&2 || ok=0
    [[ $ok -eq 1 ]] || die "generated files are out of date with config.env; run scripts/render.sh"
}

# Find the V4L2 subdevice node for the sensor (number is not stable).
find_sensor_subdev() {
    local d name
    for d in /sys/class/video4linux/v4l-subdev*; do
        [[ -r $d/name ]] || continue
        name=$(<"$d/name")
        # shellcheck disable=SC2053  # glob match against SENSOR_NAME_GLOB is intended
        if [[ $name == $SENSOR_NAME_GLOB ]]; then
            printf '/dev/%s\n' "$(basename -- "$d")"
            return 0
        fi
    done
    return 1
}
