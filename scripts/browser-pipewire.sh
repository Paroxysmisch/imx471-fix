#!/usr/bin/env bash
# Make Firefox-based browsers (Zen, Firefox) use the PipeWire camera, which
# goes through libcamera, instead of raw V4L2 (/dev/video*), which on IPU7
# only offers unusable "ipu7" nodes and blocks the real camera while open.
#
# Usage: scripts/browser-pipewire.sh          set the pref in every profile
#        scripts/browser-pipewire.sh --undo   remove the lines this script added
#
# Writes `user_pref("<BROWSER_PIPEWIRE_PREF>", true);` into user.js of every
# profile found under BROWSER_PROFILE_ROOTS (config.env). user.js is read at
# browser start and overrides prefs.js, so restart the browser afterwards.
# Run as your normal user. Safe to run more than once.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

require_non_root

UNDO=0
case ${1:-} in
    --undo) UNDO=1 ;;
    "") ;;
    *) die "usage: $0 [--undo]" ;;
esac

MARK="// added by imx471-fix scripts/browser-pipewire.sh"
LINE="user_pref(\"$BROWSER_PIPEWIRE_PREF\", true); $MARK"
pref_re="user_pref\\(\"${BROWSER_PIPEWIRE_PREF//./\\.}\""

profiles=()
for root in "${BROWSER_PROFILE_ROOTS[@]}"; do
    for prefs in "$HOME/$root"/*/prefs.js; do
        [[ -f $prefs ]] && profiles+=("$(dirname -- "$prefs")")
    done
done
[[ ${#profiles[@]} -gt 0 ]] || die "no Firefox/Zen profiles found under: ${BROWSER_PROFILE_ROOTS[*]}"

changed=0
for p in "${profiles[@]}"; do
    uj="$p/user.js"
    short=${p#"$HOME"/}
    if [[ $UNDO -eq 1 ]]; then
        if [[ -f $uj ]] && grep -qF "$MARK" "$uj"; then
            grep -vF "$MARK" "$uj" >"$uj.tmp" || true
            if [[ -s $uj.tmp ]]; then mv "$uj.tmp" "$uj"; else rm -f "$uj.tmp" "$uj"; fi
            info "removed from ~/$short/user.js"
            changed=1
        fi
        continue
    fi
    if [[ -f $uj ]] && grep -qF "$LINE" "$uj"; then
        info "already set:  ~/$short"
        continue
    fi
    if [[ -f $uj ]] && grep -qE "$pref_re" "$uj"; then
        # Replace any other setting of this pref (for example false).
        grep -vE "$pref_re" "$uj" >"$uj.tmp" || true
        mv "$uj.tmp" "$uj"
        warn "replaced an existing $BROWSER_PIPEWIRE_PREF line in ~/$short/user.js"
    fi
    printf '%s\n' "$LINE" >>"$uj"
    info "set:          ~/$short"
    changed=1
done

if [[ $changed -eq 1 ]]; then
    info "restart the browser(s) for this to take effect"
fi
