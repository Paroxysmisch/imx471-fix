#!/usr/bin/env bash
# Test-build intel-ipu7.ko and intel-ipu7-isys.ko as a normal user against the
# installed kernel headers, out of tree in work/build/ (src/ stays clean).
#
# Usage: scripts/build.sh [--ref GIT_REF] [KERNEL_RELEASE]
#   KERNEL_RELEASE  defaults to `uname -r`; needs kernel-devel for it
#   --ref GIT_REF   build src/ipu7 as committed at GIT_REF instead of the
#                   working tree (e.g. the pristine Fedora import commit)
#
# After building, compares each module's machine code (.text) with Fedora's
# installed module. Fedora's modules carry no srcversion, so this is the check:
# with the same gcc as Fedora used, the pristine import gives identical .text
# and the patched build differs only in the module(s) the patch touches.
# (.rodata always differs: out-of-tree builds embed different path strings.)
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

require_non_root
require_cmd make make
require_cmd gcc gcc
require_cmd modinfo kmod
require_cmd git git
require_cmd objcopy binutils

REF=""
KREL=""
while [[ $# -gt 0 ]]; do
    case $1 in
        --ref) [[ $# -ge 2 ]] || die "--ref needs a value"; REF=$2; shift 2 ;;
        -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
        -*) die "unknown option $1" ;;
        *) [[ -z $KREL ]] || die "only one KERNEL_RELEASE allowed"; KREL=$1; shift ;;
    esac
done
KREL=${KREL:-$(uname -r)}

KDIR="/lib/modules/$KREL/build"
[[ -f $KDIR/Makefile ]] || die "kernel headers for $KREL not found at $KDIR.
Install them with: sudo dnf install kernel-devel-$(kver_to_vr "$KREL") kernel-devel-matched-$(kver_to_vr "$KREL")"
kernel_matches_dkms_regex "$KREL" ||
    warn "$KREL does not match DKMS_KERNEL_REGEX ($DKMS_KERNEL_REGEX); DKMS would not build for it"

label=${REF:-worktree}
BUILD_DIR="$WORK_DIR/build/$KREL/${label//\//_}"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"
if [[ -n $REF ]]; then
    git -C "$PROJECT_ROOT" rev-parse --verify --quiet "$REF^{commit}" >/dev/null || die "unknown git ref '$REF'"
    info "exporting $SRC_DIR_REL at $REF ($(git -C "$PROJECT_ROOT" log -1 --format='%h %s' "$REF"))"
    git -C "$PROJECT_ROOT" archive "$REF" "$SRC_DIR_REL" | tar -x -C "$BUILD_DIR" --strip-components=2
else
    [[ -d $SRC_DIR ]] || die "$SRC_DIR_REL missing; run scripts/fetch-source.sh"
    cp -a "$SRC_DIR/." "$BUILD_DIR/"
fi

info "building in $BUILD_DIR against $KDIR"
make -C "$KDIR" M="$BUILD_DIR" "$DKMS_KCONFIG" -j"$(nproc)" modules

compiler_note=""
kernel_cc=$(sed -n 's/^#define LINUX_COMPILER[[:space:]]*"\(.*\)"$/\1/p' "$KDIR/include/generated/compile.h" 2>/dev/null || true)
our_cc=$(gcc --version | head -n1)
if [[ -z $kernel_cc || $kernel_cc != "$our_cc"* ]]; then
    compiler_note=" (gcc differs from the kernel's: '$our_cc' vs '${kernel_cc:-unknown}', so .text may differ anyway)"
fi

text_of() {  # text_of <module file> <output>
    local f=$1 out=$2 tmp="$BUILD_DIR/.cmp.ko"
    case $f in
        *.ko.xz)  xz -dc "$f" >"$tmp" ;;
        *.ko.zst) zstd -qdc "$f" >"$tmp" ;;
        *.ko.gz)  gzip -dc "$f" >"$tmp" ;;
        *)        cp "$f" "$tmp" ;;
    esac
    objcopy -O binary --only-section=.text "$tmp" "$out"
    rm -f "$tmp"
}

for m in "${DKMS_MODULES[@]}"; do
    ko="$BUILD_DIR/$m.ko"
    [[ -f $ko ]] || die "$m.ko was not produced"
    vermagic=$(modinfo -F vermagic "$ko")
    [[ $vermagic == "$KREL "* ]] || die "$m.ko vermagic '$vermagic' does not match $KREL"
    stock=$(find "/lib/modules/$KREL/kernel/$KERNEL_SUBDIR" -name "$m.ko*" -print -quit 2>/dev/null || true)
    if [[ -z $stock ]]; then
        cmp_result="no Fedora copy to compare with"
    else
        text_of "$ko" "$BUILD_DIR/.$m.text.built"
        text_of "$stock" "$BUILD_DIR/.$m.text.stock"
        if cmp -s "$BUILD_DIR/.$m.text.built" "$BUILD_DIR/.$m.text.stock"; then
            cmp_result=".text identical to Fedora's"
        else
            cmp_result=".text DIFFERS from Fedora's$compiler_note"
        fi
        rm -f "$BUILD_DIR/.$m.text.built" "$BUILD_DIR/.$m.text.stock"
    fi
    printf '  %-18s vermagic OK, %s\n' "$m.ko" "$cmp_result"
done
info "build OK: modules in $BUILD_DIR"
