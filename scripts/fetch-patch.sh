#!/usr/bin/env bash
# Download the upstream IPU7 patch named in config.env, verify its SHA-256,
# and store it under patches/ with a provenance note on top. The content
# below the note is byte-for-byte the downloaded file.
#
# Usage: scripts/fetch-patch.sh            download, verify, (re)write patch file
#        scripts/fetch-patch.sh --verify   offline: check the stored patch body
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

require_non_root
require_cmd sha256sum coreutils

if [[ ${1:-} == --verify ]]; then
    verify_patch_file
    info "$PATCH_FILE_REL: upstream body matches SHA-256 $PATCH_SHA256"
    exit 0
fi
[[ $# -eq 0 ]] || die "usage: $0 [--verify]"
require_cmd curl curl

DL_DIR="$WORK_DIR/patch"
DL="$DL_DIR/$PATCH_MSGID.mbox"
mkdir -p "$DL_DIR"

info "downloading $PATCH_DOWNLOAD_URL"
curl -fsSL --retry 3 -o "$DL.tmp" "$PATCH_DOWNLOAD_URL" || die "download failed: $PATCH_DOWNLOAD_URL"
mv "$DL.tmp" "$DL"

actual=$(sha256sum "$DL" | cut -d' ' -f1)
if [[ $actual != "$PATCH_SHA256" ]]; then
    die "SHA-256 mismatch for $DL
  expected $PATCH_SHA256 (config.env)
  got      $actual
The patch changed upstream (patchwork may have added review tags, or a new
version was posted). Inspect $DL, then update PATCH_SHA256 in config.env
if you accept it."
fi
info "SHA-256 OK: $actual"

grep -q "^Message-ID: <$PATCH_MSGID>" "$DL" || die "downloaded file does not carry Message-ID <$PATCH_MSGID>"

mkdir -p "$(dirname -- "$PATCH_FILE")"
{
    echo "# Provenance note (added by scripts/fetch-patch.sh; not part of the upstream patch)"
    echo "#"
    echo "# Title:   $PATCH_TITLE"
    echo "# Author:  $PATCH_AUTHOR"
    echo "# Date:    $PATCH_DATE (posted to linux-media)"
    echo "# Msg-ID:  <$PATCH_MSGID>"
    echo "# Lore:    $PATCH_LORE_URL"
    echo "# Patchwork: $PATCH_PATCHWORK_URL"
    echo "# Downloaded from: $PATCH_DOWNLOAD_URL"
    echo "# SHA-256 of the downloaded file (everything after the END OF NOTE line):"
    echo "#   $PATCH_SHA256"
    echo "# Status when imported: accepted into the media tree by Sakari Ailus"
    echo "# (2026-11-25), Cc: stable; not in Fedora kernel 7.3.8-200.fc44."
    echo "# Used instead of Christian Murphy's unmerged clflush patch"
    echo "# (<20260824224139.21256-1-christian@themurphys.eu>) for the same bug."
    echo "#"
    echo "$PATCH_NOTE_END"
    cat "$DL"
} >"$PATCH_FILE"

verify_patch_file
info "wrote $PATCH_FILE_REL"
