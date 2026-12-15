# imx471-fix: built-in webcam fixes for the ThinkPad X1 Carbon Gen 14 on Fedora

Three independent fixes for the Sony IMX471 camera behind Intel IPU7 on a
ThinkPad X1 Carbon Gen 14 (21V8S0VG00, Panther Lake) running Fedora 44 with
kernel 7.3.x and libcamera 0.7.2:

| # | Problem | Fix | Installed as |
|---|---------|-----|--------------|
| 1 | Blue/orange horizontal dashes around moving objects ([Fedora bug 2502786](https://bugzilla.redhat.com/show_bug.cgi?id=2502786)) | Fedora's own IPU7 driver plus one upstream patch, built with DKMS | DKMS package `ipu7-snoop/1.0` → `/lib/modules/<kver>/extra/intel-ipu7{,-isys}.ko.xz`, plus `/etc/depmod.d/ipu7-snoop.conf` and `/etc/dracut.conf.d/ipu7-snoop.conf` |
| 2 | Image too dark even at maximum exposure/gain | Longer frame (more exposure range) and 2× sensor digital gain, set by udev at boot | `/etc/udev/rules.d/99-imx471-camera.rules` |
| 3 | No libcamera tuning for the IMX471 (it falls back to `uncalibrated.yaml`) | Hand-tuned colour matrix for the simple IPA | `/etc/libcamera/ipa/simple/imx471.yaml` |

All names and values (DKMS name/version, kernel restriction, sensor settings,
install paths, patch URL and checksum) are defined once in
[`config.env`](config.env).

## Fix 1: the IPU7 cache-coherency patch

### What's wrong
The IPU7 input system (ISYS) writes captured frames to memory **without
snooping the CPU caches** (`is_snoop = 0` on the firmware output pin). On x86,
the DMA API assumes devices are cache-coherent, so videobuf2's "sync for CPU"
does nothing. If the CPU read a buffer the last time it was used, it can see
stale 64-byte cache lines from that older frame. Where the scene moves, these
show up as short coloured horizontal dashes. `LIBGL_ALWAYS_SOFTWARE=1 qcam`
hides the problem only because it reads the frames differently, and it costs
about a third of the CPU.

### Which patch, and why
- Requested originally: *"[PATCH] media: staging/ipu7: Synchronize capture
  buffers at the vb2 boundaries"* by Christian Murphy, 2026-08-24
  (`<20260824224139.21256-1-christian@themurphys.eu>`). It flushes each buffer
  with `clflush` in `buf_prepare`/`buf_finish`. When checked (2026-12-11) it
  was still **New** on patchwork with no replies and no v2.
- **Used instead:** *"[PATCH] media: staging/ipu7: snoop ISYS writes to
  capture buffers"* by **Sergey Lebedev**, 2026-10-07
  (`<20261007183311.24637-1-lsa.uz@pm.me>`,
  [patchwork](https://patchwork.linuxtv.org/project/linux-media/patch/20261007183311.24637-1-lsa.uz@pm.me/),
  [lore](https://lore.kernel.org/linux-media/20261007183311.24637-1-lsa.uz@pm.me/)).
  It's a one-line change that sets `is_snoop = 1`, so the hardware keeps the
  CPU caches coherent. It carries `Fixes: a516d36bdc3d` and `Cc: stable`. On
  2026-11-25 the maintainer, Sakari Ailus, replied that it (and Antti
  Laakso's equivalent for the IPU7 code in the ipu6 driver) **has been
  merged** into the media tree. It isn't in Fedora 7.3.8-200.fc44, in any
  7.3.y stable release up to 7.3.8, or in Linus's tree as of v7.4-rc6
  (checked on 2026-12-11). Its
  author reports that with snooping on, no stale rows were left at all,
  whereas `clflush` before reading still left a few. Because this is the fix
  upstream took, it's also what Fedora will eventually ship.
- The patch is stored, byte-for-byte as downloaded from patchwork, in
  [`patches/`](patches/) under a provenance note with its SHA-256.

### Where the driver source comes from
`src/ipu7/` is `drivers/staging/media/ipu7` from Fedora's **signed kernel
SRPM `kernel-7.3.8-200.fc44.src.rpm`**, after the patches that `kernel.spec`
`%prep` applies (`patch-7.3-redhat.patch`, which doesn't touch this
directory, and the empty `linux-kernel-test.patch`). Checksums are in
[`src/FEDORA-SOURCE`](src/FEDORA-SOURCE). Git history shows the pristine
import and the patch as separate commits, so `git show` on the patch commit
gives the exact change.

**Proof that it matches what Fedora ships:** Fedora built 7.3.8 with the same
gcc (16.2.1 20261029) that's installed here. Built from the pristine import
commit, both modules have **byte-identical `.text`** (machine code) to
Fedora's `intel-ipu7.ko.xz` and `intel-ipu7-isys.ko.xz`. With the patch,
`intel-ipu7` is still identical, and `intel-ipu7-isys` differs by **one
instruction** in `ipu7_isys_fw_pin_cfg` (`mov $0x1` → `mov $0x101`, which
sets the `is_snoop` bit). `scripts/build.sh` repeats this comparison on every
build.

### How it's installed
- DKMS package `ipu7-snoop/1.0` ([`dkms/dkms.conf`](dkms/dkms.conf)) builds
  `intel-ipu7` and `intel-ipu7-isys` with `CONFIG_VIDEO_INTEL_IPU7=m`, **only
  for kernels matching `^7\.3\.`** (`BUILD_EXCLUSIVE_KERNEL`). This copy is
  frozen at Fedora's 7.3 driver and could be wrong on 7.4, so it's never
  built there.
- **Priority over Fedora's copy:** Fedora's dkms always installs into
  `/lib/modules/<kver>/extra/`, ignoring `DEST_MODULE_LOCATION`. Fedora ships
  no `depmod.d` config, so depmod uses its default search order,
  `updates built-in`, and `extra/` gets the *same* priority as `kernel/`.
  Tested in a scratch tree: which copy wins then depends on directory scan
  order. [`dkms/depmod.conf`](dkms/depmod.conf), installed as
  `/etc/depmod.d/ipu7-snoop.conf`, adds `override intel-ipu7 * extra` and
  `override intel-ipu7-isys * extra`. Note that the names must be the
  hyphenated *file* names; underscores don't work. With that file, `extra/`
  wins in both orders (`scripts/selftest.sh`, step 4). It only affects these
  two modules, and does nothing for kernels without a DKMS copy.
- **Keeping the driver out of the initramfs:** Fedora's dracut module
  `70kernel-modules-extra` copies every module named in a depmod.d `override`
  line into the initramfs, and dkms regenerates every initramfs after an
  install. The IPU7 driver doesn't declare its firmware (`MODULE_FIRMWARE`),
  so the firmware isn't copied with it. The first install went wrong exactly
  this way: `intel_ipu7` loaded from the initramfs, failed with
  `Requesting signed firmware intel/ipu/ipu7ptl_fw.bin failed` (-ENOENT),
  never retried, and `intel_ipu7_isys` and the camera never appeared.
  [`dkms/dracut.conf`](dkms/dracut.conf), installed as
  `/etc/dracut.conf.d/ipu7-snoop.conf`, sets
  `omit_drivers+=" intel_ipu7 intel_ipu7_isys "`, so the driver loads from
  the root filesystem as Fedora's stock driver always did. `install.sh`
  installs it *before* `dkms install`, then checks every 7.3 initramfs with
  `lsinitrd` and regenerates any that still contain the modules.
  `scripts/selftest.sh --initramfs` checks this without root.
- **New kernels:** `install.sh` installs `dkms` and `kernel-devel-matched`.
  Fedora's dkms package provides `/usr/lib/kernel/install.d/40-dkms.install`,
  so `kernel-install` (run on every kernel package install) calls
  `dkms kernel_postinst`, which rebuilds `AUTOINSTALL="yes"` packages. For
  7.4+ kernels, `BUILD_EXCLUSIVE_KERNEL` skips the build, and Fedora's stock
  driver is used.
- **Secure Boot:** it was *disabled* on this machine when checked
  (`mokutil --sb-state`). Fedora's dkms signs the modules anyway, with a key it
  generates in `/var/lib/dkms/mok.key` / `mok.pub`. Those files stay there and
  are never copied into this repository. If you turn Secure Boot on,
  `install.sh` prints the enrolment steps (see below). It never changes
  Secure Boot or bootloader settings.
- Out-of-tree modules taint the kernel with flag `O`. That's expected, and
  it's how `scripts/check-installed.sh` tells the DKMS copy from Fedora's.
  With Secure Boot off, you'll also see `E` ("module verification failed:
  signature and/or required key missing"), because the DKMS key isn't
  enrolled. That's harmless.

## Fix 2: sensor brightness (udev)
libcamera's automatic exposure reaches the driver maximums (exposure 1290 at
the default frame length, analogue gain 800), and the image is still dark.
Two sensor controls that libcamera never touches are set when the sensor's
V4L2 subdevice appears:

- `vertical_blanking=1528` doubles the frame length from 1308 to 2616 lines,
  which allows twice the exposure (the maximum becomes 2598). The frame rate
  drops from 60 to about 30 fps (28.9 fps measured).
- `digital_gain=512` is 2× sensor digital gain (256 = 1×).

[`udev/99-imx471-camera.rules`](udev/99-imx471-camera.rules) is generated
from `config.env` by `scripts/render.sh`. It matches any `v4l-subdev*` whose
`name` is `imx471*`, so the changing subdevice number doesn't matter, and it
runs `v4l2-ctl` (package `v4l-utils`). `install.sh` reloads the rules, resets
both controls to their defaults, triggers the rule and reads the values back,
so it takes effect without a reboot.

## Fix 3: libcamera tuning file
libcamera 0.7.2 has no tuning file or sensor helper for the IMX471. It looks
for `imx471.yaml` in `/etc/libcamera/ipa/simple/` before
`/usr/share/libcamera/ipa/simple/`.
[`libcamera/imx471.yaml`](libcamera/imx471.yaml) is a hand-tuned colour
matrix, not a measured calibration. Its rows sum to 1.30 on purpose, as a
brightness boost. It's installed exactly as written. PipeWire only reads it
when it starts, so restart PipeWire or reboot afterwards.

## Repository layout
```
config.env                 every name/value used below (single source of truth)
install.sh / uninstall.sh  run with sudo
src/ipu7/                  Fedora 7.3.8-200.fc44 IPU7 driver + the patch
src/FEDORA-SOURCE          SRPM/tarball provenance and checksums
patches/                   upstream patch with provenance note + SHA-256
dkms/dkms.conf             DKMS package (generated)
dkms/depmod.conf           depmod override (generated)
dkms/dracut.conf           keeps the IPU7 modules out of the initramfs (generated)
udev/99-imx471-camera.rules  sensor controls (generated)
libcamera/imx471.yaml      tuning file (verbatim)
scripts/fetch-source.sh    get Fedora's driver source for a kernel release
scripts/fetch-patch.sh     download + verify the patch (--verify: offline check)
scripts/apply-patch.sh     apply the patch to src/ipu7 (no-op if applied)
scripts/build.sh           test-build as your user; compare code with Fedora's
scripts/render.sh          regenerate the generated files from config.env
scripts/selftest.sh        checks without root (--camera: use camera, --initramfs: scratch image)
scripts/check-installed.sh post-reboot checklist (--camera: 60-frame capture)
scripts/stale-lines-test.sh raw-capture test for stale cache lines (the dashes)
scripts/gpu-lines-test.sh  test for libcamera's GPU-debayer line artefacts (known issue)
scripts/browser-pipewire.sh  make Zen/Firefox profiles use the PipeWire camera (--undo)
scripts/cheese-pw-v4l2.sh  per-user Cheese launcher that runs it under pw-v4l2 (--undo)
scripts/denoise-install.sh optional GPU-denoised virtual camera, user service (--undo)
scripts/libcamera-build.sh optional private libcamera master build for it (--force, --undo)
libcamera/patches/         our libcamera patches (GPU denoising, packed-Bayer precision), applied with git am
libcamera/imx471-softisp.yaml  tuning file for the private build (Denoise, Lsc, exposure target)
scripts/lsc-calibrate.sh   flat-field lens shading calibration (--refit); uses scripts/lsc_fit.py
denoise/                   the virtual camera program and its systemd user unit
scripts/lint.sh            shellcheck everything + generated-file check
work/                      downloads, extracted trees, builds (git-ignored)
```
Scripts refuse to run as root unless they need it (`install.sh`,
`uninstall.sh`), which in turn refuse to run without it. They all work from
any directory.

## Install
From fish, in this directory:

```fish
scripts/selftest.sh --camera --initramfs   # optional, as your user: everything checkable without root
sudo ./install.sh
```

`install.sh` is safe to run again. It:
1. installs `dkms`, `v4l-utils`, `kernel-devel-<running>` and
   `kernel-devel-matched-<running>`, and checks that dkms's kernel-install
   hook exists;
2. installs the dracut snippet and the depmod override, removes any earlier version of the DKMS
   package, copies `src/ipu7` and `dkms.conf` to `/usr/src/ipu7-snoop-1.0`,
   runs `dkms add`, `build` and `install` for the running kernel (and any
   other installed 7.3 kernel with headers), and checks that
   `modinfo -n intel_ipu7_isys` points to `extra/`;
3. if Secure Boot is enabled, checks the module signatures and whether the
   DKMS key is enrolled;
4. installs the udev rule, reloads udev, triggers the rule for the imx471
   subdevice and reads the values back;
5. installs the tuning file;
6. prints the remaining manual steps.

Remaining manual steps (also printed by `install.sh`):
1. **Only if Secure Boot is enabled** and the key isn't enrolled yet:
   ```fish
   sudo mokutil --import /var/lib/dkms/mok.pub
   ```
   Pick a one-time password. At the next boot, shim shows a blue
   **"Perform MOK management"** screen (MokManager). Press a key within 10
   seconds, then choose **Enroll MOK → Continue → Yes**, type the password,
   and choose **Reboot**. If you miss the timeout, the system boots normally
   without enrolling; run the import again. Until the key is enrolled, the
   signed DKMS modules won't load (the camera won't work).
2. Reboot to replace the loaded stock driver: `systemctl reboot`
3. As your user (not sudo), to use the tuning file right away without a
   reboot: `systemctl --user restart pipewire wireplumber`

## Checking it works (after the reboot)
Automated, as your user (close camera apps first):

```fish
scripts/check-installed.sh --camera
```

The same checks by hand (fish syntax):

```fish
dkms status                                     # ipu7-snoop/1.0, 7.3.8-200.fc44.x86_64, x86_64: installed
modinfo -n intel_ipu7_isys                      # /lib/modules/7.3.8-200.fc44.x86_64/extra/intel-ipu7-isys.ko.xz
cat /sys/module/intel_ipu7_isys/taint           # contains O = the loaded module is the DKMS build
set dev /dev/(basename (dirname (grep -l '^imx471' /sys/class/video4linux/v4l-subdev*/name)))
v4l2-ctl -d $dev --get-ctrl vertical_blanking,digital_gain   # 1528 and 512
cam -c 1 --capture=60                           # frame lines show about 30 fps (28.9 measured)
```

Finally, open the Camera app (Snapshot) and wave a hand quickly in front of
the camera. There should be **no blue/orange horizontal lines** around it.

For an objective check, `scripts/stale-lines-test.sh` captures raw frames and
looks for 64-byte blocks that are exact copies of an earlier use of the same
buffer (stale cache lines). With the bug, the patch author found 7.3% of
blocks repeated exactly 4 frames back. With the patched driver on this
machine (2026-12-11), every distance from 1 to 8 frames gave about 0.006%,
the noise floor. That run was never compared against Fedora's stock driver
here, though. To do that, boot a kernel the DKMS package doesn't cover
(e.g. 7.2.4) and run the script again.

## Uninstall
```fish
sudo ./uninstall.sh
systemctl reboot
```
This removes every version of the DKMS package from every kernel, plus
`/usr/src/ipu7-snoop-*`, the depmod override, the dracut snippet, the udev rule and the tuning
file. It then runs `depmod` for every installed kernel and checks that
`modinfo` resolves to Fedora's `kernel/` copies again. After a reboot,
Fedora's stock driver and the sensor's default controls are back. The
packages `dkms`, `kernel-devel(-matched)` and `v4l-utils` are left installed;
remove them with dnf if you like.

## Redoing the driver for a new kernel
Fedora 7.3.y updates are rebuilt **automatically** by DKMS from the frozen
7.3.8 source. That's usually fine, but it would silently undo any IPU7 fixes
the newer 7.3.y brings in. To rebase onto the new kernel's own source (as your
user, after booting it and installing its `kernel-devel`):

```fish
scripts/fetch-source.sh                 # replaces src/ipu7 with Fedora's source for `uname -r`
git add src; git commit -m "Import Fedora <nvr> drivers/staging/media/ipu7 (unmodified)"
git diff HEAD~1 -- src/ipu7             # what changed vs. the previous import (+ the patch, now reverted)
scripts/apply-patch.sh                  # stops if the patch no longer applies cleanly
git add src; git commit -m "Apply snoop patch to src/ipu7"
scripts/build.sh                        # compiles? intel-ipu7 .text identical to Fedora's?
# Bump DKMS_VERSION in config.env (e.g. 1.1), then:
scripts/render.sh; scripts/lint.sh; scripts/selftest.sh
git commit -am "Bump ipu7-snoop to 1.1 for <nvr>"
sudo ./install.sh                       # removes 1.0, installs 1.1
```

If `scripts/apply-patch.sh` reports that the patch is already applied in
reverse, or `grep -n is_snoop src/ipu7/ipu7-isys-video.c` already shows
`is_snoop = 1` in Fedora's pristine source, **Fedora has shipped the fix.
Uninstall instead** (see below). `scripts/fetch-patch.sh` re-downloads the
patch and stops if its SHA-256 no longer matches `config.env` (for example
if patchwork added review tags).

## When to remove it all
Run `sudo ./uninstall.sh` and reboot when any of these happens. For a
partial removal, delete only the relevant file and keep the rest.

- **Fedora ships the IPU7 fix.** It was merged into the media tree with
  `Cc: stable`, so it should reach a 7.3.y/7.4.y stable kernel. Check with:
  ```fish
  rpm -q --changelog kernel-core | grep -i 'snoop ISYS'
  ```
  or see whether the Fedora source contains `is_snoop = 1` (see above). Once
  it's there, the DKMS copy is redundant (and would mask later fixes).
- **Fedora moves to kernel 7.4.** DKMS stops building `ipu7-snoop` for 7.4
  kernels by itself, and Fedora's driver is used. Uninstall to clean up once
  no 7.3 kernels are left. **Caveat:** as of v7.4-rc6, Linus's tree still has
  `is_snoop = 0` in `drivers/staging/media/ipu7` (the fix is queued in the
  media tree for a later merge window). So the coloured lines will probably
  **come back on 7.4** until the `Cc: stable` backport reaches Fedora's 7.4.y
  (check with the `rpm -q --changelog` command above). If that happens, you
  can redo this project for 7.4 by following "Redoing the driver for a new
  kernel" with `DKMS_KERNEL_REGEX='^7\.4\.'`, after checking which driver
  binds the camera on 7.4. The 7.4 development tree also adds IPU7 support to
  the ipu6 driver (`drivers/media/pci/intel/ipu6/ipu7-*`), and Antti Laakso's
  matching snoop patch was merged for that path.
- **Fedora's libcamera gains IMX471 support** (a sensor helper and/or
  `/usr/share/libcamera/ipa/simple/imx471.yaml`). Our file in `/etc`
  **overrides** a shipped one, so remove `/etc/libcamera/ipa/simple/imx471.yaml`
  (and restart PipeWire). With a sensor helper, libcamera's AGC may also
  handle brightness well enough on its own, so consider dropping the udev rule.
  Check with:
  ```fish
  ls /usr/share/libcamera/ipa/simple/
  cam -l 2>&1 | grep -i 'sensor helper'   # the "Failed to create camera sensor helper for imx471" warning disappears
  ```
  `scripts/check-installed.sh` also reports when Fedora ships an `imx471.yaml`.

## Other apps: browsers and Cheese
The IPU7 exposes 32 raw capture nodes, `/dev/video0`–`/dev/video31`, all
named "ipu7". On their own they give no usable picture: they output raw Bayer
data and need the media pipeline set up first, which is what libcamera does.
The working camera is the PipeWire source **"Built-in Front Camera"**
(libcamera, running inside WirePlumber). Apps that open `/dev/video*` directly
through V4L2 list "ipu7" devices that don't work. **While they hold
`/dev/video0`, libcamera can't start, so the camera breaks for every other app
too.** WirePlumber's log then says
`/dev/video0: Unable to request 4 buffers: Device or resource busy`, and
`scripts/check-installed.sh` (step 6b) lists the culprit.

| App | Camera access | Status (tested 2026-12-11) |
|-----|---------------|----------------------------|
| Snapshot (Camera) | PipeWire | works |
| Firefox 162 (Fedora RPM) | PipeWire (Fedora sets `media.webrtc.camera.allow-pipewire=true`) | works: 1280×720, ~28 fps |
| Zen 1.26b (tarball) | V4L2 by default: broken, and blocks the camera | works after `scripts/browser-pipewire.sh` (~28 fps) |
| Cheese (Fedora RPM) | V4L2 (GStreamer `v4l2src`) | works under `pw-v4l2` (package `pipewire-v4l2`): use `scripts/cheese-pw-v4l2.sh` |
| Cheese (Flathub) | V4L2 inside the sandbox; can't use `pw-v4l2` | doesn't work; hidden by the launcher above. Remove with `flatpak uninstall org.gnome.Cheese` if you like |

- `scripts/browser-pipewire.sh` adds
  `user_pref("media.webrtc.camera.allow-pipewire", true);` to `user.js` in
  every Zen/Firefox profile it finds (roots listed in `config.env`), so restart
  the browser afterwards. `--undo` removes its lines but doesn't restore a
  value it replaced. The first time a browser uses the camera, the desktop may
  ask for permission (camera portal).
- `scripts/cheese-pw-v4l2.sh` writes
  `~/.local/share/applications/org.gnome.Cheese.desktop`, generated from
  Fedora's entry, with `Exec=pw-v4l2 cheese` and `DBusActivatable=false`
  (with D-Bus activation on, GNOME ignores `Exec`). It takes priority over
  both Fedora's and the flatpak's launcher. `--undo` removes it. Under
  `pw-v4l2`, `/dev/video0` is the PipeWire camera and the raw nodes are
  hidden (checked with `pw-v4l2 v4l2-ctl --list-devices`).
- Other V4L2-only apps can be started the same way: `pw-v4l2 <app>`.
- Both scripts change only your user's files; no root is needed.

## Optional: GPU-denoised virtual camera
libcamera's software ISP has no noise reduction: not in 0.7.2, and not in
master as of 2026-12-15, where its TODO lists denoising as "WIP". Two
upstream proposals for its GPU shader are unmerged: Milan Zamazal's RFC
"Denoising while debayering" and Róbert Božik's temporal noise reduction.
This optional user service adds a second camera, **"Front Camera
(denoised)"**, that apps can choose instead of "Built-in Front Camera".
How it denoises depends on whether the private libcamera build (next
section) is installed:

```
with the private build (recommended; DENOISE_NATIVE_DENOISER=libcamera):
libcamerasrc 1280x720 RGBA  (libcamera master + our patches: denoise and scale in its GPU debayer)
  -> copy to ordinary memory -> pipewiresink "Front Camera (denoised)"

without it, or when the camera is busy (shared PipeWire node, Fedora's 0.7.2):
libcamerasrc (native 1920x1088, RGBA)  or  pipewiresrc (shared node, 1600x900)
  -> vapostproc: RGBA -> NV12, scale to 1280x720         (Intel GPU, VA-API)
  -> vapostproc denoise=48 -> RGBA                       (Intel GPU, motion-adaptive)
  -> copy to ordinary memory -> pipewiresink "Front Camera (denoised)"
```

It **starts automatically at every login**. The installer enables it into
`pipewire.service.wants`, the same mechanism Fedora uses for WirePlumber, so
whenever PipeWire starts (socket-activated, right at login) the service
starts too. `PartOf=pipewire.service` restarts it with PipeWire, and
`Restart=on-failure` brings it back after a crash. It's a per-user service:
it runs while you're logged in, which is when PipeWire and camera apps run
anyway. `scripts/check-installed.sh` (step 7b) checks this.

```fish
scripts/denoise-install.sh          # install/update + start (as your user)
scripts/denoise-install.sh --undo   # stop + remove
journalctl --user -u imx471-denoise # its log
```
It needs `libcamera-gstreamer` (`sudo dnf install libcamera-gstreamer`) plus
packages that were already installed here: `pipewire-gstreamer`,
`gstreamer1-plugins-bad-free` and `libva-intel-media-driver`. Settings
(strength, size, names) are the `DENOISE_*` values in `config.env`; re-run the
installer after changing them.

Measured on this laptop (2026-12-12) with Fedora's libcamera and VA-API. For
the private build, see the next section:

| | real camera | denoised camera |
|---|---|---|
| luma noise (median frame-to-frame σ) | 3.66 | 1.08 |
| colour noise (B−G σ) | 17.2 | 5.8 |
| row/column line artefacts | yes at most sizes (see below) | none (native input) |
| frame rate | ~29 fps | ~29 fps (Firefox: 79–85 frames in 3 s) |
| CPU while in use | ~11% of a core (libcamera in WirePlumber) | 23% of a core in total, including libcamera |
| CPU while idle | 0 | ~1% of a core (camera off; the once-a-second `pw-link` check) |

How it behaves:
- **On demand.** The real camera (and its LED) runs only while an app is
  linked to the virtual camera, and stops 3 s after the last one leaves. The
  service checks for links once a second with `pw-link`, and keeps the camera
  listed with a black frame per second.
- **Native input avoids libcamera's line artefacts.** PipeWire's libcamera
  node only offers standard sizes up to 1920×1080, and every one of them makes
  libcamera's GPU scale, which leaves row or column lines (see the known issue
  below; 1600×900 has a column line at x=960). The service therefore opens
  the camera itself with `libcamerasrc` at 1920×1088, and the Intel video
  unit does the scaling, which is clean.
- **Default camera.** The node has `priority.session` 1000
  (`DENOISE_PRIORITY`), higher than the built-in camera's 800, so
  WirePlumber makes it the default video source (`pw-metadata 0` shows
  `default.video.source` = `imx471_denoised`). Apps that open the default
  camera open the denoised one first. Not yet checked: whether Zen/Meet
  follow PipeWire's default. In Meet, pick "Front Camera (denoised)" once
  under Settings → Video; Meet remembers it.
- **Trade-off: exclusive while active.** While the denoised camera uses the
  native input, an app that opens "Built-in Front Camera" fails ("busy").
  The other way round, while another app uses the built-in camera, the
  denoised camera shares it through PipeWire, with Fedora's libcamera
  colours (green with 0.7.2). It switches back to the native input as soon
  as that app lets go. If the camera is still busy when the denoised camera
  starts (a browser that just closed the built-in camera, or WirePlumber
  releasing it), it retries every second for up to 10 s, showing black,
  before sharing. Before 2026-12-15 it shared at the first "busy" and never
  switched back, so opening Google Meet in Zen (which opened the built-in
  camera first) left it green until the service restarted. Tested with
  GStreamer consumers: shared while another app streams, then native within
  a second of it quitting; and native after about 4 s of retries while
  `cam` held the camera.
- Why it's built this way: VA's denoise does nothing on RGB input, so it
  needs NV12. Firefox's PipeWire capture drops frames left in GPU (VA) memory
  and rejects NV12, so frames are copied out and sent as RGBA.
  `pw-dump --monitor` cost 24% of a core while streaming, which is why it
  polls `pw-link` instead.
- `pipewiresink` prints one harmless
  `gst_caps_is_equal: assertion 'GST_IS_CAPS (caps1)' failed` at startup.
  It's a pipewire-gstreamer quirk that also shows with a bare
  `appsrc ! pipewiresink`.

## Optional: newer libcamera with GPU denoising, for the denoised camera
This fixes the green tint and halves the denoised camera's CPU use.

With Fedora's libcamera 0.7.2 the picture is green and the bright areas burn
out. Its soft-ISP white balance (grey world) also counts clipped pixels. Those
have lost their colour, so they pull the gains towards "no correction". Here
about 30% of the raw green pixels clip under the ceiling lights. The fix,
"software_isp: Exclude saturated pixels from AWB statistics", is in libcamera
0.8.0. Fedora 44 doesn't have 0.8 (as of 2026-12-15, only Fedora 46 does).

`scripts/libcamera-build.sh` builds upstream master at `LIBCAMERA_COMMIT`
(0.8.0 + 72 commits, including the reworked exposure control), plus any
patches in `libcamera/patches/`. It installs into
`~/.local/share/imx471-fix/libcamera` with
[`libcamera/imx471-softisp.yaml`](libcamera/imx471-softisp.yaml) as its
tuning file. 0.8 renamed the IPA from `simple` to `softisp`, so the file goes
in `etc/libcamera/ipa/softisp/` there. It's separate from `imx471.yaml`
because Fedora's 0.7.2 rejects algorithms it doesn't know, such as
`Denoise`. Nothing system-wide changes. 0.8
changes the library ABI, and PipeWire's camera plugin is built against 0.7,
so **only the denoised camera uses it**. "Built-in Front Camera" (and the
denoised camera's shared fallback) stay on Fedora's 0.7.2.

```fish
sudo dnf install meson ninja-build libyaml-devel python3-jinja2 python3-ply systemd-devel gstreamer1-devel gstreamer1-plugins-base-devel libevent-devel
scripts/libcamera-build.sh            # ~20 s on this laptop; skips if up to date
scripts/denoise-install.sh            # point the service at it
scripts/libcamera-build.sh --undo     # remove it (then re-run denoise-install.sh)
```
`denoise-install.sh` sets `LD_LIBRARY_PATH`, `GST_PLUGIN_PATH_1_0` and its
own `GST_REGISTRY_1_0` for the service. The private `libcamerasrc` wins over
Fedora's; the service logs which one it loaded.

Sensor controls: the newer exposure control sets `vertical_blanking` itself
and leaves its value behind. At 1× digital gain it also uses twice the
exposure for the same brightness, which means less noise. So while the native
input runs, the service sets `digital_gain=256` (`DENOISE_NATIVE_DIGITAL_GAIN`).
When it stops, and when the service starts, it restores the udev values
(1528/512) that Fedora's 0.7.2 needs.

### Our libcamera patches: denoising in the GPU debayer
libcamera has no noise reduction, so the private build adds it
([`libcamera/patches/`](libcamera/patches/), authored here, not upstream):

1. **debayer_egl: spatio-temporal denoising.** With denoising on, a frame
   takes three GPU passes instead of one:
   - The frame is debayered 1:1 into a texture.
   - It's denoised into one of two history textures, reading the other as
     the previous output. This uses a 3×3 bilateral luma filter and an
     edge-aware 9×9 chroma filter. It also blends in earlier frames where
     nothing moved, and uses the new frame where the local brightness or
     colour changed by more than noise can explain, so movement leaves no
     trails.
   - It's scaled into the output buffer.
2. **ipa softisp: a `Denoise` algorithm.** It sets the strength from the
   tuning file (`sigma`, `temporal`, `spatialLuma`, `spatialChroma`) and
   scales `sigma` with the square root of the sensor gain.
3. **shaders: bayer_1x_packed: use the least significant bits.** Since 0.8
   the soft ISP reads the IPU7's packed RAW10 (faster, and it avoids
   corrupt unpacked frames on IPU6/7). The packed shader only used each
   pixel's top 8 bits, which truncates values by 1.5 codes on average. That
   acts like too high a black level, and blue (white-balance gain ~1.7)
   loses the most, so black screens and dark grey came out olive green. A
   dark frame confirmed the sensor's black level is exactly 64 in all four
   channels. A dark monitor that's neutral in raw went from RGB
   23.4/30.8/18.7 to 28.3/29.1/29.7.

With the private build installed, the service asks `libcamerasrc` for
1280×720 directly and skips VA-API. VA-API is still used for the shared
fallback, which comes from Fedora's 0.7.2.

To change a patch, edit `work/libcamera-src` (the build leaves it at the
patched commits), commit, then export the patches again (see
`libcamera/patches/README.md`).

Measured on the denoised camera (2026-12-15, same room and lights; noise in
8-bit units, median frame-to-frame σ):

| | Fedora 0.7.2 + VA-API | master cc00c969, no patches | master + our patches |
|---|---|---|---|
| mid-tone G/R, G/B (1.00 = neutral) | 1.17, 1.69 | 1.01, 1.01 | 1.01, 1.03 |
| pixels clipped to white | 27% | 8% | 8% |
| luma noise / colour (B−G) noise | (1.08 / 5.8 on 12-12) | 0.99 / 4.28 (no denoising) | 0.24 / 0.45 |
| CPU while in use | 23% of a core | 23% of a core (+ VA-API) | 10–17% of a core |
| row/column line artefacts at 1280×720, 1600×900, 1920×1080 | yes, unless native size | none | none |

The middle column's noise was measured with `cam` at 1920×1088 without
denoising; the others on the node at 1280×720.

CPU figures on this laptop's hybrid CPU vary between sessions, probably
depending on whether the work lands on performance or efficiency cores. The
same build measured 10–11% one afternoon and 16–17% that evening. Compare
builds back to back: patch 0003 measured 17% with and without it, and its
GPU cost is about 0.16 ms per frame (3.27 → 3.43 ms in libcamera's debayer
benchmark).

The colour matrix in `imx471.yaml` roughly doubles whatever cast 0.7.2
leaves (G/B 1.31 without it, 1.64 with it). With master the cast is gone
either way, so the matrix stays as it is.

### Lens shading and exposure (private build only)
`libcamera/imx471-softisp.yaml` also has:

- **Lens shading correction (`Lsc`).** In raw, the corners get only 17% of
  the centre's light. That's centred lens vignetting, stronger left and
  right because of the 16:9 crop; colour also shifts ~7% towards the edges.
  `scripts/lsc-calibrate.sh` measures it from a flat field: 3–4 sheets of
  white paper held flat over the lens, facing the ceiling lights. It then
  writes a 17×17 table between markers in the tuning file. Brightness
  falloff is corrected 80% (`LSC_LUMA_STRENGTH`) and colour fully. On the
  flat field, corners went from 48% to 83% of the centre's brightness.
  `--refit` recomputes the table from the saved capture
  (`work/lsc-flat.npz`) without the paper.
  **To do:** the committed table predates a fix in the fitting script
  (colour was lost in the 18 corner cells that hit the ×3.98 gain limit,
  which tints the extreme corners green). Run `scripts/lsc-calibrate.sh`
  once more with the paper, then `scripts/libcamera-build.sh`.
- **Exposure target 0.30** (`relativeLuminanceTarget`, libipa default
  0.16). The soft ISP meters the whole frame, so the ceiling lights pulled
  faces dark. With 0.30, the lower centre of the frame went from 61 to 84
  (of 255), and the clipped area from 11% to 23%.

```fish
scripts/lsc-calibrate.sh    # paper over the lens first; ~20 s
scripts/libcamera-build.sh  # installs the tuning file into the private prefix
```

## Known issue: two thin horizontal lines (libcamera, not fixed here)
**Fedora's 0.7.2 only.** libcamera master at `LIBCAMERA_COMMIT` passes
`scripts/gpu-lines-test.sh` at 1280×720, 1600×900 and 1920×1080, with and
without our denoising patches. On 2026-12-15, with the same Mesa
(26.2.8), 0.7.2 still failed. None of the three fixes listed below is in
master, and I haven't bisected which change removed the lines.

After the driver fix, two faint, fixed, bluish horizontal lines may remain
across the picture, at about 22% and 67% of the height in the Camera app.
Diagnosed on 2026-12-11:

- **Not the driver or the sensor.** Raw Bayer frames (`cam -s role=raw`) have
  no rows that stand out across the width.
- **libcamera's GPU debayer, when it scales.** The sensor delivers 1928×1088.
  Snapshot asks for 1920×1080, and the GPU shader then samples the wrong
  Bayer row at a few positions (rows 240 and 720 of 1080). At 1920×1088 there
  are no lines; at 640×480 there's one every 15 rows.
- **Columns too.** Some sizes get vertical lines instead: 1600×900 has a
  strong one at x=960. `scripts/gpu-lines-test.sh` checks both directions.
  The optional denoised camera above avoids all of them by using the native
  size.
- **Only on the hardware GPU.** Software OpenGL (`LIBGL_ALWAYS_SOFTWARE=1`)
  and libcamera's CPU debayer (`LIBCAMERA_SOFTISP_MODE=cpu`) show no lines.
- **Known upstream, not fixed yet.** None of these is merged as of
  2026-12-11, and Fedora ships libcamera 0.7.2-2:
  - Christian Murphy, "libcamera: shaders: Snap unpacked Bayer sampling to
    texel centres" (2026-08-30);
  - Ray Strode, "libcamera: software_isp: debayer_egl: Fix texture sampling
    steps" (2026-10-29,
    [patchwork 28702](https://patchwork.libcamera.org/patch/28702/)).
    Reviewers note that on its own it breaks the packed-Bayer shader;
  - Firas Sharary, "libcamera: shaders: bayer_unpacked: Sample at texel
    centres" (2026-11-15,
    [patchwork 28909](https://patchwork.libcamera.org/patch/28909/)).
    Strode and Sharary describe their fixes as complementary.

Check after any libcamera update (quit Snapshot completely first; it keeps
running in the background and holds the camera):

```fish
scripts/gpu-lines-test.sh                                  # FAIL = lines still there
env LIBCAMERA_SOFTISP_MODE=cpu scripts/gpu-lines-test.sh   # the CPU debayer, for comparison
```

**Workaround (deliberately not installed):** run the debayer on the CPU for
PipeWire. libcamera runs inside WirePlumber. This removes the lines, but it
measured 84% of one core instead of 11% while streaming 1920×1080 (still
28.9 fps), and costs nothing while the camera is off. The drop-in below is
untested:

```fish
mkdir -p ~/.config/systemd/user/wireplumber.service.d
printf '[Service]\nEnvironment=LIBCAMERA_SOFTISP_MODE=cpu\n' > ~/.config/systemd/user/wireplumber.service.d/softisp-cpu.conf
systemctl --user daemon-reload; systemctl --user restart pipewire wireplumber
# undo:
rm ~/.config/systemd/user/wireplumber.service.d/softisp-cpu.conf
systemctl --user daemon-reload; systemctl --user restart pipewire wireplumber
```

## Troubleshooting
- DKMS build log: `/var/lib/dkms/ipu7-snoop/1.0/build/make.log`
- Camera missing, `intel_ipu7` loaded but `intel_ipu7_isys` not, and
  `journalctl -k -b | grep ipu7` shows a firmware -ENOENT within the first
  second of boot: the driver was loaded from the initramfs. Run
  `sudo ./install.sh` again and reboot. To check an image:
  `sudo lsinitrd /boot/initramfs-(uname -r).img | grep ipu7` should print
  only `etc/depmod.d/ipu7-snoop.conf`.
- Kernel messages: `journalctl -k -b | grep -i ipu7`
- If the controls didn't apply (for example, the camera was streaming during
  install): `sudo udevadm trigger --action=add --subsystem-match=video4linux`
