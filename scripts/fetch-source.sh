#!/usr/bin/env bash
# Fetch Fedora's kernel SRPM for a kernel release, apply Fedora's own patches
# exactly as kernel.spec %prep does (restricted to the IPU7 driver directory),
# and copy the resulting drivers/staging/media/ipu7 into src/ipu7.
#
# Usage: scripts/fetch-source.sh [KERNEL_RELEASE]
#   KERNEL_RELEASE defaults to `uname -r`, e.g. 7.3.8-200.fc44.x86_64
#
# Downloads and extracted trees go to work/ (git-ignored). Safe to re-run:
# src/ipu7 is replaced with pristine Fedora source each time, so commit (or
# discard) local changes under src/ first.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

require_non_root
for c in dnf:dnf rpm:rpm rpm2cpio:rpm cpio:cpio tar:tar xz:xz git:git sha256sum:coreutils curl:curl; do
    require_cmd "${c%%:*}" "${c#*:}"
done

KREL=${1:-$(uname -r)}
VR=$KREL
# Accept either 7.3.8-200.fc44 or 7.3.8-200.fc44.x86_64
[[ $VR =~ \.(x86_64|aarch64|ppc64le|s390x|riscv64)$ ]] && VR=$(kver_to_vr "$VR")
[[ $VR =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+\.fc[0-9]+$ ]] ||
    die "'$KREL' does not look like a Fedora kernel release (e.g. 7.3.8-200.fc44.x86_64)"
NVR="kernel-$VR"
VERSION=${VR%%-*}
RELEASE=${VR#*-}

cd "$PROJECT_ROOT"
if [[ -n $(git status --porcelain -- src/) ]]; then
    die "src/ has uncommitted changes; commit or discard them before replacing src/ipu7"
fi

SRPM_DIR="$WORK_DIR/srpm"
SRPM="$SRPM_DIR/$NVR.src.rpm"
mkdir -p "$SRPM_DIR"

srpm_ok() { [[ -s $SRPM ]] && rpm -K "$SRPM" 2>/dev/null | grep -q 'digests signatures OK'; }

if srpm_ok; then
    info "reusing verified $SRPM"
else
    rm -f "$SRPM"
    info "downloading $NVR.src.rpm with dnf"
    if ! dnf download --source --destdir "$SRPM_DIR" "$NVR" || [[ ! -s $SRPM ]]; then
        KOJI_URL="https://kojipkgs.fedoraproject.org/packages/kernel/$VERSION/$RELEASE/src/$NVR.src.rpm"
        warn "dnf could not provide $NVR.src.rpm (it may no longer be in the repos); trying Koji"
        curl -fL --retry 3 -o "$SRPM" "$KOJI_URL" || die "could not download $KOJI_URL"
    fi
    info "verifying RPM digests and Fedora signature"
    rpm -K "$SRPM"
    srpm_ok || die "$SRPM failed signature/digest verification (is the Fedora GPG key imported?)"
fi
SRPM_SHA256=$(sha256sum "$SRPM" | cut -d' ' -f1)

EXTRACT="$WORK_DIR/srpm/$NVR"
rm -rf "$EXTRACT"
mkdir -p "$EXTRACT"
info "extracting kernel.spec, tarball and patches"
(cd "$EXTRACT" && rpm2cpio "$SRPM" | cpio -idm --quiet './kernel.spec' './linux-*.tar.xz' './*.patch')

SPEC="$EXTRACT/kernel.spec"
spec_define() { sed -n "s/^%define $1 \(.*\)$/\1/p" "$SPEC" | head -n1; }
TARFILE_RELEASE=$(spec_define tarfile_release)
PATCHVERSION=$(spec_define patchversion)
NOPATCHES=$(spec_define nopatches)
[[ -n $TARFILE_RELEASE && -n $PATCHVERSION ]] || die "could not parse tarfile_release/patchversion from kernel.spec"
[[ ${NOPATCHES:-0} == 0 ]] || die "kernel.spec sets nopatches=$NOPATCHES; this script does not handle that"
TARBALL="$EXTRACT/linux-$TARFILE_RELEASE.tar.xz"
[[ -f $TARBALL ]] || die "tarball $TARBALL not found in SRPM"

# The patches %prep applies, in order (ApplyOptionalPatch / ApplyPatch lines).
mapfile -t PATCHES < <(
    sed -n '/^%prep/,/^%build/p' "$SPEC" |
        sed -n 's/^ApplyOptionalPatch \([^ ]*\).*/\1/p; s/^ApplyPatch \([^ ]*\).*/\1/p' |
        sed -e "s/%{patchversion}/$PATCHVERSION/g" -e "s/%{tarfile_release}/$TARFILE_RELEASE/g"
)
[[ ${#PATCHES[@]} -gt 0 ]] || die "found no ApplyPatch/ApplyOptionalPatch lines in %prep"
for p in "${PATCHES[@]}"; do
    [[ $p != *%* ]] || die "unexpanded macro in patch name '$p'; update this script"
    [[ -f $EXTRACT/$p ]] || die "patch $p listed in %prep but missing from SRPM"
done

TREE="$WORK_DIR/tree/$NVR"
rm -rf "$TREE"
mkdir -p "$TREE"
info "unpacking linux-$TARFILE_RELEASE/$KERNEL_SUBDIR from the tarball"
tar -xJf "$TARBALL" -C "$TREE" --strip-components=1 "linux-$TARFILE_RELEASE/$KERNEL_SUBDIR"
[[ -d $TREE/$KERNEL_SUBDIR ]] || die "$KERNEL_SUBDIR not found in linux-$TARFILE_RELEASE.tar.xz"

# kernel.spec applies with `git --work-tree=. apply` and skips patches of
# 9 lines or fewer (ApplyOptionalPatch). Do the same, limited to our directory;
# hunks for other paths are irrelevant to this driver.
APPLIED_LOG=()
for p in "${PATCHES[@]}"; do
    lines=$(wc -l <"$EXTRACT/$p")
    if [[ $lines -le 9 ]]; then
        APPLIED_LOG+=("$p: skipped by ApplyOptionalPatch ($lines lines)")
        continue
    fi
    touched=$(grep -c "^diff --git a/$KERNEL_SUBDIR/" "$EXTRACT/$p" || true)
    if [[ $touched -gt 0 ]]; then
        (cd "$TREE" && git apply --include="$KERNEL_SUBDIR/*" "$EXTRACT/$p") ||
            die "applying Fedora patch $p to $KERNEL_SUBDIR failed"
    fi
    APPLIED_LOG+=("$p: applied ($touched file(s) under $KERNEL_SUBDIR changed)")
done

info "replacing $SRC_DIR_REL with Fedora's $NVR source"
rm -rf "$SRC_DIR"
mkdir -p "$(dirname -- "$SRC_DIR")"
cp -a "$TREE/$KERNEL_SUBDIR" "$SRC_DIR"

TARBALL_SHA256=$(sha256sum "$TARBALL" | cut -d' ' -f1)
{
    echo "# Provenance of $SRC_DIR_REL. Written by scripts/fetch-source.sh."
    echo "srpm:            $NVR.src.rpm"
    echo "srpm_sha256:     $SRPM_SHA256"
    echo "srpm_signature:  verified with rpm -K (digests signatures OK)"
    echo "tarball:         linux-$TARFILE_RELEASE.tar.xz"
    echo "tarball_sha256:  $TARBALL_SHA256"
    echo "directory:       $KERNEL_SUBDIR"
    echo "fedora_patches:"
    for l in "${APPLIED_LOG[@]}"; do echo "  - $l"; done
    echo "files:"
    (cd "$SRC_DIR" && find . -type f | LC_ALL=C sort | sed 's|^\./|  - |')
} >"$FEDORA_SOURCE_RECORD"

info "done: $SRC_DIR_REL now holds Fedora's $NVR copy of $KERNEL_SUBDIR"
printf '%s\n' "${APPLIED_LOG[@]}"
