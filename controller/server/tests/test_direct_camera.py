"""Offline direct-camera contracts: fake helper, anonymous pipes, synthetic JPEG.

No executable is run, no Keychain item is read, and no network socket is opened.
JPEG bytes exercise the existing structural validator, not an entropy decoder.
"""
from dataclasses import replace
import hashlib
import io
import json
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import unittest
import uuid

from controller.server.camera import CameraBinding, CameraError
from controller.server.direct_camera import (
    DirectCameraFrameDecoder, DirectCameraProvider, DirectCameraSource,
    HELPER_ERROR_CODES, MAX_BODY, MAX_JPEG,
)


SERIAL = "SYNTHETIC1234"
SERIAL_HASH = hashlib.sha256(SERIAL.encode()).hexdigest()


def jpeg(width=640, height=360):
    def segment(marker, payload):
        return b"\xff" + bytes([marker]) + struct.pack(">H", len(payload) + 2) + payload
    return (b"\xff\xd8" + segment(0xdb, b"\0" + bytes([1]) * 64) +
        segment(0xc0, b"\x08" + struct.pack(">HH", height, width) + b"\x03\x01\x11\0\x02\x11\0\x03\x11\0") +
        segment(0xc4, b"\0\x01" + bytes(15) + b"\0") +
        segment(0xda, b"\x03\x01\0\x02\0\x03\0\0\x3f\0") + b"\0\xff\xd9")


def wire(binding, *, sequence=1, stamp=1000.0, kind="frame", pixels=None, updates=None, metadata=None):
    value = {"schema_version": 1, "kind": kind, "session_id": binding.source_session_id,
             "serial_sha256": binding.serial_sha256, "sequence": sequence, "received_monotonic": stamp}
    if kind == "error":
        value["code"] = "authentication_rejected"
    value.update(updates or {})
    metadata = metadata if metadata is not None else json.dumps(value, separators=(",", ":")).encode()
    payload = (jpeg() if kind == "frame" else b"") if pixels is None else pixels
    body = struct.pack(">I", len(metadata)) + metadata + payload
    return struct.pack(">I", len(body)) + body


class Clock:
    def __init__(self, value): self.value = float(value)
    def __call__(self): return self.value


class FakeThread:
    def __init__(self, **kwargs): self.started = False; self.kwargs = kwargs
    def start(self): self.started = True


class FakeProcess:
    def __init__(self, media_fd):
        self.media_fd = os.dup(media_fd)
        self.stdin = io.BytesIO()
        self.returncode = None
        self.terminated = self.killed = 0
        self.stuck = False
    def poll(self): return self.returncode
    def close_writer(self):
        if self.media_fd is not None:
            os.close(self.media_fd); self.media_fd = None
    def terminate(self):
        self.terminated += 1
        if not self.stuck:
            self.returncode = -15; self.close_writer()
    def kill(self):
        self.killed += 1
        if not self.stuck:
            self.returncode = -9; self.close_writer()
    def wait(self, timeout):
        if self.returncode is None:
            raise subprocess.TimeoutExpired("synthetic-camera", timeout)
        return self.returncode


class DirectCameraDecoderTests(unittest.TestCase):
    def setUp(self):
        self.clock, self.host = Clock(100), Clock(1000)
        self.binding = CameraBinding("synthetic-printer", SERIAL_HASH, str(uuid.uuid4()))
        self.decoder = self.make()
    def make(self):
        return DirectCameraFrameDecoder(self.binding, monotonic=self.clock, host_uptime=self.host)
    def assert_code(self, code, call):
        with self.assertRaises(CameraError) as raised:
            call()
        self.assertEqual(raised.exception.code, code)

    def test_fragmented_wire_keeps_original_age_and_dimensions(self):
        data = wire(self.binding, stamp=999.25)
        events = []
        for byte in data:
            events.extend(self.decoder.feed(bytes([byte])))
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0].received_monotonic, 99.25)
        self.assertEqual((events[0].width, events[0].height), (640, 360))
        self.assertEqual(events[0].jpeg, jpeg())

    def test_several_buffered_frames_preserve_capture_age_without_retimestamp(self):
        events = self.decoder.feed(wire(self.binding, stamp=998) + wire(self.binding, sequence=2, stamp=999))
        self.assertEqual([event.received_monotonic for event in events], [98, 99])
        self.assertEqual([event.sequence for event in events], [1, 2])

    def test_stale_future_and_nonfinite_timestamps_retire_decoder(self):
        for stamp in (997.49, 1000.01, -1, float("nan"), True):
            with self.subTest(stamp=stamp):
                decoder = self.make()
                with self.assertRaises(CameraError): decoder.feed(wire(self.binding, stamp=stamp))
                self.assertTrue(decoder.closed)
                self.assert_code("camera_stream_retired", lambda: decoder.feed(wire(self.binding)))

    def test_identity_sequence_and_exact_metadata_are_required(self):
        for update in ({"session_id": str(uuid.uuid4())}, {"serial_sha256": "0" * 64},
                       {"sequence": 0}, {"sequence": True}, {"sequence": 2**64},
                       {"schema_version": True}, {"kind": "other"}, {"extra": 1}):
            with self.subTest(update=update):
                decoder = self.make()
                with self.assertRaises(CameraError): decoder.feed(wire(self.binding, updates=update))
                self.assertTrue(decoder.closed)
        metadata = json.dumps({"schema_version": 1}).encode()[:-1] + b',"schema_version":1}'
        self.assert_code("camera_stream_invalid", lambda: self.make().feed(wire(self.binding, metadata=metadata)))

    def test_frame_replay_and_subsecond_cadence_are_rejected(self):
        self.decoder.feed(wire(self.binding, stamp=999))
        self.assert_code("camera_frame_replayed", lambda: self.decoder.feed(wire(self.binding, stamp=1000)))
        decoder = self.make(); decoder.feed(wire(self.binding, stamp=999))
        self.assert_code("camera_frame_cadence", lambda: decoder.feed(wire(self.binding, sequence=2, stamp=999.9)))

    def test_jpeg_size_dimensions_structure_and_trailing_bytes_are_bounded(self):
        for pixels in (b"", b"not jpeg", jpeg()[:-1], jpeg() + b"trailing", jpeg(641, 100),
                       jpeg(100, 361), jpeg(1920, 1080), b"\xff\xd8" + bytes(MAX_JPEG)):
            with self.subTest(size=len(pixels)):
                decoder = self.make()
                # Match the real transport's maximum chunk size.
                data = wire(self.binding, pixels=pixels)
                with self.assertRaises(CameraError):
                    for offset in range(0, len(data), 65536): decoder.feed(data[offset:offset + 65536])
                self.assertTrue(decoder.closed)

    def test_length_limits_and_truncation_fail_closed(self):
        for length in (0, 4, MAX_BODY + 1):
            self.assert_code("camera_output_limit", lambda length=length: self.make().feed(struct.pack(">I", length)))
        self.decoder.feed(wire(self.binding)[:-1])
        self.assert_code("camera_stream_truncated", self.decoder.finish)
        self.assertTrue(self.decoder.closed)

    def test_allowlisted_terminal_has_no_pixels_and_rejects_further_bytes(self):
        for kind in ("error", "closed"):
            decoder = self.make()
            event, = decoder.feed(wire(self.binding, kind=kind, sequence=0))
            self.assertEqual(event.kind, kind); self.assertTrue(decoder.closed)
        for value in ("raw exception with secrets", 1, None):
            self.assert_code("camera_stream_invalid", lambda value=value:
                self.make().feed(wire(self.binding, kind="error", updates={"code": value})))
        self.assertIn("authentication_rejected", HELPER_ERROR_CODES)
        self.assert_code("camera_stream_invalid", lambda:
            self.make().feed(wire(self.binding, kind="closed", pixels=jpeg())))
        self.assert_code("camera_stream_after_terminal", lambda:
            self.make().feed(wire(self.binding, kind="closed") + wire(self.binding, sequence=2)))

    def test_host_clock_origin_is_normalized_and_clock_drift_rejected(self):
        event, = self.decoder.feed(wire(self.binding, stamp=1000))
        self.assertEqual(event.received_monotonic, 100)
        self.clock.value += 1; self.host.value += 2
        self.assert_code("camera_clock_invalid", lambda: self.decoder.feed(wire(self.binding, sequence=2, stamp=1002)))


class DirectCameraProviderTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name).resolve()   # macOS temp folders sit behind a /var symlink
        self.executable = self.root / "synthetic-helper"
        self.executable.write_bytes(b"fixture never executed\n"); self.executable.chmod(0o700)
        self.digest = hashlib.sha256(self.executable.read_bytes()).hexdigest()
        self.clock, self.host = Clock(100), Clock(1000)
        self.binding = CameraBinding("synthetic-printer", SERIAL_HASH, str(uuid.uuid4()))
        self.source = DirectCameraSource(self.binding, "192.168.1.20", SERIAL,
            "rtsps://192.168.1.20:322/streaming/live/1", 1, self.clock())
        self.processes, self.calls, self.providers, self.threads = [], [], [], []
    def tearDown(self):
        for process in self.processes:
            process.stuck = False; process.terminate()
        for provider in self.providers: provider.close()
        for process in self.processes: process.close_writer()
        self.temporary.cleanup()
    def factory(self, argv, **kwargs):
        configuration = json.loads(os.read(int(argv[2]), 4096))
        self.calls.append((argv, kwargs, configuration))
        process = FakeProcess(int(argv[4])); self.processes.append(process)
        return process
    def thread(self, **kwargs):
        thread = FakeThread(**kwargs); self.threads.append(thread); return thread
    def make(self, **kwargs):
        provider = DirectCameraProvider(binding=self.binding, executable=self.executable,
            executable_sha256=self.digest, observe_source=lambda: self.source, process_factory=self.factory,
            monotonic=self.clock, host_uptime=self.host, thread_factory=self.thread, **kwargs)
        self.providers.append(provider); return provider
    def assert_code(self, code, call):
        with self.assertRaises(CameraError) as raised: call()
        self.assertEqual(raised.exception.code, code)
    def advance(self, seconds=1, *, refresh=True):
        self.clock.value += seconds; self.host.value += seconds
        if refresh and self.source is not None:
            self.source = replace(self.source, sequence=self.source.sequence + 1, observed_monotonic=self.clock())
    def emit(self, provider, **kwargs):
        provider._consume(provider.process, provider.epoch,
            wire(self.binding, stamp=self.host(), **kwargs))

    def test_idle_construction_status_and_invalid_source_never_launch(self):
        provider = self.make()
        self.assertFalse(provider.status()["available"])
        self.assertEqual(self.calls, []); self.assertEqual(self.threads, [])
        self.source = None
        self.assert_code("camera_source_unavailable", provider.subscribe)
        self.assertEqual(self.calls, [])

    def test_one_source_two_independent_leases_private_fd_configuration(self):
        provider = self.make(); first = provider.subscribe(); second = provider.subscribe()
        self.assertNotEqual(first["session_id"], second["session_id"])
        self.assertEqual(len(self.calls), 1)
        self.assert_code("camera_viewer_limit", provider.subscribe)
        argv, kwargs, configuration = self.calls[0]
        self.assertEqual(argv[1::2], ["--camera-config-fd", "--camera-fd"])
        self.assertEqual(configuration, {"schema_version": 1, "host": self.source.host,
            "serial": SERIAL, "camera_url": self.source.camera_url,
            "source_session_id": self.binding.source_session_id})
        self.assertEqual(kwargs["pass_fds"], (int(argv[2]), int(argv[4])))
        self.assertFalse(kwargs["shell"]); self.assertTrue(kwargs["close_fds"])
        self.assertTrue(kwargs["start_new_session"])
        self.assertEqual(kwargs["stdin"], subprocess.PIPE)
        for key in ("stdout", "stderr"): self.assertEqual(kwargs[key], subprocess.DEVNULL)
        self.assertTrue(set(kwargs["env"]) <= {"HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "PATH"})
        self.assertNotIn(SERIAL, " ".join(argv))
        self.assertEqual(sorted(path.name for path in self.root.iterdir()), ["synthetic-helper"])
        self.assertTrue(all(thread.started for thread in self.threads))
        self.emit(provider)
        self.assertEqual(provider.latest(first["session_id"]).jpeg, jpeg())
        self.assertTrue(provider.release(first["session_id"]))
        self.assertEqual(self.processes[0].terminated, 0)
        self.assertEqual(provider.latest(second["session_id"]).sequence, 1)
        self.assertTrue(provider.release(second["session_id"]))
        self.assertEqual(self.processes[0].terminated, 1)
        self.assertTrue(self.processes[0].stdin.closed)
        self.assertIsNone(provider.frame)

    def test_buffered_frame_does_not_receive_new_age_at_python_read(self):
        provider = self.make(); session = provider.subscribe()["session_id"]
        provider._consume(provider.process, provider.epoch, wire(self.binding, stamp=999))
        self.assertEqual(provider.latest(session).age_ms, 1000)
        self.advance(1.6)
        self.assert_code("camera_session_expired", lambda: provider.latest(session))
        self.assertEqual(provider.reason, "camera_frame_stale"); self.assertIsNone(provider.frame)

    def test_source_identity_age_types_and_reordering_fail_before_launch(self):
        original = self.source
        bad = [None, replace(original, serial="OTHERPRINTER1"), replace(original, host="127.0.0.1"),
            replace(original, camera_url="rtsps://other.invalid/live"),
            replace(original, camera_url="rtsps://192.168.1.20:323/live"),
            replace(original, camera_url="rtsps://user:code@192.168.1.20/live"),
            replace(original, observed_monotonic=84.9), replace(original, observed_monotonic=100.1),
            replace(original, sequence=True), replace(original, binding=CameraBinding("other", SERIAL_HASH, str(uuid.uuid4())))]
        for source in bad:
            self.source = source; provider = self.make()
            with self.subTest(source=source):
                with self.assertRaises(CameraError): provider.subscribe()
                self.assertEqual(self.calls, [])

    def test_changed_source_or_disconnect_retires_current_viewers(self):
        for change in ("url", "epoch", "disconnect", "retimestamp"):
            self.source = DirectCameraSource(self.binding, "192.168.1.20", SERIAL,
                "rtsps://192.168.1.20/live", 1, self.clock())
            provider = self.make(); session = provider.subscribe()["session_id"]
            if change == "url": self.source = replace(self.source, camera_url=self.source.camera_url + "/other")
            elif change == "epoch": self.source = replace(self.source,
                binding=CameraBinding(self.binding.printer_id, SERIAL_HASH, str(uuid.uuid4())))
            elif change == "disconnect": self.source = None
            else: self.source = replace(self.source, observed_monotonic=self.clock() - .1)
            provider.status()
            self.assertIsNone(provider.process); self.assertIsNone(provider.frame)
            self.assert_code("camera_session_expired", lambda: provider.latest(session))
            self.assertEqual(len(self.calls), len(self.processes))

    def test_status_does_not_renew_lease_and_idle_watchdog_needs_no_get(self):
        provider = self.make(); session = provider.subscribe()["session_id"]
        self.advance(10); provider.status(session)
        self.advance(5.01); provider._check(self.clock())
        self.assertEqual(provider.reason, "camera_no_subscribers")
        self.assertIsNone(provider.process); self.assertEqual(self.processes[0].terminated, 1)

    def test_only_get_renews_its_own_lease_while_other_viewer_expires(self):
        provider = self.make(); first = provider.subscribe()["session_id"]; second = provider.subscribe()["session_id"]
        self.emit(provider)
        provider.latest(first)
        for sequence in range(2, 18):
            self.advance(); self.emit(provider, sequence=sequence); provider.latest(first)
        self.assertIn(first, provider.subscribers); self.assertNotIn(second, provider.subscribers)
        self.assertEqual(len(self.calls), 1)

    def test_first_frame_and_total_session_deadlines(self):
        provider = self.make(first_frame_timeout=2); provider.subscribe()
        self.advance(2.01); provider.status()
        self.assertEqual(provider.reason, "camera_first_frame_timeout")
        provider = self.make(session_timeout=2); provider.subscribe(); self.emit(provider)
        self.advance(2.01); provider.status()
        self.assertEqual(provider.reason, "camera_session_expired")

    def test_terminal_failure_has_no_automatic_restart_but_explicit_play_can_retry(self):
        provider = self.make(); old_session = provider.subscribe()["session_id"]
        old_process, old_epoch = provider.process, provider.epoch
        self.emit(provider, kind="error", sequence=0)
        self.assertEqual(provider.reason, "camera_authentication_rejected")
        self.assertIsNone(provider.process)
        self.assert_code("camera_session_expired", lambda: provider.latest(old_session))
        provider.status(); self.assertEqual(len(self.calls), 1)
        new_session = provider.subscribe()["session_id"]
        self.assertNotEqual(old_session, new_session); self.assertEqual(len(self.calls), 2)
        provider._consume(old_process, old_epoch, wire(self.binding))
        self.assertIsNone(provider.frame)
        self.emit(provider); self.assertEqual(provider.latest(new_session).sequence, 1)

    def test_active_source_failure_does_not_restart_inside_same_subscribe(self):
        provider = self.make(); provider.subscribe()
        self.source = None
        self.assert_code("camera_source_unavailable", provider.subscribe)
        self.assertEqual(len(self.calls), 1); self.assertIsNone(provider.process)

    def test_bad_frames_clear_pixels_and_close_process(self):
        provider = self.make(); provider.subscribe(); self.emit(provider)
        self.advance(.5)
        self.emit(provider, sequence=2)
        self.assertEqual(provider.reason, "camera_frame_cadence")
        self.assertIsNone(provider.frame); self.assertIsNone(provider.process)
        self.assertEqual(self.processes[0].terminated, 1)

    def test_unreaped_helper_blocks_replacement_until_confirmed_dead(self):
        provider = self.make(); session = provider.subscribe()["session_id"]
        old = self.processes[0]; old.stuck = True
        self.assertTrue(provider.release(session))
        self.assertIs(provider.retired, old); self.assertEqual(provider.reason, "camera_cleanup_pending")
        self.assertTrue(provider.cleanup_pending)
        self.assert_code("camera_cleanup_pending", provider.subscribe)
        self.assertEqual(len(self.calls), 1); self.assertEqual(old.killed, 1)
        old.returncode = 0; old.close_writer()
        self.assertFalse(provider.cleanup_pending)
        provider.subscribe()
        self.assertEqual(len(self.calls), 2); self.assertIsNone(provider.retired)

    def test_binary_pin_permissions_and_symlink_are_checked_before_launch(self):
        provider = self.make(); self.executable.write_bytes(b"changed")
        self.assert_code("camera_helper_unqualified", provider.subscribe)
        self.executable.write_bytes(b"fixture never executed\n"); self.executable.chmod(0o722)
        self.assert_code("camera_helper_unqualified", provider.subscribe)
        self.executable.chmod(0o700)
        link = self.root / "linked-helper"; link.symlink_to(self.executable)
        provider.executable = link
        self.assert_code("camera_helper_unqualified", provider.subscribe)
        self.assertEqual(self.calls, [])

    def test_failed_start_closes_all_inherited_pipe_ends(self):
        provider = self.make(); seen = []
        def fails(argv, **kwargs):
            seen.extend(kwargs["pass_fds"])
            raise OSError("synthetic private error")
        provider.process_factory = fails
        self.assert_code("camera_unavailable", provider.subscribe)
        self.assertIsNone(provider.process)
        for fd in seen:
            with self.assertRaises(OSError): os.fstat(fd)

    def test_reader_handles_local_pipe_eof_and_removes_last_frame(self):
        provider = self.make(); provider.subscribe()
        process, epoch, cancelled, fd = provider.process, provider.epoch, provider.cancelled, provider.media_fd
        os.write(process.media_fd, wire(self.binding)); process.close_writer()
        provider._read(process, epoch, cancelled, fd)
        self.assertEqual(provider.reason, "camera_helper_closed")
        self.assertIsNone(provider.frame); self.assertIsNone(provider.process)

    def test_close_cannot_rearm_and_invalid_session_is_harmless(self):
        provider = self.make(); provider.subscribe(); provider.close()
        self.assert_code("camera_unavailable", provider.subscribe)
        self.assertFalse(provider.release("invalid"))
        self.assert_code("camera_session_expired", lambda: provider.latest("invalid"))
        self.assertFalse(provider.status()["configured"])


if __name__ == "__main__":
    unittest.main()
