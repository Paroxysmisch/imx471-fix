#!/usr/bin/env bash
# Post-install / post-reboot checklist. Run as your normal user.
#
# Usage: scripts/check-installed.sh [--camera]
#   --camera   also capture 60 frames with `cam` to check the frame rate
#              (~30 fps expected) and that the tuning file in /etc is used.
#              Close camera apps first.
#
# Exits non-zero if any check fails. The last check (no coloured lines on
# fast movement in the Camera app) has to be done by eye.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

require_non_root
require_cmd modinfo kmod
require_cmd v4l2-ctl v4l-utils

CAMERA=0
case ${1:-} in
    --camera) CAMERA=1 ;;
    "") ;;
    *) die "usage: $0 [--camera]" ;;
esac

KREL=$(uname -r)
fails=0
pass() { printf '  PASS  %s\n' "$*"; }
fail() { printf '  FAIL  %s\n' "$*"; fails=$((fails + 1)); }
note() { printf '  INFO  %s\n' "$*"; }

info "kernel $KREL"
if ! kernel_matches_dkms_regex "$KREL"; then
    note "kernel does not match $DKMS_KERNEL_REGEX: the DKMS driver is not meant to be active (Fedora's stock driver is used)"
fi

info "1. dkms status"
if command -v dkms >/dev/null; then
    st=$(dkms status "$DKMS_NAME" 2>&1 || true)
    printf '        %s\n' "$st"
    if grep -q "$DKMS_NAME/$DKMS_VERSION, $KREL, .*: installed" <<<"$st"; then
        pass "$DKMS_NAME/$DKMS_VERSION installed for $KREL"
    elif kernel_matches_dkms_regex "$KREL"; then
        fail "$DKMS_NAME/$DKMS_VERSION is not installed for $KREL"
    fi
else
    fail "dkms is not installed"
fi

info "2. module resolution (modinfo -n)"
for m in "${DKMS_MODULES[@]}"; do
    mod=${m//-/_}
    path=$(modinfo -n "$mod" 2>/dev/null || true)
    printf '        %s -> %s\n' "$mod" "${path:-not found}"
    if [[ $path == /lib/modules/$KREL/extra/* ]]; then
        pass "$mod resolves to the DKMS copy"
    elif kernel_matches_dkms_regex "$KREL"; then
        fail "$mod does not resolve to the DKMS copy in extra/"
    fi
done

info "3. loaded modules"
for m in "${DKMS_MODULES[@]}"; do
    mod=${m//-/_}
    if [[ ! -d /sys/module/$mod ]]; then
        fail "$mod is not loaded"
        continue
    fi
    taint=$(</sys/module/"$mod"/taint)
    # Out-of-tree (DKMS) modules carry taint flag O; Fedora's own do not.
    # (E as well means the signature could not be checked against an
    # enrolled key: expected with Secure Boot off and the DKMS key unenrolled.)
    if [[ $taint == *O* ]]; then
        pass "$mod is loaded and is the out-of-tree (DKMS) build (taint '$taint')"
    elif kernel_matches_dkms_regex "$KREL"; then
        fail "$mod is loaded but is Fedora's in-tree build. Did you reboot after installing?"
    fi
done

info "3b. IPU7 device probe"
bound=$(compgen -G '/sys/bus/pci/drivers/intel-ipu7/0000:*' || true)
if [[ -n $bound ]]; then
    pass "IPU7 PCI device bound to intel-ipu7 ($(basename -- "$bound"))"
else
    fail "no PCI device is bound to intel-ipu7 (probe failed or driver not loaded)"
fi
probe_log=$(journalctl -k -b --no-pager 2>/dev/null | grep -E 'intel-ipu7 .*(failed|error)' || true)
if [[ -n $probe_log && -n $bound ]]; then
    note "intel-ipu7 reported errors earlier this boot, but the device is bound now (a later probe succeeded):"
    while IFS= read -r line; do printf '        %s\n' "$line"; done <<<"$probe_log"
elif [[ -n $probe_log ]]; then
    fail "intel-ipu7 reported errors this boot:"
    while IFS= read -r line; do printf '        %s\n' "$line"; done <<<"$probe_log"
    if grep -q 'firmware' <<<"$probe_log"; then
        note "Firmware failure: the module was probably loaded from the initramfs, which has no IPU7 firmware."
        note "Re-run 'sudo ./install.sh' (it installs $DRACUT_CONF and rebuilds the initramfs), then reboot."
    fi
fi

info "4. Secure Boot"
if command -v mokutil >/dev/null && mokutil --sb-state 2>/dev/null | grep -q 'SecureBoot enabled'; then
    if mokutil --test-key /var/lib/dkms/mok.pub 2>&1 | grep -q 'already enrolled'; then
        pass "Secure Boot on, DKMS key enrolled"
    else
        fail "Secure Boot on but /var/lib/dkms/mok.pub is not enrolled: sudo mokutil --import /var/lib/dkms/mok.pub, then reboot"
    fi
else
    note "Secure Boot disabled; no key enrolment needed"
fi

info "5. sensor controls (udev rule)"
if [[ -f $UDEV_RULE_DEST ]] && cmp -s "$UDEV_RULE" "$UDEV_RULE_DEST"; then
    pass "$UDEV_RULE_DEST matches the repository"
else
    fail "$UDEV_RULE_DEST missing or different from $UDEV_RULE_REL"
fi
if dev=$(find_sensor_subdev); then
    got=$(v4l2-ctl -d "$dev" --get-ctrl vertical_blanking,digital_gain | tr -d ' ' | paste -sd,)
    printf '        v4l2-ctl -d %s --get-ctrl vertical_blanking,digital_gain -> %s\n' "$dev" "$got"
    if [[ $got == "vertical_blanking:$SENSOR_VBLANK,digital_gain:$SENSOR_DIGITAL_GAIN" ]]; then
        pass "sensor controls have the configured values"
    else
        fail "sensor controls are '$got'"
    fi
else
    fail "no V4L2 subdevice named '$SENSOR_NAME_GLOB' found"
fi

info "6. libcamera tuning file"
if [[ -f $TUNING_FILE_DEST ]] && cmp -s "$TUNING_FILE" "$TUNING_FILE_DEST"; then
    pass "$TUNING_FILE_DEST matches the repository"
else
    fail "$TUNING_FILE_DEST missing or different from $TUNING_FILE_REL"
fi
shipped="/usr/share/libcamera/ipa/simple/$(basename -- "$TUNING_FILE_DEST")"
if [[ -e $shipped ]]; then
    note "Fedora's libcamera now ships $shipped; ours in /etc overrides it. Consider removing ours (README: 'When to remove')."
fi

info "6b. apps holding the raw IPU7 video nodes"
# libcamera (inside WirePlumber) needs /dev/video0. An app that opens the raw
# "ipu7" nodes through V4L2 (Zen without the PipeWire pref, Cheese without
# pw-v4l2) gets no picture and makes the camera "busy" for everyone else.
hogs=""
for fd in /proc/[0-9]*/fd/*; do
    target=$(readlink "$fd" 2>/dev/null) || continue
    [[ $target == /dev/video* ]] || continue
    pid=${fd#/proc/}
    pid=${pid%%/*}
    comm=$(cat "/proc/$pid/comm" 2>/dev/null || echo "?")
    case $comm in wireplumber|pipewire) continue ;; esac
    # The optional denoise service opens the camera through libcamera itself.
    grep -qa 'imx471_denoise.py' "/proc/$pid/cmdline" 2>/dev/null && continue
    hogs+="$pid ($comm) holds $target"$'\n'
done
hogs=$(sort -u <<<"$hogs" | sed '/^$/d')
if [[ -z $hogs ]]; then
    pass "no app other than PipeWire/WirePlumber (or the denoise service) holds /dev/video*"
else
    while IFS= read -r line; do note "$line"; done <<<"$hogs"
    note "If the camera is 'busy' elsewhere, quit these. Browsers: scripts/browser-pipewire.sh; Cheese: scripts/cheese-pw-v4l2.sh"
fi

info "7. capture (cam -c 1 --capture=60)"
if [[ $CAMERA -eq 1 ]]; then
    require_cmd cam libcamera-tools
    log=$(LIBCAMERA_LOG_LEVELS='*:ERROR,IPAProxy:INFO' timeout 90 cam -c 1 --capture=60 2>&1 || true)
    if grep -qF "Using tuning file $TUNING_FILE_DEST" <<<"$log"; then
        pass "libcamera uses $TUNING_FILE_DEST"
    else
        fail "libcamera did not report using $TUNING_FILE_DEST"
    fi
    # Average fps from the first and last frame timestamps.
    fps=$(awk '/cam0-stream0 seq:/ { t[n++] = $1 } END { if (n > 1) printf "%.1f", (n - 1) / (t[n-1] - t[0]) }' <<<"$log")
    frames=$(grep -c 'cam0-stream0 seq:' <<<"$log" || true)
    if [[ -z $fps ]]; then
        fail "no frames captured:"; printf '%s\n' "$log" | tail -5
    else
        printf '        %s frames, average %s fps\n' "$frames" "$fps"
        if awk -v f="$fps" 'BEGIN { exit !(f >= 25 && f <= 35) }'; then
            pass "about 30 fps, as expected with vertical_blanking=$SENSOR_VBLANK"
        else
            fail "frame rate $fps is not about 30 fps"
        fi
    fi
else
    note "skipped; run with --camera (close camera apps first)"
fi

info "7b. optional GPU-denoised virtual camera"
if systemctl --user cat "$DENOISE_SERVICE" >/dev/null 2>&1; then
    # Enabled = linked into pipewire.service.wants, like WirePlumber, so it
    # starts with PipeWire at every login.
    if [[ $(systemctl --user is-enabled "$DENOISE_SERVICE" 2>/dev/null) == enabled ]] &&
        systemctl --user show pipewire.service -p Wants --value | grep -qw "$DENOISE_SERVICE"; then
        pass "$DENOISE_SERVICE is enabled and wanted by pipewire.service (starts at login)"
    else
        fail "$DENOISE_SERVICE will not start at login (re-run scripts/denoise-install.sh)"
    fi
    if systemctl --user is-active --quiet "$DENOISE_SERVICE"; then
        pass "$DENOISE_SERVICE is active"
    else
        fail "$DENOISE_SERVICE is installed but not running (journalctl --user -u $DENOISE_SERVICE)"
    fi
    # Not grep -q: it would exit at the first match, pw-dump would get SIGPIPE
    # writing the rest, and pipefail would turn that into a failure.
    if pw-dump 2>/dev/null | grep -F "\"node.name\": \"$DENOISE_NODE_NAME\"" >/dev/null; then
        pass "PipeWire camera '$DENOISE_NODE_DESCRIPTION' is available"
    else
        fail "PipeWire camera '$DENOISE_NODE_DESCRIPTION' ($DENOISE_NODE_NAME) not found"
    fi
else
    note "not installed (optional: scripts/denoise-install.sh)"
fi

info "7c. optional private libcamera build (for the denoise service)"
if libcamera_private_installed; then
    if grep -qxF "commit $LIBCAMERA_COMMIT" "$LIBCAMERA_STAMP"; then
        pass "$LIBCAMERA_PREFIX is built from $LIBCAMERA_COMMIT"
    else
        fail "$LIBCAMERA_PREFIX is not built from LIBCAMERA_COMMIT (re-run scripts/libcamera-build.sh)"
    fi
    denoise_env="${XDG_CONFIG_HOME:-$HOME/.config}/imx471-fix/denoise.env"
    if [[ -f $denoise_env ]]; then
        if grep -qxF "LD_LIBRARY_PATH='$LIBCAMERA_PREFIX/lib'" "$denoise_env"; then
            pass "the denoise service is configured to use it"
        else
            fail "the denoise service does not use it (re-run scripts/denoise-install.sh)"
        fi
    fi
else
    note "not installed (optional: scripts/libcamera-build.sh)"
fi

info "8. by eye"
note "Open the Camera app (Snapshot), wave a hand quickly: there should be no blue/orange horizontal dashes."
note "If PipeWire has not been restarted since installing: systemctl --user restart pipewire wireplumber"

echo
if [[ $fails -eq 0 ]]; then
    info "all automatic checks passed"
else
    die "$fails check(s) failed"
fi
