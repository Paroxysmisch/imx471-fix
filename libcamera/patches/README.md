# libcamera patches

Patches in this directory are applied with `git am`, in file-name order, on top
of `LIBCAMERA_COMMIT` (see `config.env`) by `scripts/libcamera-build.sh`.
Generate them with `git format-patch` from `work/libcamera-src`, so that each
patch has a subject, an author and an explanation.
