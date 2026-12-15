# libcamera patches

Patches in this directory are applied with `git am`, in file-name order, on top
of `LIBCAMERA_COMMIT` (see `config.env`) by `scripts/libcamera-build.sh`.

| Patch | What |
|---|---|
| 0001 | debayer_egl: optional spatio-temporal denoising pass (debayer 1:1 into a texture, denoise against a ping-pong history texture, scale into the output) |
| 0002 | ipa softisp: `Denoise` algorithm, strength from the tuning file and sensor gain |
| 0003 | shaders: bayer_1x_packed: use the 2 least significant bits of packed RAW10 (and 4 of RAW12). Without them, values are truncated by 1.5 codes on average and dark areas turn olive green |

They are our own work, not posted upstream.

## Changing them

`scripts/libcamera-build.sh` leaves `work/libcamera-src` at the patched
commits. Edit there, then:

```fish
cd work/libcamera-src
git commit --amend            # or: git commit --fixup / git rebase -i
rm ../../libcamera/patches/*.patch
git format-patch --no-signature -o ../../libcamera/patches/ (grep '^LIBCAMERA_COMMIT=' ../../config.env | cut -d'"' -f2)..HEAD
cd ../..; scripts/libcamera-build.sh; scripts/denoise-install.sh
```

The build script refuses to run while `work/libcamera-src` has uncommitted
changes (`--force` discards them).
