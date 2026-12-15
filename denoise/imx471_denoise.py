#!/usr/bin/env python3
# SPDX-License-Identifier: CC0-1.0
"""On-demand GPU-denoised virtual camera for the IMX471 (imx471-fix).

Provides a PipeWire camera node (default "Front Camera (denoised)"). While
an application is linked to it, frames come from the real libcamera camera
and pass through Intel's VA-API video processor on the GPU:

  native input (exclusive use of the camera while active), either
    DENOISE_NATIVE_DENOISER=libcamera: the private libcamera build with our
            denoising patches; libcamera denoises and scales on the GPU:
            libcamerasrc at the output size -> appsink
    DENOISE_NATIVE_DENOISER=vaapi: Fedora's libcamera at the sensor's native
            DENOISE_NATIVE_SIZE (its GPU scaling leaves thin coloured lines),
            then VA-API as below
  shared input, if the camera is busy (another app uses it through PipeWire):
            pipewiresrc on the PipeWire libcamera node at DENOISE_SHARED_SIZE
            (1600x900 has no row lines but one faint column line), then
    -> vapostproc   RGBA -> NV12 + scale to the output size     (GPU)
    -> vapostproc   denoise=<strength>                          (GPU)
    -> appsink
  ==> appsrc -> pipewiresink (mode=provide)

When nothing is linked, the real camera is stopped (privacy LED off) and the
node is kept alive with one black frame per second. Links are polled once a
second with `pw-link`, which costs well under 1% of a core.

Choosing the input: shared only while another app uses the PipeWire libcamera
node (its colours come from Fedora's libcamera). Otherwise native: if the
camera is still busy (e.g. a browser just let go of the built-in camera, or
WirePlumber has not released it yet), retry every second for up to
NATIVE_RETRIES seconds, with black frames meanwhile, before falling back to
shared. In shared mode, switch back to native as soon as no other app uses
the libcamera node any more.

Frames are copied out of GPU (VA) memory into ordinary memory before they
are handed to PipeWire: Firefox's PipeWire capture (libwebrtc) drops frames
that arrive in VA memory, and only accepts RGBA-type formats, not NV12.

Sensor controls (optional, see SENSOR_VARS): the udev rule tunes the sensor
for Fedora's libcamera. When the native input uses a newer private libcamera
build, its exposure control works better with other values, so these are set
once the native stream runs (we then own the camera) and the udev values are
put back when it stops, and at startup in case a previous run crashed.

All settings come from environment variables (see REQUIRED below), written
by scripts/denoise-install.sh from config.env.
"""

import fnmatch
import glob
import json
import os
import signal
import subprocess
import sys

import gi

gi.require_version("Gst", "1.0")
from gi.repository import GLib, Gst  # noqa: E402

try:  # GLib >= 2.80 moved unix_signal_add to GLibUnix
    gi.require_version("GLibUnix", "2.0")
    from gi.repository import GLibUnix  # noqa: E402

    unix_signal_add = GLibUnix.signal_add
except (ImportError, ValueError):
    unix_signal_add = GLib.unix_signal_add

REQUIRED = (
    "DENOISE_LIBCAMERA_ID",      # libcamera camera id, for the native input
    "DENOISE_NATIVE_SIZE",       # native size requested from libcamerasrc, WxH
    "DENOISE_SOURCE_NODE",       # node.name of the PipeWire libcamera node (shared input)
    "DENOISE_NODE_NAME",         # node.name of the virtual camera
    "DENOISE_NODE_DESCRIPTION",  # name shown in apps
    "DENOISE_PRIORITY",          # priority.session (the built-in camera has 800)
    "DENOISE_SHARED_SIZE",       # size requested from the PipeWire node, WxH
    "DENOISE_WIDTH",
    "DENOISE_HEIGHT",
    "DENOISE_FORMAT",            # output pixel format, e.g. RGBA (what browsers accept) or NV12
    "DENOISE_FPS",
    "DENOISE_STRENGTH",          # vapostproc denoise, 0..64
    "DENOISE_STOP_DELAY",        # seconds without consumers before the camera stops
    "DENOISE_NATIVE_DENOISER",   # "libcamera" or "vaapi", see the module docstring
)
# GStreamer formats that libcamerasrc's GPU debayer outputs
LIBCAMERA_FORMATS = ("RGBA", "RGBx", "BGRA", "BGRx")
NATIVE_RETRIES = 10             # seconds of retrying a busy camera before sharing
SENSOR_VARS = (                  # optional; all or none
    "DENOISE_SENSOR_NAME_GLOB",       # V4L2 subdevice name of the sensor, e.g. imx471*
    "DENOISE_SENSOR_NATIVE_CTRLS",    # v4l2-ctl --set-ctrl value while the native input runs
    "DENOISE_SENSOR_RESTORE_CTRLS",   # ... and the values to put back afterwards
)


def log(msg):
    print(msg, flush=True)


def load_config():
    missing = [k for k in REQUIRED if not os.environ.get(k)]
    if missing:
        sys.exit(f"missing environment variables: {', '.join(missing)}")
    c = {k: os.environ[k] for k in REQUIRED}
    for k in ("DENOISE_WIDTH", "DENOISE_HEIGHT", "DENOISE_FPS", "DENOISE_PRIORITY"):
        c[k] = int(c[k])
    c["DENOISE_STRENGTH"] = float(c["DENOISE_STRENGTH"])
    c["DENOISE_STOP_DELAY"] = float(c["DENOISE_STOP_DELAY"])
    if not 0 <= c["DENOISE_STRENGTH"] <= 64:
        sys.exit("DENOISE_STRENGTH must be between 0 and 64")
    for k in ("DENOISE_NATIVE_SIZE", "DENOISE_SHARED_SIZE"):
        try:
            iw, ih = (int(v) for v in c[k].lower().split("x"))
        except ValueError:
            sys.exit(f"{k} must look like 1920x1088")
        c[k] = (iw, ih)
    if c["DENOISE_NATIVE_DENOISER"] not in ("libcamera", "vaapi"):
        sys.exit("DENOISE_NATIVE_DENOISER must be libcamera or vaapi")
    if c["DENOISE_NATIVE_DENOISER"] == "libcamera" and c["DENOISE_FORMAT"] not in LIBCAMERA_FORMATS:
        sys.exit(f"with the libcamera denoiser, DENOISE_FORMAT must be one of {', '.join(LIBCAMERA_FORMATS)}")
    have = [k for k in SENSOR_VARS if os.environ.get(k)]
    if have and len(have) != len(SENSOR_VARS):
        sys.exit(f"set all or none of: {', '.join(SENSOR_VARS)}")
    c["sensor"] = {k: os.environ[k] for k in SENSOR_VARS} if have else None
    return c


def set_sensor_ctrls(name_glob, ctrls):
    """Set V4L2 controls on the sensor subdevice; log and carry on if that fails."""
    for name_file in sorted(glob.glob("/sys/class/video4linux/v4l-subdev*/name")):
        try:
            with open(name_file) as f:
                name = f.read().strip()
        except OSError:
            continue
        if fnmatch.fnmatch(name, name_glob):
            dev = "/dev/" + os.path.basename(os.path.dirname(name_file))
            try:
                r = subprocess.run(["v4l2-ctl", "-d", dev, "--set-ctrl", ctrls],
                                   capture_output=True, text=True, timeout=5, check=False)
            except (OSError, subprocess.TimeoutExpired) as e:
                log(f"sensor controls {ctrls} on {dev} failed: {e}")
                return
            if r.returncode == 0:
                log(f"sensor controls set: {ctrls} ({dev})")
            else:
                log(f"sensor controls {ctrls} on {dev} failed: {r.stderr.strip()}")
            return
    log(f"no V4L2 subdevice named {name_glob}; sensor controls not set")


class VirtualCamera:
    def __init__(self, cfg):
        self.cfg = cfg
        w, h, fps = cfg["DENOISE_WIDTH"], cfg["DENOISE_HEIGHT"], cfg["DENOISE_FPS"]
        fmt = cfg["DENOISE_FORMAT"]
        self.caps_str = f"video/x-raw,format={fmt},width={w},height={h},framerate={fps}/1"
        self.loop = GLib.MainLoop()
        self.cam = None              # camera pipeline while active
        self.failed = False          # set on fatal errors -> non-zero exit (systemd restarts us)
        self.cam_mode = None         # "native" or "shared"
        self.reported_input = False
        self.consumers = 0
        self.others = 0              # links from the libcamera node to other apps
        self.native_failures = 0     # consecutive busy failures of the native input
        self.retry_timer = None
        self.stop_timer = None
        self.black = self._black_frame(fmt, w, h)
        self._build_output()

    @staticmethod
    def _black_frame(fmt, w, h):
        if fmt == "NV12":    # limited range: Y=16, UV=128
            return bytes([16]) * (w * h) + bytes([128]) * (w * h // 2)
        if fmt in ("RGBA", "BGRA", "ARGB", "ABGR", "RGBx", "BGRx", "xRGB", "xBGR"):
            px = bytes(4)
            px = bytes([0, 0, 0, 255]) if fmt in ("RGBA", "BGRA") else \
                bytes([255, 0, 0, 0]) if fmt in ("ARGB", "ABGR") else px
            return px * (w * h)
        sys.exit(f"DENOISE_FORMAT {fmt} not supported (use RGBA, BGRA, NV12, ...)")

    # ---- output side: always running ------------------------------------
    def _build_output(self):
        self.out = Gst.parse_launch(
            f"appsrc name=src is-live=true do-timestamp=true format=time caps={self.caps_str} "
            "max-bytes=0 max-buffers=2 leaky-type=downstream "
            "! queue max-size-buffers=2 leaky=downstream "
            "! pipewiresink name=sink mode=provide sync=false"
        )
        props = Gst.Structure.new_empty("props")
        for k, v in {
            "media.class": "Video/Source",
            "media.role": "Camera",
            "node.name": self.cfg["DENOISE_NODE_NAME"],
            "node.description": self.cfg["DENOISE_NODE_DESCRIPTION"],
            "node.nick": self.cfg["DENOISE_NODE_DESCRIPTION"],
            "priority.session": self.cfg["DENOISE_PRIORITY"],
        }.items():
            props.set_value(k, v)
        sink = self.out.get_by_name("sink")
        sink.set_property("stream-properties", props)
        sink.set_property("client-name", self.cfg["DENOISE_NODE_NAME"])
        self.appsrc = self.out.get_by_name("src")
        bus = self.out.get_bus()
        bus.add_signal_watch()
        bus.connect("message::error", self._on_output_error)

    def _on_output_error(self, _bus, msg):
        err, dbg = msg.parse_error()
        log(f"output pipeline error: {err.message} ({dbg})")
        self.failed = True
        self.loop.quit()

    def _push(self, buf):
        buf.pts = buf.dts = Gst.CLOCK_TIME_NONE   # appsrc re-timestamps
        buf.duration = Gst.CLOCK_TIME_NONE
        self.appsrc.emit("push-buffer", buf)

    def _push_black(self):
        if self.cam is None:
            self._push(Gst.Buffer.new_wrapped(self.black))
        return True   # keep the 1 s timer running

    # ---- camera side: only while consumed -------------------------------
    def _camera_desc(self, mode):
        c = self.cfg
        w, h, fmt = c["DENOISE_WIDTH"], c["DENOISE_HEIGHT"], c["DENOISE_FORMAT"]
        if mode == "native" and c["DENOISE_NATIVE_DENOISER"] == "libcamera":
            # libcamera denoises and scales; see camera-name note below.
            return (f"libcamerasrc name=src ! video/x-raw,format={fmt},width={w},height={h} "
                    "! appsink name=sink emit-signals=true sync=false max-buffers=2 drop=true")
        if mode == "native":
            iw, ih = c["DENOISE_NATIVE_SIZE"]
            # camera-name is set on the element after parsing: the parser
            # would eat the backslash in ids such as \_SB_.LNK0.
            src = f"libcamerasrc name=src ! video/x-raw,format=RGBA,width={iw},height={ih} "
        else:
            iw, ih = c["DENOISE_SHARED_SIZE"]
            # Exactly the configured size if possible; when another app runs
            # the camera at some other size, take 1920x1080 or any RGBA size.
            src = (f"pipewiresrc name=src target-object={c['DENOISE_SOURCE_NODE']} "
                   f"client-name={c['DENOISE_NODE_NAME']}-input "
                   f"! video/x-raw,format=RGBA,width={iw},height={ih};"
                   "video/x-raw,format=RGBA,width=1920,height=1080;video/x-raw,format=RGBA ")
        return (
            src
            + "! queue max-size-buffers=2 leaky=downstream "
            + f"! vapostproc ! video/x-raw(memory:VAMemory),format=NV12,width={w},height={h} "
            # Intel's VPP denoise only acts on YUV input; this pass also
            # converts to the output format.
            + f"! vapostproc denoise={c['DENOISE_STRENGTH']} "
            + f"! video/x-raw,format={fmt},width={w},height={h} "
            + "! appsink name=sink emit-signals=true sync=false max-buffers=2 drop=true"
        )

    def _input_node_name(self):
        return self.cfg["DENOISE_NODE_NAME"] + "-input"

    def _want_camera(self):
        """Start the camera with the right input, unless it runs or a retry is pending."""
        if self.cam is not None or self.retry_timer is not None or self.consumers == 0:
            return
        if self.others > 0:
            self._start_camera("shared")
        else:
            self._start_camera("native")

    def _start_camera(self, mode="native"):
        if self.cam is not None:
            return
        cam = Gst.parse_launch(self._camera_desc(mode))
        if mode == "native":
            cam.get_by_name("src").set_property("camera-name", self.cfg["DENOISE_LIBCAMERA_ID"])
        else:
            props = Gst.Structure.new_empty("props")
            props.set_value("node.name", self._input_node_name())
            cam.get_by_name("src").set_property("stream-properties", props)
        self.reported_input = False
        self.cam_mode = mode
        cam.get_by_name("sink").connect("new-sample", self._on_sample)
        bus = cam.get_bus()
        bus.add_signal_watch()
        bus.connect("message::error", self._on_camera_error)
        self.cam = cam
        cam.set_state(Gst.State.PLAYING)
        log(f"camera starting ({mode} input)")

    def _on_sample(self, sink):
        sample = sink.emit("pull-sample")
        if sample is None:
            return Gst.FlowReturn.OK
        if not self.reported_input:
            self.reported_input = True
            if self.cam_mode == "native":
                self.native_failures = 0
            if self.cam_mode == "native" and self.cfg["sensor"]:
                s = self.cfg["sensor"]
                set_sensor_ctrls(s["DENOISE_SENSOR_NAME_GLOB"], s["DENOISE_SENSOR_NATIVE_CTRLS"])
            caps = sink.get_parent().get_by_name("src").get_static_pad("src").get_current_caps()
            st = caps.get_structure(0) if caps else None
            if st:
                log(f"camera input negotiated: {st.get_value('format')} "
                    f"{st.get_value('width')}x{st.get_value('height')}")
        # Copy out of VA/libcamera memory into ordinary memory (see module docstring).
        src = sample.get_buffer()
        ok, info = src.map(Gst.MapFlags.READ)
        if ok:
            try:
                data = bytes(info.data)
            finally:
                src.unmap(info)
            self._push(Gst.Buffer.new_wrapped(data))
        return Gst.FlowReturn.OK

    def _on_camera_error(self, bus, msg):
        if self.cam is None or bus is not self.cam.get_bus():
            return                                 # stale message from a stopped pipeline
        err, dbg = msg.parse_error()
        mode, started = self.cam_mode, self.reported_input
        self._stop_camera()
        if mode == "native" and not started:
            # The camera is busy: another app, or WirePlumber still holding it.
            self.native_failures += 1
            if self.others == 0 and self.native_failures < NATIVE_RETRIES:
                if self.native_failures == 1:
                    log(f"native input busy ({err.message}); retrying every second")
                self._schedule_retry(1)
            else:
                log(f"native input unavailable ({err.message}); using the shared PipeWire input")
                self.native_failures = 0
                if self.consumers > 0:
                    self._start_camera("shared")
            return
        log(f"camera pipeline error ({mode}): {err.message} ({dbg}); retrying in 3 s")
        self._schedule_retry(3)

    def _schedule_retry(self, seconds):
        if self.retry_timer is None:
            self.retry_timer = GLib.timeout_add_seconds(seconds, self._retry)

    def _retry(self):
        self.retry_timer = None
        self._want_camera()
        return False

    def _stop_camera(self):
        if self.cam is not None:
            self.cam.set_state(Gst.State.NULL)
            self.cam = None
            log("camera stopped")
            if self.cam_mode == "native" and self.reported_input:
                self._restore_sensor()

    def _restore_sensor(self):
        if self.cfg["sensor"]:
            s = self.cfg["sensor"]
            set_sensor_ctrls(s["DENOISE_SENSOR_NAME_GLOB"], s["DENOISE_SENSOR_RESTORE_CTRLS"])

    def _delayed_stop(self):
        self.stop_timer = None
        if self.consumers == 0:
            self._stop_camera()
            self.native_failures = 0
            if self.retry_timer is not None:
                GLib.source_remove(self.retry_timer)
                self.retry_timer = None
        return False

    # ---- consumer tracking: poll `pw-link -l -o` once a second -----------
    # (`pw-dump --monitor` was tried first: while a camera streams it emits a
    # constant flood of updates, and parsing them cost ~24% of a core.)
    def _count_links(self):
        """(links from our node, links from the libcamera node to other apps)"""
        try:
            out = subprocess.run(["pw-link", "--links", "--output"], capture_output=True,
                                 text=True, timeout=2, check=False).stdout
        except (OSError, subprocess.TimeoutExpired) as e:
            log(f"pw-link failed: {e}")
            return self.consumers, self.others
        ours_prefix = self.cfg["DENOISE_NODE_NAME"] + ":"
        source_prefix = self.cfg["DENOISE_SOURCE_NODE"] + ":"
        input_prefix = self._input_node_name() + ":"
        n = others = 0
        port = ""
        for line in out.splitlines():
            if not line.startswith(" "):           # a port line, e.g. "node:output_0"
                port = line
            elif "|->" in line:                    # a link from that port
                target = line.split("|->", 1)[1].strip()
                if port.startswith(ours_prefix):
                    n += 1
                elif port.startswith(source_prefix) and not target.startswith(input_prefix):
                    others += 1
        return n, others

    def _poll(self):
        n, others = self._count_links()
        if others != self.others:
            log(f"other apps using the built-in camera: {self.others} -> {others}")
            self.others = others
            if others == 0 and self.cam is not None and self.cam_mode == "shared":
                log("built-in camera free again; switching back to the native input")
                self._stop_camera()
                self.native_failures = 0
        self._update_consumers(n)
        self._want_camera()
        return True

    def _update_consumers(self, n):
        if n == self.consumers:
            return
        log(f"consumers: {self.consumers} -> {n}")
        self.consumers = n
        if n > 0:
            if self.stop_timer is not None:
                GLib.source_remove(self.stop_timer)
                self.stop_timer = None
            self._want_camera()
        elif self.stop_timer is None:
            delay_ms = int(self.cfg["DENOISE_STOP_DELAY"] * 1000)
            self.stop_timer = GLib.timeout_add(delay_ms, self._delayed_stop)

    # ---- main --------------------------------------------------------------
    def run(self):
        self._restore_sensor()                     # in case a previous run crashed
        self.out.set_state(Gst.State.PLAYING)
        self._push_black()                         # first buffer creates the node
        GLib.timeout_add_seconds(1, self._push_black)
        GLib.timeout_add_seconds(1, self._poll)
        for sig in (signal.SIGINT, signal.SIGTERM):
            unix_signal_add(GLib.PRIORITY_DEFAULT, sig, self.loop.quit)
        c = self.cfg
        native = ("libcamera (denoised and scaled by libcamera)" if c["DENOISE_NATIVE_DENOISER"] == "libcamera"
                  else f"{'x'.join(map(str, c['DENOISE_NATIVE_SIZE']))} + VA-API")
        log(f"virtual camera '{c['DENOISE_NODE_DESCRIPTION']}' ({c['DENOISE_NODE_NAME']}): input native "
            f"{native} or shared {'x'.join(map(str, c['DENOISE_SHARED_SIZE']))} + VA-API, output "
            f"{c['DENOISE_WIDTH']}x{c['DENOISE_HEIGHT']}@{c['DENOISE_FPS']} {c['DENOISE_FORMAT']}, "
            f"VA-API denoise={c['DENOISE_STRENGTH']:g}")
        self.loop.run()
        self._stop_camera()
        self.out.set_state(Gst.State.NULL)
        return 1 if self.failed else 0


def node_exists(name):
    """True if a PipeWire node with this node.name exists (one-off check)."""
    try:
        out = subprocess.run(["pw-dump"], capture_output=True, text=True, timeout=5, check=True).stdout
        objs = json.loads(out)
    except (OSError, subprocess.SubprocessError, ValueError) as e:
        sys.exit(f"cannot query PipeWire with pw-dump: {e}")
    return any(((o.get("info") or {}).get("props") or {}).get("node.name") == name
               for o in objs if o.get("type", "").endswith(":Node"))


def main():
    Gst.init(None)
    for el in ("libcamerasrc", "pipewiresrc", "pipewiresink", "vapostproc", "appsrc", "appsink"):
        if Gst.ElementFactory.find(el) is None:
            sys.exit(f"GStreamer element '{el}' missing (packages: libcamera-gstreamer, pipewire-gstreamer, "
                     "gstreamer1-plugins-bad-free, libva-intel-media-driver)")
    plugin = Gst.ElementFactory.find("libcamerasrc").get_plugin()
    log(f"libcamerasrc {plugin.get_version()} from {plugin.get_filename()}")
    cfg = load_config()
    if node_exists(cfg["DENOISE_NODE_NAME"]):
        sys.exit(f"a PipeWire node named {cfg['DENOISE_NODE_NAME']} already exists; "
                 "is another instance running? (systemctl --user status imx471-denoise)")
    sys.exit(VirtualCamera(cfg).run())


if __name__ == "__main__":
    main()
