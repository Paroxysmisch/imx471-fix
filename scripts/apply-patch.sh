#!/usr/bin/env bash
# Apply the stored upstream patch (patches/, verified against config.env) to
# the Fedora driver copy in src/ipu7. Does nothing if it is already applied.
#
# Usage: scripts/apply-patch.sh
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

require_non_root
require_cmd git git
[[ -d $SRC_DIR ]] || die "$SRC_DIR_REL missing; run scripts/fetch-source.sh first"

verify_patch_file

# Patch paths look like a/drivers/staging/media/ipu7/<file>; strip the
# "a/" plus every component of KERNEL_SUBDIR and re-root at src/ipu7.
slashes=${KERNEL_SUBDIR//[^\/]/}
strip=$(( ${#slashes} + 2 ))
apply() { patch_body | git -C "$PROJECT_ROOT" apply -p"$strip" --directory="$SRC_DIR_REL" "$@"; }

if apply --reverse --check 2>/dev/null; then
    info "patch already applied to $SRC_DIR_REL; nothing to do"
    exit 0
fi
apply --check || die "patch does not apply cleanly to $SRC_DIR_REL; it needs adapting (see README)"
apply --verbose
info "applied $PATCH_FILE_REL to $SRC_DIR_REL"
git -C "$PROJECT_ROOT" diff --stat -- "$SRC_DIR_REL"
