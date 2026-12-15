#!/usr/bin/env bash
# Build upstream libcamera (LIBCAMERA_COMMIT, plus our patches) and install it
# into a private prefix that only the denoise service uses. Run as your
# normal user; no root needed. Fedora's libcamera is not touched.
#
# Usage: scripts/libcamera-build.sh            build and install (skips if up to date)
#        scripts/libcamera-build.sh --force    rebuild, discarding edits in the source tree
#        scripts/libcamera-build.sh --undo     remove the private install
#
# Source:  $LIBCAMERA_SRC_REL   (git clone, detached at LIBCAMERA_COMMIT)
# Build:   $LIBCAMERA_BUILD_REL
# Install: ${XDG_DATA_HOME:-~/.local/share}/$LIBCAMERA_PREFIX_SUBDIR
#          with $LIBCAMERA_TUNING_FILE_REL as its IMX471 tuning file.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

require_non_root

force=0
case ${1:-} in
    "") ;;
    --force) force=1 ;;
    --undo)
        [[ $LIBCAMERA_PREFIX == */"$LIBCAMERA_PREFIX_SUBDIR" ]] || die "refusing to remove unexpected path $LIBCAMERA_PREFIX"
        if [[ -d $LIBCAMERA_PREFIX ]]; then
            rm -rf -- "$LIBCAMERA_PREFIX"
            info "removed $LIBCAMERA_PREFIX"
            info "if the denoise service is installed, rerun scripts/denoise-install.sh so it uses Fedora's libcamera"
        else
            info "nothing to remove ($LIBCAMERA_PREFIX does not exist)"
        fi
        exit 0 ;;
    *) die "usage: $0 [--force | --undo]" ;;
esac
[[ $# -le 1 ]] || die "usage: $0 [--force | --undo]"

# --- prerequisites ---------------------------------------------------------
missing=()
for p in "${LIBCAMERA_BUILD_PACKAGES[@]}"; do
    rpm -q --quiet "$p" || missing+=("$p")
done
[[ ${#missing[@]} -eq 0 ]] || die "missing build packages. Install them with:
  sudo dnf install ${missing[*]}"
[[ -f $LIBCAMERA_TUNING_FILE ]] || die "$LIBCAMERA_TUNING_FILE_REL not found"

shopt -s nullglob
patches=("$LIBCAMERA_PATCH_DIR"/*.patch)
shopt -u nullglob

# What a finished install of the current configuration records in its stamp.
want_stamp() {
    local p
    echo "commit $LIBCAMERA_COMMIT"
    for p in "${patches[@]}"; do
        printf 'patch %s %s\n' "$(sha256sum <"$p" | cut -d' ' -f1)" "$(basename -- "$p")"
    done
    printf 'tuning %s\n' "$(sha256sum <"$LIBCAMERA_TUNING_FILE" | cut -d' ' -f1)"
    printf 'meson %s\n' "${LIBCAMERA_MESON_OPTIONS[*]}"
}
if [[ $force -eq 0 && -f $LIBCAMERA_STAMP ]] && diff -q "$LIBCAMERA_STAMP" <(want_stamp) >/dev/null; then
    info "up to date: $LIBCAMERA_PREFIX (use --force to rebuild)"
    exit 0
fi

# --- source ----------------------------------------------------------------
if [[ ! -d $LIBCAMERA_SRC/.git ]]; then
    info "cloning $LIBCAMERA_GIT_URL"
    mkdir -p -- "$(dirname -- "$LIBCAMERA_SRC")"
    git clone -q -- "$LIBCAMERA_GIT_URL" "$LIBCAMERA_SRC"
fi
g() { git -C "$LIBCAMERA_SRC" "$@"; }
if [[ -d $LIBCAMERA_SRC/.git/rebase-apply ]]; then
    g am --abort
fi
if [[ -n $(g status --porcelain --untracked-files=no) && $force -eq 0 ]]; then
    die "$LIBCAMERA_SRC_REL has local changes. Turn them into a patch in $LIBCAMERA_PATCH_DIR_REL, or rerun with --force to discard them."
fi
if ! g cat-file -e "$LIBCAMERA_COMMIT^{commit}" 2>/dev/null; then
    info "fetching $LIBCAMERA_GIT_URL"
    g fetch -q origin
    g cat-file -e "$LIBCAMERA_COMMIT^{commit}" 2>/dev/null || die "commit $LIBCAMERA_COMMIT not found upstream"
fi
g checkout -q -f --detach "$LIBCAMERA_COMMIT"
info "libcamera $(g describe --tags --always) ($(g log -1 --format=%cs))"

for p in "${patches[@]}"; do
    info "applying $(basename -- "$p")"
    if ! g -c user.name=imx471-fix -c user.email=imx471-fix@localhost am -q --committer-date-is-author-date "$p"; then
        g am --abort || true
        die "$(basename -- "$p") does not apply to $LIBCAMERA_COMMIT"
    fi
done

# --- build and install -----------------------------------------------------
setup=(meson setup)
[[ -f $LIBCAMERA_BUILD/meson-private/coredata.dat ]] && setup+=(--reconfigure)
info "configuring (prefix $LIBCAMERA_PREFIX)"
"${setup[@]}" "$LIBCAMERA_BUILD" "$LIBCAMERA_SRC" --prefix="$LIBCAMERA_PREFIX" \
    "${LIBCAMERA_MESON_OPTIONS[@]}" >"$LIBCAMERA_BUILD.setup.log" 2>&1 ||
    { tail -n 30 "$LIBCAMERA_BUILD.setup.log" >&2; die "meson setup failed (log: $LIBCAMERA_BUILD_REL.setup.log)"; }

# Tuning files are looked up in <sysconfdir>/libcamera/ipa/<ipa>/ first.
ipa_conf_dir="$LIBCAMERA_PREFIX/etc/libcamera/ipa"
grep -q "IPA_CONFIG_DIR \"$ipa_conf_dir:" "$LIBCAMERA_BUILD/config.h" ||
    die "unexpected IPA_CONFIG_DIR in $LIBCAMERA_BUILD_REL/config.h (expected $ipa_conf_dir first)"

info "building"
ninja -C "$LIBCAMERA_BUILD" >"$LIBCAMERA_BUILD.ninja.log" 2>&1 ||
    { tail -n 40 "$LIBCAMERA_BUILD.ninja.log" >&2; die "build failed (log: $LIBCAMERA_BUILD_REL.ninja.log)"; }

info "installing"
rm -f -- "$LIBCAMERA_STAMP"
meson install -C "$LIBCAMERA_BUILD" --quiet
install -D -m 0644 "$LIBCAMERA_TUNING_FILE" "$ipa_conf_dir/$LIBCAMERA_IPA_NAME/imx471.yaml"
want_stamp >"$LIBCAMERA_STAMP"

# --- smoke test ------------------------------------------------------------
lib="$LIBCAMERA_PREFIX/lib"
[[ -f $lib/libcamera.so && -f $lib/gstreamer-1.0/libgstlibcamera.so ]] ||
    die "install is missing libcamera.so or the GStreamer plugin under $lib"
info "cameras seen by the new build:"
LD_LIBRARY_PATH="$lib" LIBCAMERA_LOG_LEVELS='*:ERROR' "$LIBCAMERA_PREFIX/bin/cam" --list | sed 's/^/        /'
info "installed into $LIBCAMERA_PREFIX"
info "the denoise service picks it up after: scripts/denoise-install.sh"
