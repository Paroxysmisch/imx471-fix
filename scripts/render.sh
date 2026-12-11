#!/usr/bin/env bash
# Regenerate the files derived from config.env:
#   dkms/dkms.conf                 DKMS package definition
#   dkms/depmod.conf               depmod override giving extra/ priority
#   dkms/dracut.conf               keeps those modules out of the initramfs
#   udev/99-imx471-camera.rules    sensor controls applied at boot
# Commit the results. scripts/lint.sh and install.sh refuse stale copies.
#
# Usage: scripts/render.sh
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

require_non_root

write_if_changed() {
    local dest=$1 tmp
    tmp=$(mktemp)
    cat >"$tmp"
    mkdir -p "$(dirname -- "$dest")"
    if [[ -f $dest ]] && cmp -s "$tmp" "$dest"; then
        rm -f "$tmp"
        info "unchanged: ${dest#"$PROJECT_ROOT"/}"
    else
        chmod 0644 "$tmp"
        mv "$tmp" "$dest"
        info "wrote:     ${dest#"$PROJECT_ROOT"/}"
    fi
}

render_dkms_conf | write_if_changed "$DKMS_CONF"
render_depmod_conf | write_if_changed "$DEPMOD_CONF_SRC"
render_dracut_conf | write_if_changed "$DRACUT_CONF_SRC"
render_udev_rule | write_if_changed "$UDEV_RULE"
check_rendered
