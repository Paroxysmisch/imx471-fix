#!/usr/bin/env bash
# Pre-install checks that run as a normal user (no root, no system changes).
#
# Usage: scripts/selftest.sh [--camera] [--initramfs] [KERNEL_RELEASE]
#   --camera     also open the camera with `cam` to check the tuning file loads
#                (briefly turns the camera on; close camera apps first)
#   --initramfs  also build a scratch initramfs as your user (about a minute)
#                and check the IPU7 modules are not in it
#
# Checks:
#   1. stored patch body matches its SHA-256; src/ipu7 has it applied
#   2. generated files match config.env
#   3. udev rule matches the sensor and expands to the right v4l2-ctl command
#   4. depmod override makes extra/ win over kernel/ in a scratch module tree
#   5. (--camera) libcamera picks up libcamera/imx471.yaml and parses it
#   6. both modules build against the kernel headers (scripts/build.sh)
#   7. dkms.conf: kernel regex accepts/rejects the right versions, and its
#      MAKE[0] line builds both modules in a DKMS-like directory layout
#   8. if dkms is installed: real `dkms add`/`dkms build` in scratch trees
#      (no root needed), and BUILD_EXCLUSIVE refuses a 7.4 kernel
#   9. (--initramfs) with the system's dracut/depmod config plus
#      dkms/dracut.conf, dracut leaves intel-ipu7(-isys) out of the initramfs
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

require_non_root
require_cmd git git
require_cmd depmod kmod
require_cmd modinfo kmod
require_cmd udevadm systemd-udev

CAMERA=0
INITRAMFS=0
KREL=""
for a in "$@"; do
    case $a in
        --camera) CAMERA=1 ;;
        --initramfs) INITRAMFS=1 ;;
        -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
        -*) die "unknown option $a" ;;
        *) KREL=$a ;;
    esac
done
KREL=${KREL:-$(uname -r)}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass() { printf '  PASS  %s\n' "$*"; }
skip() { printf '  SKIP  %s\n' "$*"; }

info "1. patch"
verify_patch_file
pass "patch body SHA-256 = $PATCH_SHA256"
slashes=${KERNEL_SUBDIR//[^\/]/}
patch_body | git -C "$PROJECT_ROOT" apply -p$(( ${#slashes} + 2 )) --directory="$SRC_DIR_REL" --reverse --check ||
    die "patch is not applied to $SRC_DIR_REL"
pass "patch is applied to $SRC_DIR_REL"

info "2. generated files"
check_rendered
pass "dkms.conf, depmod.conf and udev rule match config.env"

info "3. udev rule"
if dev=$(find_sensor_subdev); then
    want="/usr/bin/v4l2-ctl -d $dev --set-ctrl vertical_blanking=$SENSOR_VBLANK,digital_gain=$SENSOR_DIGITAL_GAIN"
    out=$(udevadm test --action=add --extra-rules-dir="$(dirname -- "$UDEV_RULE")" "/sys/class/video4linux/$(basename -- "$dev")" 2>&1)
    grep -qF "RUN{program} : $want" <<<"$out" || die "udev test did not produce: $want"
    pass "rule matches $dev and runs: $want"
else
    skip "no '$SENSOR_NAME_GLOB' V4L2 subdevice present"
fi

info "4. depmod priority (scratch tree)"
stock_dir="/lib/modules/$KREL/kernel/$KERNEL_SUBDIR"
if compgen -G "$stock_dir/*.ko*" >/dev/null; then
    for order in "kernel extra" "extra kernel"; do
        base="$TMP/depmod-${order// /-}"
        mod="$base/lib/modules/$KREL"
        mkdir -p "$base/conf" "$mod"
        for d in $order; do
            if [[ $d == kernel ]]; then mkdir -p "$mod/kernel/$KERNEL_SUBDIR" && cp "$stock_dir"/*.ko* "$mod/kernel/$KERNEL_SUBDIR/"
            else mkdir -p "$mod/extra" && cp "$stock_dir"/*.ko* "$mod/extra/"; fi
        done
        cp "$DEPMOD_CONF_SRC" "$base/conf/"
        depmod -b "$base" -C "$base/conf" "$KREL" 2>/dev/null
        for m in "${DKMS_MODULES[@]}"; do
            got=$(modinfo -b "$base" -k "$KREL" -n "${m//-/_}")
            [[ $got == "$mod/extra/"* ]] || die "with dirs created '$order', ${m//-/_} resolved to ${got#"$mod"/}"
        done
    done
    pass "extra/ copies win over kernel/ regardless of directory order"
else
    skip "no stock modules under $stock_dir"
fi

info "5. libcamera tuning file"
if [[ $CAMERA -eq 1 ]]; then
    require_cmd cam libcamera-tools
    mkdir -p "$TMP/ipa/simple"
    cp "$TUNING_FILE" "$TMP/ipa/simple/"
    log=$(LIBCAMERA_IPA_CONFIG_PATH="$TMP/ipa" LIBCAMERA_LOG_LEVELS='*:ERROR,IPAProxy:INFO,IPAModuleAlgo:DEBUG' \
        timeout 60 cam -c 1 --capture=5 2>&1 || true)
    grep -q "Using tuning file $TMP/ipa/simple/$(basename -- "$TUNING_FILE")" <<<"$log" ||
        die "libcamera did not use the tuning file:
$log"
    n=$(grep -c "Instantiated algorithm" <<<"$log" || true)
    pass "libcamera used the tuning file and instantiated $n algorithms"
else
    skip "pass --camera to test with the real camera"
fi

info "6. build"
if [[ -f /lib/modules/$KREL/build/Makefile ]]; then
    "$PROJECT_ROOT/scripts/build.sh" "$KREL" >"$TMP/build.log" 2>&1 || { cat "$TMP/build.log"; die "build failed"; }
    grep -E '^\s+intel-ipu7' "$TMP/build.log" || true
    pass "both modules build for $KREL"
else
    skip "no kernel headers for $KREL (sudo dnf install kernel-devel-$(kver_to_vr "$KREL"))"
fi

info "7. dkms.conf"
(
    kernel_source_dir=/nonexistent dkms_tree=/nonexistent  # referenced by MAKE[0]
    # shellcheck source=../dkms/dkms.conf
    . "$DKMS_CONF"
    for k in 7.3.0-100.fc44.x86_64 7.3.8-200.fc44.x86_64 7.3.12-200.fc45.x86_64; do
        [[ $k =~ $BUILD_EXCLUSIVE_KERNEL ]] || die "BUILD_EXCLUSIVE_KERNEL rejects $k"
    done
    for k in 7.4.0-200.fc44.x86_64 7.2.4-200.fc44.x86_64 7.30.1-100.fc50.x86_64 17.3.1-1.fc60.x86_64; do
        [[ ! $k =~ $BUILD_EXCLUSIVE_KERNEL ]] || die "BUILD_EXCLUSIVE_KERNEL accepts $k"
    done
)
pass "BUILD_EXCLUSIVE_KERNEL='$DKMS_KERNEL_REGEX' accepts 7.3.x only"
if [[ -f /lib/modules/$KREL/build/Makefile ]]; then
    (
        kernel_source_dir="/lib/modules/$KREL/build"
        dkms_tree="$TMP/dkms"
        # shellcheck source=../dkms/dkms.conf
        . "$DKMS_CONF"
        build="$dkms_tree/$PACKAGE_NAME/$PACKAGE_VERSION/build"
        mkdir -p "$build"
        cp -R "$SRC_DIR/." "$build/"
        # MAKE[0] is a command line written for dkms to word-split
        # shellcheck disable=SC2086
        ${MAKE[0]} -j"$(nproc)" >"$TMP/dkms-make.log" 2>&1 || { cat "$TMP/dkms-make.log"; die "dkms MAKE[0] failed"; }
        for i in "${!BUILT_MODULE_NAME[@]}"; do
            [[ -f $build/${BUILT_MODULE_NAME[$i]}.ko ]] || die "MAKE[0] did not produce ${BUILT_MODULE_NAME[$i]}.ko"
        done
    )
    pass "dkms.conf MAKE[0] builds ${DKMS_MODULES[*]}"
else
    skip "no kernel headers for $KREL"
fi

info "8. real dkms add/build (scratch trees)"
if command -v dkms >/dev/null && [[ -f /lib/modules/$KREL/build/Makefile ]]; then
    st="$TMP/dkms-src" dt="$TMP/dkms-tree"
    mkdir -p "$st/$DKMS_NAME-$DKMS_VERSION" "$dt" "$TMP/dkms-tmp"
    cp -R "$SRC_DIR/." "$st/$DKMS_NAME-$DKMS_VERSION/"
    cp "$DKMS_CONF" "$st/$DKMS_NAME-$DKMS_VERSION/dkms.conf"
    dk() { TMPDIR="$TMP/dkms-tmp" dkms "$@" --dkmstree "$dt" --sourcetree "$st"; }
    dk add "$DKMS_NAME/$DKMS_VERSION" >"$TMP/dkms.log" 2>&1 || { cat "$TMP/dkms.log"; die "dkms add failed"; }
    dk build "$DKMS_NAME/$DKMS_VERSION" -k "$KREL" >>"$TMP/dkms.log" 2>&1 || { cat "$TMP/dkms.log"; die "dkms build failed"; }
    for m in "${DKMS_MODULES[@]}"; do
        compgen -G "$dt/$DKMS_NAME/$DKMS_VERSION/$KREL/*/module/$m.ko*" >/dev/null || die "dkms did not produce $m"
    done
    pass "dkms add/build succeeded for $KREL"
    out=$(dk build "$DKMS_NAME/$DKMS_VERSION" -k 7.4.0-200.fc44.x86_64 2>&1 || true)
    if grep -q 'BUILD_EXCLUSIVE' <<<"$out"; then
        pass "dkms refuses to build for 7.4.0-200.fc44.x86_64 (BUILD_EXCLUSIVE)"
    else
        die "dkms did not refuse a 7.4 kernel"
    fi
else
    skip "dkms not installed (install.sh installs it)"
fi

info "9. initramfs contents"
if [[ $INITRAMFS -eq 1 ]]; then
    require_cmd dracut dracut
    require_cmd lsinitrd dracut
    # System config (/etc/dracut.conf.d) plus our snippet, as after install.sh.
    confdir="$TMP/dracut.conf.d"
    mkdir -p "$confdir"
    if compgen -G '/etc/dracut.conf.d/*.conf' >/dev/null; then
        cp /etc/dracut.conf.d/*.conf "$confdir/"
    fi
    cp "$DRACUT_CONF_SRC" "$confdir/$(basename -- "$DRACUT_CONF")"
    if ! dracut --confdir "$confdir" --kver "$KREL" --tmpdir "$TMP" --force "$TMP/initramfs.img" >"$TMP/dracut.log" 2>&1; then
        tail -20 "$TMP/dracut.log"
        die "dracut failed"
    fi
    listing=$(lsinitrd "$TMP/initramfs.img")
    if grep -E '/intel-ipu7(-isys)?\.ko' <<<"$listing"; then
        die "the IPU7 modules are in the initramfs despite $DRACUT_CONF_SRC"
    fi
    if compgen -G "/lib/modules/$KREL/extra/intel-ipu7*.ko*" >/dev/null && [[ -f $DEPMOD_CONF ]]; then
        pass "IPU7 modules left out of the initramfs (DKMS copies and depmod override are installed, so this is a real test)"
    else
        pass "IPU7 modules left out of the initramfs (DKMS not installed yet, so this is only a weak test)"
    fi
else
    skip "pass --initramfs to build a scratch initramfs (about a minute)"
fi
info "selftest finished"
