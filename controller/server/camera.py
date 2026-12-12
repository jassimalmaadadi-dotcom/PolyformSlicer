"""Read-only, opt-in Bambu Studio Go Live media provider.

The owner supplies an approved SDP and a fresh independently observed source
binding. Neither SDP nor image pixels establish printer identity. Construction
does not start a process, contact a printer, or inspect application credentials.
No camera frame or subprocess output is logged or persisted.
"""
from __future__ import annotations

import base64
import hashlib
import ipaddress
import math
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import tempfile
import threading
import time
import uuid
from dataclasses import dataclass
from typing import Callable


class CameraError(ValueError):
    """A fixed public error code, never a raw process/path/media exception."""
    def __init__(self, code):
        self.code = code
        super().__init__(code)


def _number(value):
    return type(value) in (int, float) and math.isfinite(value) and value >= 0


def _uuid(value):
    try:
        return isinstance(value, str) and str(uuid.UUID(value)) == value
    except (ValueError, TypeError, AttributeError):
        return False


@dataclass(frozen=True)
class CameraBinding:
    printer_id: str
    serial_sha256: str
    source_session_id: str

    def __post_init__(self):
        if (not isinstance(self.printer_id, str) or
                re.fullmatch(r"[A-Za-z0-9_-]{1,128}", self.printer_id) is None or
                not isinstance(self.serial_sha256, str) or
                re.fullmatch(r"[0-9a-f]{64}", self.serial_sha256) is None or
                not _uuid(self.source_session_id)):
            raise CameraError("invalid_camera_binding")


@dataclass(frozen=True)
class CameraSourceObservation:
    """A trusted owner's observation, not a camera/client-supplied assertion.

    Sequence increases only after a new source-identity check. An identical
    observation may be returned repeatedly; doing so cannot refresh its age.
    """
    binding: CameraBinding
    sequence: int
    observed_monotonic: float


@dataclass(frozen=True)
class _DecodedFrame:
    binding: CameraBinding
    epoch: str
    sequence: int
    received_monotonic: float
    width: int
    height: int
    jpeg: bytes


@dataclass(frozen=True)
class CameraFrame:
    session_id: str
    printer_id: str
    sequence: int
    age_ms: int
    jpeg: bytes
    width: int
    height: int


@dataclass(frozen=True)
class CameraSDP:
    address: str
    port: int
    payload: int
    codec: str
    canonical: bytes

    @staticmethod
    def parse(data: bytes) -> "CameraSDP":
        # This is a narrow RTP/UDP descriptor, deliberately not RTSP, HLS,
        # arbitrary FFmpeg input, a source of credentials, or a command script.
        if (not isinstance(data, bytes) or not 1 <= len(data) <= 16384 or
                any(c not in (10, 13) and not 32 <= c <= 126 for c in data)):
            raise CameraError("invalid_camera_sdp")
        lines = data.decode("ascii").splitlines()
        while lines and lines[-1] == "":
            lines.pop()
        if not lines or lines[0] != "v=0" or len(lines) > 40 or any(not x or len(x) > 4096 for x in lines):
            raise CameraError("invalid_camera_sdp")
        seen = set(); address = family = media = codec = fmtp = framerate = None
        for line in lines:
            kind, separator, value = line.partition("=")
            if not separator or len(kind) != 1:
                raise CameraError("invalid_camera_sdp")
            if kind in "vostcm":
                if kind in seen:
                    raise CameraError("invalid_camera_sdp")
                seen.add(kind)
            if kind == "v" and value == "0":
                pass
            elif kind == "o":
                if not re.fullmatch(r"[-A-Za-z0-9_]{1,64} [0-9]{1,20} [0-9]{1,20} IN IP[46] [0-9a-fA-F:.]{1,45}", value):
                    raise CameraError("invalid_camera_sdp")
            elif kind == "s" and 1 <= len(value) <= 256:
                pass  # Do not pass informational text to the decoder.
            elif kind == "t" and value == "0 0":
                pass
            elif kind == "c":
                match = re.fullmatch(r"IN (IP[46]) ([0-9a-fA-F:.]+)", value)
                try:
                    ip = ipaddress.ip_address(match[2]) if match else None
                except ValueError:
                    ip = None
                if ip is None or not ip.is_loopback or (ip.version == 4) != (match[1] == "IP4"):
                    raise CameraError("camera_sdp_not_loopback")
                family, address = match[1], str(ip)
            elif kind == "m":
                match = re.fullmatch(r"video ([0-9]{1,5}) RTP/AVP ([0-9]{1,3})", value)
                if not match or not 1024 <= int(match[1]) <= 65534 or not 96 <= int(match[2]) <= 127:
                    raise CameraError("unsupported_camera_media")
                media = int(match[1]), int(match[2])
            elif kind == "b" and re.fullmatch(r"(?:AS|TIAS):[0-9]{1,9}", value):
                pass
            elif kind == "a" and value in ("recvonly", "sendonly", "type:broadcast"):
                pass
            elif kind == "a" and re.fullmatch(r"tool:[A-Za-z0-9 ._-]{1,128}", value):
                pass
            elif kind == "a" and re.fullmatch(r"framerate:[0-9]{1,3}(?:\.[0-9]{1,3})?", value):
                if framerate is not None or not 0 < float(value.split(":", 1)[1]) <= 120:
                    raise CameraError("invalid_camera_sdp")
                framerate = value.split(":", 1)[1]
            elif kind == "a" and value.startswith("rtpmap:"):
                match = re.fullmatch(r"rtpmap:([0-9]{1,3}) (H264|H265)/90000", value)
                if codec is not None or not match:
                    raise CameraError("unsupported_camera_codec")
                codec = int(match[1]), match[2]
            elif kind == "a" and value.startswith("fmtp:"):
                match = re.fullmatch(r"fmtp:([0-9]{1,3}) (.+)", value)
                if fmtp is not None or not match:
                    raise CameraError("invalid_camera_fmtp")
                params = {}
                for item in match[2].split(";"):
                    key, equals, val = item.strip().partition("=")
                    if not equals or key in params:
                        raise CameraError("invalid_camera_fmtp")
                    if key == "packetization-mode" and val in ("0", "1"):
                        pass
                    elif key == "profile-level-id" and re.fullmatch(r"[0-9a-fA-F]{6}", val):
                        pass
                    elif key in ("sprop-parameter-sets", "sprop-vps", "sprop-sps", "sprop-pps"):
                        values = val.split(",")
                        if not 1 <= len(values) <= 3:
                            raise CameraError("invalid_camera_fmtp")
                        for encoded in values:
                            try:
                                raw = base64.b64decode(encoded, validate=True)
                            except (ValueError, TypeError):
                                raise CameraError("invalid_camera_fmtp") from None
                            if not 1 <= len(raw) <= 2048:
                                raise CameraError("invalid_camera_fmtp")
                    else:
                        raise CameraError("invalid_camera_fmtp")
                    params[key] = val
                fmtp = int(match[1]), params
            else:
                raise CameraError("unsupported_camera_sdp")
        if not set("vostcm") <= seen or media is None or codec is None or codec[0] != media[1]:
            raise CameraError("invalid_camera_sdp")
        if fmtp:
            allowed = {"packetization-mode", "profile-level-id", "sprop-parameter-sets"} if codec[1] == "H264" else {"sprop-vps", "sprop-sps", "sprop-pps"}
            if fmtp[0] != media[1] or not set(fmtp[1]) <= allowed:
                raise CameraError("invalid_camera_fmtp")
        safe = ["v=0", f"o=- 0 0 IN {family} {address}", "s=Studio camera", f"c=IN {family} {address}",
                "t=0 0", f"m=video {media[0]} RTP/AVP {media[1]}", f"a=rtpmap:{media[1]} {codec[1]}/90000"]
        if fmtp:
            safe.append(f"a=fmtp:{media[1]} " + ";".join(k + "=" + v for k, v in sorted(fmtp[1].items())))
        if framerate is not None:
            safe.append("a=framerate:" + framerate)
        return CameraSDP(address, media[0], media[1], codec[1], ("\r\n".join(safe) + "\r\n").encode("ascii"))


@dataclass(frozen=True)
class ApprovedCameraSDP:
    path: Path
    sha256: str

    def load(self) -> CameraSDP:
        if (not isinstance(self.path, Path) or not self.path.is_absolute() or
                not isinstance(self.sha256, str) or re.fullmatch(r"[0-9a-f]{64}", self.sha256) is None):
            raise CameraError("camera_descriptor_unapproved")
        try:
            descriptor = os.open(self.path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            with os.fdopen(descriptor, "rb") as stream:
                info = os.fstat(stream.fileno())
                if not stat.S_ISREG(info.st_mode) or not 1 <= info.st_size <= 16384:
                    raise CameraError("invalid_camera_descriptor")
                data = stream.read(16385)
        except OSError:
            raise CameraError("camera_descriptor_unavailable") from None
        if hashlib.sha256(data).hexdigest() != self.sha256:
            raise CameraError("camera_descriptor_changed")
        return CameraSDP.parse(data)


def _jpeg_end(data, max_pixels):
    """Bounded JPEG framing/marker validation; the actual decoder is FFmpeg.

    This validates dimensions, segment boundaries, scan framing and required
    coding tables. It does not claim a second independent entropy decode.
    """
    if len(data) < 2:
        return None
    if data[:2] != b"\xff\xd8":
        raise CameraError("malformed_camera_frame")
    pos = 2; width = height = None; scan = dqt = dht = False
    while pos < len(data):
        if data[pos] != 255:
            raise CameraError("malformed_camera_frame")
        while pos < len(data) and data[pos] == 255:
            pos += 1
        if pos == len(data):
            return None
        marker = data[pos]; pos += 1
        if marker == 0xD9:
            if width is None or not scan or not dqt or not dht:
                raise CameraError("malformed_camera_frame")
            return pos, width, height
        if marker in (0, 0xD8) or 0xD0 <= marker <= 0xD7 or marker == 1:
            raise CameraError("malformed_camera_frame")
        if len(data) - pos < 2:
            return None
        length = int.from_bytes(data[pos:pos+2], "big")
        if length < 2:
            raise CameraError("malformed_camera_frame")
        if pos + length > len(data):
            return None
        segment = data[pos+2:pos+length]; pos += length
        if marker in (0xC0, 0xC2):
            if width is not None or len(segment) < 6 or segment[0] != 8:
                raise CameraError("malformed_camera_frame")
            height = int.from_bytes(segment[1:3], "big"); width = int.from_bytes(segment[3:5], "big")
            components = segment[5]
            if (not 1 <= width <= 4096 or not 1 <= height <= 4096 or width * height > max_pixels or
                    components not in (1, 3) or len(segment) != 6 + components * 3):
                raise CameraError("camera_frame_dimensions")
        elif marker == 0xDB:
            q = 0
            while q < len(segment):
                precision = segment[q] >> 4
                if precision not in (0, 1) or segment[q] & 15 > 3:
                    raise CameraError("malformed_camera_frame")
                q += 1 + 64 * (precision + 1)
            if q != len(segment) or not q:
                raise CameraError("malformed_camera_frame")
            dqt = True
        elif marker == 0xC4:
            q = 0
            while q < len(segment):
                if len(segment) - q < 17 or segment[q] >> 4 > 1 or segment[q] & 15 > 3:
                    raise CameraError("malformed_camera_frame")
                counts = segment[q+1:q+17]; total = sum(counts)
                if total > 256:
                    raise CameraError("malformed_camera_frame")
                q += 17 + total
            if q != len(segment) or not q:
                raise CameraError("malformed_camera_frame")
            dht = True
        elif marker == 0xDA:
            if (width is None or not segment or segment[0] not in (1, 3) or
                    len(segment) != 4 + 2 * segment[0]):
                raise CameraError("malformed_camera_frame")
            scan = True
            while True:
                found = data.find(b"\xff", pos)
                if found < 0 or found + 1 >= len(data):
                    return None
                next_marker = data[found+1]
                if next_marker == 0 or 0xD0 <= next_marker <= 0xD7:
                    pos = found + 2
                elif next_marker == 255:
                    pos = found + 1
                else:
                    pos = found
                    break
        elif not (0xE0 <= marker <= 0xEF or marker in (0xFE, 0xDD)):
            raise CameraError("unsupported_camera_jpeg")
    return None


class JPEGFrames:
    def __init__(self, maximum_bytes=524288, maximum_pixels=1920*1080):
        self.maximum_bytes = maximum_bytes; self.maximum_pixels = maximum_pixels
        self.buffer = bytearray()

    def feed(self, chunk):
        if not isinstance(chunk, bytes) or len(chunk) > 65536:
            raise CameraError("camera_output_limit")
        self.buffer.extend(chunk)
        frames = []
        while self.buffer:
            result = _jpeg_end(self.buffer, self.maximum_pixels)
            if result is None:
                if len(self.buffer) > self.maximum_bytes:
                    raise CameraError("camera_output_limit")
                break
            end, width, height = result
            if end > self.maximum_bytes:
                raise CameraError("camera_output_limit")
            frames.append((bytes(self.buffer[:end]), width, height))
            del self.buffer[:end]
        return frames


class CameraProvider:
    """One opt-in decoder, bounded subscriber leases, no automatic restart.

    subscribe() -> session dictionary; latest(id) -> CameraFrame;
    status(id) -> safe JSON-compatible metadata. The configured binding never
    comes from an HTTP caller. At most two independent viewer leases share the
    decoder; releasing one lease never stops the other viewer.
    release(id) on view exit/background; stop() at server shutdown.
    The injected observation callback must be fast, non-mutating and trusted.
    """
    def __init__(self, *, binding: CameraBinding, descriptor: ApprovedCameraSDP, ffmpeg_path: Path,
                 observe_source: Callable[[], CameraSourceObservation | None],
                 process_factory=subprocess.Popen, monotonic=time.monotonic,
                 source_age=15.0, frame_age=2.5, first_frame_timeout=10.0,
                 subscriber_timeout=15.0, session_timeout=600.0):
        if not isinstance(binding, CameraBinding):
            raise CameraError("invalid_camera_binding")
        self.configured_binding = binding
        for value in (source_age, frame_age, first_frame_timeout, subscriber_timeout, session_timeout):
            if not _number(value) or not 0 < value <= 3600:
                raise CameraError("invalid_camera_budget")
        if not isinstance(ffmpeg_path, Path) or not ffmpeg_path.is_absolute():
            raise CameraError("camera_tool_unapproved")
        try:
            executable = ffmpeg_path.resolve(strict=True)
            if not executable.is_file() or not os.access(executable, os.X_OK):
                raise CameraError("camera_tool_unapproved")
        except OSError:
            raise CameraError("camera_tool_unapproved") from None
        self.descriptor = descriptor; self.executable = executable
        self.observe_source = observe_source; self.process_factory = process_factory; self.clock = monotonic
        self.source_age = source_age; self.frame_age = frame_age; self.first_timeout = first_frame_timeout
        self.subscriber_timeout = subscriber_timeout; self.session_timeout = session_timeout
        self.lock = threading.RLock(); self.process = None; self.directory = None
        self.binding = None; self.epoch = None; self.frame = None; self.observation = None
        self.subscribers = {}; self.started = 0.; self.sequence = 0; self.reason = "not_started"
        self.cancelled = None; self.reader = None; self.watcher = None
        self.retired = None

    @property
    def printer_id(self):
        return self.configured_binding.printer_id

    def _observe(self, binding, now):
        try:
            item = self.observe_source()
        except Exception:
            raise CameraError("camera_source_unavailable") from None
        if isinstance(item, CameraSourceObservation) and item.binding != binding:
            raise CameraError("camera_source_changed")
        if (not isinstance(item, CameraSourceObservation) or
                type(item.sequence) is not int or item.sequence < 1 or
                not _number(item.observed_monotonic) or not 0 <= now-item.observed_monotonic <= self.source_age):
            raise CameraError("camera_source_unavailable")
        old = self.observation
        if old and (item.sequence < old.sequence or item.observed_monotonic < old.observed_monotonic or
                    (item.sequence == old.sequence and item != old) or
                    (item.sequence > old.sequence and item.observed_monotonic <= old.observed_monotonic)):
            raise CameraError("camera_source_reordered")
        self.observation = item

    def subscribe(self):
        binding = self.configured_binding
        with self.lock:
            now = self.clock()
            if not _number(now):
                raise CameraError("camera_unavailable")
            if self.retired is not None:
                process, directory = self.retired
                if process.poll() is None:
                    raise CameraError("camera_unavailable")
                shutil.rmtree(directory, ignore_errors=True); self.retired = None
            if self.process is not None:
                self._check(now)
                if self.process is not None:
                    if len(self.subscribers) >= 2:
                        raise CameraError("camera_viewer_limit")
                    subscription = str(uuid.uuid4())
                    self.subscribers[subscription] = now
                    return {"session_id": subscription, "printer_id": binding.printer_id, "state": self.reason}
            if self.process is None:
                self.observation = None
                try:
                    self._observe(binding, now)
                    sdp = self.descriptor.load()
                except CameraError as error:
                    self.reason = str(error)
                    raise CameraError("camera_source_changed" if str(error) == "camera_source_changed" else "camera_unavailable") from None
                try:
                    directory = Path(tempfile.mkdtemp(prefix="studio-camera-"))
                except OSError:
                    self.reason = "camera_start_failed"
                    raise CameraError("camera_unavailable") from None
                process = None
                try:
                    path = directory / "approved.sdp"
                    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as output:
                        output.write(sdp.canonical)
                    argv = [str(self.executable), "-nostdin", "-hide_banner", "-loglevel", "error",
                            "-protocol_whitelist", "file,udp,rtp", "-max_alloc", "33554432",
                            "-threads", "1", "-filter_threads", "1", "-use_wallclock_as_timestamps", "1",
                            "-analyzeduration", "100000", "-probesize", "65536",
                            "-i", str(path), "-map", "0:v:0", "-an", "-sn", "-dn", "-map_metadata", "-1",
                            "-vf", "fps=5,scale=1280:720:force_original_aspect_ratio=decrease",
                            "-c:v", "mjpeg", "-threads", "1", "-q:v", "5", "-f", "image2pipe", "pipe:1"]
                    process = self.process_factory(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                        stderr=subprocess.DEVNULL, shell=False, close_fds=True, start_new_session=True,
                        bufsize=0, cwd=str(directory), env={"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"})
                    if process.stdout is None:
                        raise CameraError("camera_process_failed")
                except Exception:
                    if process is not None:
                        try:
                            process.kill(); process.wait(timeout=.5)
                        except (OSError, subprocess.TimeoutExpired):
                            self.retired = (process, directory)
                    if self.retired is None:
                        shutil.rmtree(directory, ignore_errors=True)
                    self.reason = "camera_start_failed"
                    raise CameraError("camera_unavailable") from None
                self.process = process; self.directory = directory; self.binding = binding
                self.epoch = str(uuid.uuid4()); self.started = now; self.sequence = 0; self.frame = None
                self.reason = "awaiting_frame"; self.cancelled = threading.Event()
                self.reader = threading.Thread(target=self._read, args=(process, self.epoch, self.cancelled), daemon=True)
                self.watcher = threading.Thread(target=self._watch, args=(self.epoch, self.cancelled), daemon=True)
                try:
                    self.reader.start(); self.watcher.start()
                except RuntimeError:
                    self._stop("camera_start_failed")
                    raise CameraError("camera_unavailable") from None
            subscription = str(uuid.uuid4()); self.subscribers[subscription] = now
            return {"session_id": subscription, "printer_id": binding.printer_id, "state": self.reason}

    def _check(self, now):
        if self.process is None:
            return
        try:
            if not _number(now) or now < self.started:
                raise CameraError("camera_clock_invalid")
            self._observe(self.binding, now)
            self.subscribers = {key: value for key, value in self.subscribers.items()
                                if 0 <= now-value <= self.subscriber_timeout}
            if not self.subscribers:
                raise CameraError("camera_no_subscribers")
            if self.process.poll() is not None:
                raise CameraError("camera_process_exited")
            if now-self.started > self.session_timeout:
                raise CameraError("camera_session_expired")
            if self.frame is None and now-self.started > self.first_timeout:
                raise CameraError("camera_first_frame_timeout")
            if self.frame is not None and not 0 <= now-self.frame.received_monotonic <= self.frame_age:
                raise CameraError("camera_frame_stale")
        except CameraError as error:
            self._stop(str(error))

    def _read(self, process, epoch, cancelled):
        parser = JPEGFrames()
        try:
            while not cancelled.is_set():
                chunk = process.stdout.read(65536)
                if not chunk:
                    raise CameraError("camera_process_exited")
                for jpeg, width, height in parser.feed(chunk):
                    with self.lock:
                        if process is not self.process or epoch != self.epoch or cancelled.is_set():
                            return
                        now = self.clock(); self._check(now)
                        if self.process is None:
                            return
                        self.sequence += 1
                        self.frame = _DecodedFrame(self.binding, epoch, self.sequence, now, width, height, jpeg)
                        self.reason = "available"
        except Exception as error:
            with self.lock:
                if process is self.process and epoch == self.epoch:
                    self._stop(str(error) if isinstance(error, CameraError) else "camera_process_failed")

    def _watch(self, epoch, cancelled):
        while not cancelled.wait(.1):
            with self.lock:
                if epoch != self.epoch:
                    return
                self._check(self.clock())

    def latest(self, subscription: str):
        if not _uuid(subscription):
            raise CameraError("camera_session_expired")
        with self.lock:
            now = self.clock(); was_current = subscription in self.subscribers
            self._check(now)
            if subscription not in self.subscribers or self.process is None:
                if was_current and self.reason == "camera_source_changed":
                    raise CameraError("camera_source_changed")
                raise CameraError("camera_session_expired")
            self.subscribers[subscription] = now
            if self.frame is None:
                raise CameraError("camera_not_ready")
            frame = self.frame
            return CameraFrame(subscription, frame.binding.printer_id, frame.sequence,
                int(max(0, now-frame.received_monotonic)*1000), frame.jpeg, frame.width, frame.height)

    def status(self, subscription=None):
        with self.lock:
            now = self.clock(); self._check(now)
            valid_session = subscription is None or (_uuid(subscription) and subscription in self.subscribers)
            available = valid_session and self.process is not None and self.frame is not None
            return {"configured": True, "available": available, "state": self.reason if valid_session else "camera_subscription_expired",
                    "epoch": self.epoch, "sequence": self.frame.sequence if available else None,
                    "frame_age_seconds": round(now-self.frame.received_monotonic, 3) if available else None,
                    "width": self.frame.width if available else None, "height": self.frame.height if available else None,
                    "source": "bambu_studio_go_live", "target_fps": 5,
                    "printer_id": self.binding.printer_id if self.binding else None,
                    "serial_sha256": self.binding.serial_sha256 if self.binding else None,
                    "source_session_id": self.binding.source_session_id if self.binding else None}

    def release(self, subscription):
        if not _uuid(subscription):
            return False
        with self.lock:
            existed = subscription in self.subscribers
            self.subscribers.pop(subscription, None)
            if existed and not self.subscribers:
                self._stop("stopped")
            return existed

    def close(self):
        self.stop()

    def stop(self):
        with self.lock:
            self._stop("stopped")
            if self.retired is not None and self.retired[0].poll() is not None:
                shutil.rmtree(self.retired[1], ignore_errors=True)
                self.retired = None

    def _stop(self, reason):
        process, directory = self.process, self.directory
        self.process = None; self.directory = None; self.frame = None; self.subscribers.clear()
        self.observation = None; self.reason = reason
        if self.cancelled:
            self.cancelled.set()
        if process is not None:
            try:
                process.terminate()
                try:
                    process.wait(timeout=.5)
                except subprocess.TimeoutExpired:
                    process.kill(); process.wait(timeout=.5)
            except (OSError, subprocess.TimeoutExpired):
                # Do not spawn another decoder while an old one remains alive.
                # Retain its private descriptor until it has actually exited.
                self.retired = (process, directory)
                self.reason = "camera_cleanup_pending"
                return
            finally:
                try:
                    process.stdout.close()
                except (OSError, AttributeError):
                    pass
        if directory:
            shutil.rmtree(directory, ignore_errors=True)
