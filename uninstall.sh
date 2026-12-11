#!/usr/bin/env bash
# Remove everything install.sh installed and restore Fedora's stock driver.
# Run as root:  sudo ./uninstall.sh
#
# Removes the DKMS package (every version, every kernel), its source in
# /usr/src, the depmod override, the dracut snippet, the udev rule and the
# tuning file, then re-runs depmod and regenerates the initramfs for every
# installed kernel. Packages pulled in by install.sh
# (dkms, kernel-devel, v4l-utils) are left installed. Safe to run more than once.
set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/scripts/lib.sh"

require_root
require_cmd depmod kmod
require_cmd modinfo kmod

KREL=$(uname -r)

# --- DKMS package ---------------------------------------------------------------
if [[ -d /var/lib/dkms/$DKMS_NAME ]]; then
    require_cmd dkms dkms
    for vdir in /var/lib/dkms/"$DKMS_NAME"/*/; do
        [[ -d $vdir ]] || continue
        v=$(basename -- "$vdir")
        [[ $v == kernel-* || $v == source ]] && continue
        info "dkms remove $DKMS_NAME/$v --all"
        dkms remove "$DKMS_NAME/$v" --all || warn "dkms remove $DKMS_NAME/$v failed; continuing"
    done
    rm -rf "/var/lib/dkms/${DKMS_NAME:?}"
else
    info "DKMS package $DKMS_NAME not registered; nothing to remove"
fi
for d in /usr/src/"$DKMS_NAME"-*; do
    [[ -e $d ]] || continue
    info "removing $d"
    rm -rf "$d"
done
# Leftover module files (e.g. if dkms was removed before this script ran)
for k in /lib/modules/*/; do
    for m in "${DKMS_MODULES[@]}"; do
        for f in "$k"extra/"$m".ko*; do
            [[ -e $f ]] || continue
            info "removing leftover $f"
            rm -f "$f"
        done
    done
done

# --- files -------------------------------------------------------------------------
for f in "$DEPMOD_CONF" "$DRACUT_CONF" "$UDEV_RULE_DEST" "$TUNING_FILE_DEST"; do
    if [[ -e $f ]]; then
        info "removing $f"
        rm -f "$f"
    fi
done
# Remove the directories install.sh may have created, only if now empty.
for d in "$(dirname -- "$TUNING_FILE_DEST")" "$(dirname -- "$(dirname -- "$TUNING_FILE_DEST")")" /etc/libcamera; do
    if [[ -d $d ]]; then
        rmdir --ignore-fail-on-non-empty "$d"
    fi
done

# --- depmod / udev -------------------------------------------------------------------
for k in /lib/modules/*/; do
    k=$(basename -- "$k")
    [[ -f /lib/modules/$k/modules.dep ]] || continue
    info "depmod -a $k"
    depmod -a "$k"
done
if command -v udevadm >/dev/null; then
    udevadm control --reload-rules
fi
# Rebuild every initramfs without our depmod/dracut config (dracut copies
# /etc/depmod.d into the image).
if command -v dracut >/dev/null; then
    info "dracut --regenerate-all --force"
    dracut --regenerate-all --force
fi

# --- verify -------------------------------------------------------------------------
for m in "${DKMS_MODULES[@]}"; do
    path=$(modinfo -k "$KREL" -n "${m//-/_}" 2>/dev/null || true)
    if [[ $path == /lib/modules/$KREL/kernel/* ]]; then
        printf '  %-18s -> %s (Fedora stock)\n' "${m//-/_}" "$path"
    else
        warn "${m//-/_} resolves to '${path:-nothing}', expected Fedora's copy under kernel/"
    fi
done

echo
info "uninstall finished. Remaining manual steps:"
echo "  1. Reboot to load Fedora's stock IPU7 driver and the sensor's default"
echo "     vertical_blanking/digital_gain:  systemctl reboot"
echo "  2. Or, without rebooting, as your normal user drop the tuning file from PipeWire:"
echo "       systemctl --user restart pipewire wireplumber"
echo "  Packages dkms, kernel-devel(-matched) and v4l-utils were left installed."
