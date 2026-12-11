#!/usr/bin/env bash
# Install the IMX471 / IPU7 webcam fixes. Run as root:  sudo ./install.sh
#
#   1. Patched IPU7 driver as a DKMS package (config.env: DKMS_NAME/VERSION),
#      with a depmod override so it takes priority over Fedora's copy.
#   2. udev rule that sets the sensor's vertical_blanking and digital_gain.
#   3. libcamera tuning file for the IMX471.
#
# Safe to run more than once: each run replaces what the previous run
# installed. Prints the remaining manual steps at the end.
set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/scripts/lib.sh"

require_root
[[ -r /etc/fedora-release ]] || die "this installer is written for Fedora"
for c in dnf:dnf rpm:rpm install:coreutils cmp:diffutils udevadm:systemd-udev modinfo:kmod depmod:kmod; do
    require_cmd "${c%%:*}" "${c#*:}"
done

relabel() { command -v restorecon >/dev/null || return 0; restorecon -R "$@"; }

KREL=$(uname -r)
VR=$(kver_to_vr "$KREL")
DKMS_SRC="/usr/src/$DKMS_NAME-$DKMS_VERSION"
STEPS=()

# --- sanity checks on the repository ---------------------------------------
[[ -f $SRC_DIR/Makefile ]] || die "$SRC_DIR_REL is missing; run scripts/fetch-source.sh and scripts/apply-patch.sh"
for f in "$DKMS_CONF" "$DEPMOD_CONF_SRC" "$DRACUT_CONF_SRC" "$UDEV_RULE" "$TUNING_FILE"; do
    [[ -f $f ]] || die "missing $f"
done
check_rendered
verify_patch_file

DO_DKMS=1
if ! kernel_matches_dkms_regex "$KREL"; then
    DO_DKMS=0
    warn "running kernel $KREL does not match $DKMS_KERNEL_REGEX: skipping the DKMS driver."
    warn "If this kernel already contains the IPU7 snoop fix, you do not need it; see README.md."
fi

# --- packages -----------------------------------------------------------------
PKGS=("${REQUIRED_PACKAGES[@]}")
if [[ $DO_DKMS -eq 1 ]]; then
    PKGS+=("kernel-devel-$VR" "kernel-devel-matched-$VR")
fi
info "installing packages: ${PKGS[*]}"
dnf install -y "${PKGS[@]}"
require_cmd v4l2-ctl v4l-utils

# --- Fix 1: DKMS driver -----------------------------------------------------------
if [[ $DO_DKMS -eq 1 ]]; then
    require_cmd dkms dkms
    [[ -f /lib/modules/$KREL/build/Makefile ]] || die "kernel headers for $KREL still missing after dnf install"

    if [[ -x /usr/lib/kernel/install.d/40-dkms.install ]]; then
        info "kernel-install hook present: /usr/lib/kernel/install.d/40-dkms.install (new kernels trigger dkms autoinstall)"
    else
        die "/usr/lib/kernel/install.d/40-dkms.install missing; new kernels would not rebuild $DKMS_NAME"
    fi
    # dkms.service (autoinstall at boot) is a fallback; report, don't change.
    info "dkms.service (boot-time autoinstall fallback): $(systemctl is-enabled dkms.service 2>/dev/null || true)"

    # The dracut snippet must be in place before dkms install, whose
    # post_transaction regenerates every initramfs.
    info "installing dracut snippet $DRACUT_CONF (keeps the IPU7 modules out of the initramfs)"
    install -D -m 0644 "$DRACUT_CONF_SRC" "$DRACUT_CONF"
    relabel "$DRACUT_CONF"
    info "installing depmod override $DEPMOD_CONF"
    install -D -m 0644 "$DEPMOD_CONF_SRC" "$DEPMOD_CONF"
    relabel "$DEPMOD_CONF"

    # Start from a clean slate so a re-run picks up source changes, and so an
    # older version (from before a DKMS_VERSION bump) does not linger.
    for vdir in /var/lib/dkms/"$DKMS_NAME"/*/; do
        [[ -d $vdir ]] || continue
        v=$(basename -- "$vdir")
        [[ $v == kernel-* || $v == source ]] && continue
        info "removing previously installed $DKMS_NAME/$v from all kernels"
        dkms remove "$DKMS_NAME/$v" --all
    done
    for d in /usr/src/"$DKMS_NAME"-*; do
        if [[ -e $d ]]; then rm -rf "$d"; fi
    done
    info "copying driver source to $DKMS_SRC"
    mkdir -p "$DKMS_SRC"
    cp -R "$SRC_DIR/." "$DKMS_SRC/"
    install -m 0644 "$DKMS_CONF" "$DKMS_SRC/dkms.conf"
    chown -R root:root "$DKMS_SRC"
    relabel "$DKMS_SRC"

    dkms add "$DKMS_NAME/$DKMS_VERSION"
    dkms build "$DKMS_NAME/$DKMS_VERSION" -k "$KREL" ||
        die "dkms build failed; see /var/lib/dkms/$DKMS_NAME/$DKMS_VERSION/build/make.log"
    dkms install "$DKMS_NAME/$DKMS_VERSION" -k "$KREL"

    # Also cover other installed 7.3 kernels that have headers.
    for d in /lib/modules/*/; do
        k=$(basename -- "$d")
        if [[ $k == "$KREL" ]] || ! kernel_matches_dkms_regex "$k" || [[ ! -f $d/build/Makefile ]]; then
            continue
        fi
        info "also installing for $k"
        dkms install "$DKMS_NAME/$DKMS_VERSION" -k "$k"
    done

    info "verifying module resolution for $KREL"
    for m in "${DKMS_MODULES[@]}"; do
        path=$(modinfo -k "$KREL" -n "${m//-/_}")
        [[ $path == /lib/modules/$KREL/extra/* ]] ||
            die "modinfo -n ${m//-/_} resolves to $path, not the DKMS copy in extra/"
        printf '  %-18s -> %s\n' "${m//-/_}" "$path"
    done
    dkms status "$DKMS_NAME"

    # The modules must not be in the initramfs: there the firmware is missing
    # and the probe fails for good. Check every initramfs dkms may have built.
    require_cmd lsinitrd dracut
    for img in /boot/initramfs-*.img; do
        k=${img#/boot/initramfs-}
        k=${k%.img}
        if [[ ! -d /lib/modules/$k ]] || ! kernel_matches_dkms_regex "$k"; then
            continue
        fi
        # Capture first: with pipefail, `lsinitrd | grep -q` can fail on SIGPIPE.
        if grep -qE '/intel-ipu7(-isys)?\.ko' <<<"$(lsinitrd "$img")"; then
            info "regenerating $img (it still contains the IPU7 modules)"
            dracut --force --kver "$k"
            if grep -qE '/intel-ipu7(-isys)?\.ko' <<<"$(lsinitrd "$img")"; then
                die "$img still contains intel-ipu7 after regeneration; check $DRACUT_CONF"
            fi
        fi
        info "$img: IPU7 modules not included (OK)"
    done

    # Secure Boot
    if command -v mokutil >/dev/null && mokutil --sb-state 2>/dev/null | grep -q 'SecureBoot enabled'; then
        for m in "${DKMS_MODULES[@]}"; do
            signer=$(modinfo -k "$KREL" -F signer "${m//-/_}" || true)
            [[ -n $signer ]] || die "Secure Boot is enabled but $m is not signed"
            info "$m signed by: $signer"
        done
        if mokutil --test-key /var/lib/dkms/mok.pub 2>&1 | grep -q 'already enrolled'; then
            info "DKMS signing key is already enrolled in MOK"
        else
            STEPS+=("Enrol the DKMS signing key (Secure Boot is on). Run:
       sudo mokutil --import /var/lib/dkms/mok.pub
     Choose a one-time password. At the next reboot a blue 'Perform MOK management'
     screen (MokManager) appears: press a key within 10 s, choose 'Enroll MOK',
     'Continue', 'Yes', type that password, then 'Reboot'. If you miss it, run the
     import again. Until the key is enrolled the patched modules will not load.")
        fi
    else
        info "Secure Boot is disabled: no key enrolment needed (DKMS signs the modules anyway)"
    fi
    STEPS+=("Reboot to load the patched driver:  systemctl reboot
     (the running kernel still has Fedora's intel_ipu7 modules loaded)")
fi

# --- Fix 2: udev rule for the sensor controls ---------------------------------------
info "installing $UDEV_RULE_DEST"
install -D -m 0644 "$UDEV_RULE" "$UDEV_RULE_DEST"
relabel "$UDEV_RULE_DEST"
udevadm control --reload-rules

if dev=$(find_sensor_subdev); then
    info "sensor subdevice: $dev"
    # Reset the two controls to their driver defaults first, so the check below
    # proves the rule set them rather than seeing values left from earlier.
    defaults=$(v4l2-ctl -d "$dev" -l | awk '
        $1 == "vertical_blanking" || $1 == "digital_gain" {
            for (i = 1; i <= NF; i++) if ($i ~ /^default=/) { sub("default=", "", $i); printf "%s%s=%s", sep, $1, $i; sep="," } }')
    if [[ -z $defaults ]] || ! v4l2-ctl -d "$dev" --set-ctrl "$defaults"; then
        warn "could not reset controls to their defaults ('$defaults'); the check below is weaker"
    fi
    udevadm trigger --action=add --subsystem-match=video4linux --attr-match=name="$SENSOR_NAME_GLOB"
    udevadm settle
    got=$(v4l2-ctl -d "$dev" --get-ctrl vertical_blanking,digital_gain | tr -d ' ' | paste -sd,)
    want="vertical_blanking:$SENSOR_VBLANK,digital_gain:$SENSOR_DIGITAL_GAIN"
    if [[ $got == "$want" ]]; then
        info "udev rule applied: $got"
    else
        warn "after triggering the rule the sensor reports '$got' (expected '$want')."
        warn "Is the camera streaming? Close camera apps and run: sudo udevadm trigger --action=add --subsystem-match=video4linux"
    fi
else
    warn "no V4L2 subdevice named '$SENSOR_NAME_GLOB' found right now; the rule will apply at next boot"
fi

# --- Fix 3: libcamera tuning file -------------------------------------------------------
info "installing $TUNING_FILE_DEST"
install -D -m 0644 "$TUNING_FILE" "$TUNING_FILE_DEST"
relabel "$(dirname -- "$TUNING_FILE_DEST")"
cmp -s "$TUNING_FILE" "$TUNING_FILE_DEST" || die "$TUNING_FILE_DEST differs from $TUNING_FILE after copying"
STEPS+=("As your normal user (not sudo), restart PipeWire so it picks up the tuning file:
       systemctl --user restart pipewire wireplumber
     (A reboot also does this.)")

# --- Summary --------------------------------------------------------------------------------
echo
info "install finished. Remaining manual steps:"
n=1
for s in "${STEPS[@]}"; do
    printf '  %d. %s\n' "$n" "$s"
    n=$((n + 1))
done
echo "  After rebooting, work through the checklist in README.md ('Checking it works')."
