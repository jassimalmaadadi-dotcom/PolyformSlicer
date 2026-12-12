"""Isolated Go Live provider tests. No actual subprocess or media socket starts."""
import hashlib
from pathlib import Path
import queue
import stat
import subprocess
import sys
import tempfile
import time
import unittest
import uuid

from controller.server.camera import (ApprovedCameraSDP, CameraBinding, CameraError,
    CameraProvider, CameraSDP, CameraSourceObservation, JPEGFrames)


SDP = (b"v=0\r\no=- 0 0 IN IP4 127.0.0.1\r\ns=No Name\r\n"
       b"c=IN IP4 127.0.0.1\r\nt=0 0\r\nm=video 60000 RTP/AVP 96\r\n"
       b"a=tool:libavformat 60.1\r\na=rtpmap:96 H264/90000\r\n"
       b"a=fmtp:96 packetization-mode=1;profile-level-id=64001f;sprop-parameter-sets=Z2QAHw==,aA==\r\n")


# Root supplied these nonsecret metadata bytes from the official Camera Tools
# descriptor on 2026-10-16. No private tunnel URL or account material is used.
GOLIVE_SDP = (b"v=0\no=- 0 0 IN IP4 127.0.0.1\ns=No Name\nc=IN IP4 127.0.0.1\nt=0 0\n"
    b"a=tool:libavformat LIBAVFORMAT_VERSION\nm=video 1234 RTP/AVP 96\na=rtpmap:96 H264/90000\n"
    b"a=fmtp:96 packetization-mode=1; sprop-parameter-sets=Z0LAH42NUCSC2TZAAAADAEAAAA8jwiEagA==,aM4xsgA=; profile-level-id=42C01F\n\n")


class Clock:
    def __init__(self): self.value = 100.
    def __call__(self): return self.value
    def tick(self, seconds=1): self.value += seconds


class Pipe:
    def __init__(self): self.items = queue.Queue(); self.closed = False
    def read(self, count): return self.items.get(timeout=3)
    def put(self, value):
        for offset in range(0, len(value), 4096): self.items.put(value[offset:offset+4096])
    def close(self):
        self.closed = True; self.items.put(b"")


class Process:
    def __init__(self):
        self.stdout = Pipe(); self.returncode = None; self.terminated = 0; self.killed = 0; self.stuck = False
    def poll(self): return self.returncode
    def terminate(self):
        self.terminated += 1
        if not self.stuck: self.returncode = -15; self.stdout.close()
    def kill(self):
        self.killed += 1
        if not self.stuck: self.returncode = -9; self.stdout.close()
    def wait(self, timeout):
        if self.returncode is None: raise subprocess.TimeoutExpired("synthetic-camera", timeout)
        return self.returncode
    def exit(self): self.returncode = 1; self.stdout.close()


class CameraTests(unittest.TestCase):
    def test_generated_sdp_framerate_is_bounded_and_canonicalized(self):
        good = GOLIVE_SDP.replace(b"a=rtpmap:", b"a=framerate:25\na=rtpmap:")
        self.assertIn(b"a=framerate:25\r\n", CameraSDP.parse(good).canonical)
        for rate in [b"0", b"121", b"25;http://bad", b"nan"]:
            with self.assertRaises(CameraError):
                CameraSDP.parse(good.replace(b"framerate:25", b"framerate:" + rate))
    @classmethod
    def setUpClass(cls):
        cls.jpeg = (Path(__file__).with_name("fixtures") / "camera-frame.jpg").read_bytes()

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(); self.root = Path(self.temporary.name)
        self.path = self.root / "approved.sdp"; self.path.write_bytes(SDP)
        self.clock = Clock(); self.processes = []; self.calls = []; self.providers = []
        self.binding = CameraBinding("synthetic-printer", hashlib.sha256(b"SYNTHETIC").hexdigest(), str(uuid.uuid4()))
        self.observation = CameraSourceObservation(self.binding, 1, self.clock())

    def tearDown(self):
        for provider in self.providers: provider.stop()
        for process in self.processes:
            process.stuck = False; process.terminate()
        for provider in self.providers:
            for thread in (provider.reader, provider.watcher):
                if thread: thread.join(timeout=1)
            if provider.retired:
                import shutil
                shutil.rmtree(provider.retired[1], ignore_errors=True)
        self.temporary.cleanup()

    def factory(self, argv, **kwargs):
        self.calls.append((argv, kwargs)); process = Process(); self.processes.append(process); return process

    def provider(self, **budgets):
        provider = CameraProvider(binding=self.binding,
            descriptor=ApprovedCameraSDP(self.path, hashlib.sha256(SDP).hexdigest()), ffmpeg_path=Path(sys.executable),
            observe_source=lambda: self.observation, process_factory=self.factory, monotonic=self.clock, **budgets)
        self.providers.append(provider); return provider

    def wait(self, predicate):
        until = time.monotonic() + 2
        while time.monotonic() < until:
            if predicate(): return
            time.sleep(.005)
        self.fail("Synthetic camera state did not advance")

    def started(self, **budgets):
        provider = self.provider(**budgets); session = provider.subscribe()["session_id"]
        self.processes[-1].stdout.put(self.jpeg)
        self.wait(lambda: provider.status(session)["available"])
        return provider, session

    def assert_code(self, code, call):
        with self.assertRaises(CameraError) as caught: call()
        self.assertEqual(str(caught.exception), code)

    def test_sdp_loopback_video_canonicalization_and_h265(self):
        value = CameraSDP.parse(SDP)
        self.assertEqual((value.address, value.port, value.payload, value.codec), ("127.0.0.1", 60000, 96, "H264"))
        self.assertNotIn(b"libavformat", value.canonical)
        self.assertNotIn(b"No Name", value.canonical)
        self.assertEqual(CameraSDP.parse(value.canonical), value)
        h265 = SDP[:SDP.index(b"a=fmtp:")].replace(b"H264", b"H265")
        self.assertEqual(CameraSDP.parse(h265).codec, "H265")

    def test_actual_official_golive_descriptor_metadata_and_shutdown_alias(self):
        value = CameraSDP.parse(GOLIVE_SDP)
        self.assertEqual((value.address, value.port, value.payload, value.codec), ("127.0.0.1", 1234, 96, "H264"))
        self.assertEqual(CameraSDP.parse(value.canonical), value)
        self.assertNotIn(b"LIBAVFORMAT_VERSION", value.canonical)
        provider, session = self.started()
        provider.close()
        self.assertFalse(provider.status()["available"])
        self.assert_code("camera_session_expired", lambda: provider.latest(session))

    def test_sdp_rejects_network_urls_audio_extra_payloads_and_unknown_protocols(self):
        variants = [SDP.replace(b"c=IN IP4 127.0.0.1", b"c=IN IP4 192.168.1.40"),
            SDP.replace(b"c=IN IP4 127.0.0.1", b"c=IN IP4 224.1.2.3"),
            SDP.replace(b"RTP/AVP", b"RTP/AVP/TCP"), SDP.replace(b"video 60000", b"audio 60000"),
            SDP.replace(b"RTP/AVP 96", b"RTP/AVP 96 97"), SDP.replace(b"H264/90000", b"MP4V-ES/90000"),
            SDP + b"a=control:https://unapproved.example/media\r\n", SDP + b"u=file:/private/account\r\n",
            SDP + b"m=audio 60002 RTP/AVP 97\r\n", SDP.replace(b"60000", b"65535"),
            SDP.replace(b"packetization-mode=1", b"packetization-mode=2"),
            SDP.replace(b"aA==", b"https://example"), SDP + b"\x00"]
        for value in variants:
            with self.subTest(value=value[-50:]), self.assertRaises(CameraError): CameraSDP.parse(value)

    def test_approved_descriptor_hash_and_symlink_fail_before_process(self):
        provider = self.provider(); self.path.write_bytes(SDP.replace(b"60000", b"60002"))
        self.assert_code("camera_unavailable", provider.subscribe)
        self.assertEqual(self.calls, [])
        self.path.unlink(); target = self.root / "target.sdp"; target.write_bytes(SDP); self.path.symlink_to(target)
        self.assert_code("camera_unavailable", provider.subscribe)
        self.assertEqual(self.calls, [])

    def test_no_start_until_subscribed_fresh_identity_required(self):
        provider = self.provider()
        self.assertEqual(self.calls, []); self.assertFalse(provider.status()["available"])
        self.observation = None
        self.assert_code("camera_unavailable", provider.subscribe)
        self.assertEqual(self.calls, [])

    def test_one_process_independent_viewer_leases_private_snapshot_safe_argv(self):
        provider = self.provider(); first = provider.subscribe(); second = provider.subscribe()
        self.assertNotEqual(first["session_id"], second["session_id"]); self.assertEqual(len(self.calls), 1)
        self.assert_code("camera_viewer_limit", provider.subscribe)
        argv, kwargs = self.calls[0]; snapshot = Path(argv[argv.index("-i")+1])
        self.assertNotEqual(snapshot, self.path)
        self.assertEqual(snapshot.read_bytes(), CameraSDP.parse(SDP).canonical)
        self.assertEqual(stat.S_IMODE(snapshot.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(snapshot.parent.stat().st_mode), 0o700)
        self.assertFalse(kwargs["shell"]); self.assertTrue(kwargs["close_fds"])
        self.assertEqual(kwargs["stdin"], subprocess.DEVNULL); self.assertEqual(kwargs["stderr"], subprocess.DEVNULL)
        self.assertEqual(set(kwargs["env"]), {"PATH", "LC_ALL"})
        self.assertNotIn("url.txt", " ".join(argv)); self.assertNotIn("rtsp", " ".join(argv))
        self.assert_code("camera_not_ready", lambda: provider.latest(first["session_id"]))
        self.assertTrue(provider.release(first["session_id"]))
        self.assertTrue(snapshot.exists()); self.assertFalse(provider.release(first["session_id"]))
        self.assert_code("camera_not_ready", lambda: provider.latest(second["session_id"]))
        self.assertEqual(len(self.calls), 1)
        self.assertTrue(provider.release(second["session_id"]))
        self.assertFalse(snapshot.exists())

    def test_real_jpeg_fragmentation_multiple_frames_and_metadata(self):
        parser = JPEGFrames(); frames = []
        for byte in self.jpeg[:100]: frames.extend(parser.feed(bytes([byte])))
        frames.extend(parser.feed(self.jpeg[100:] + self.jpeg))
        self.assertEqual(len(frames), 2); self.assertEqual(frames[0][0], self.jpeg)
        provider, session = self.started()
        frame = provider.latest(session)
        self.assertEqual(frame.jpeg, self.jpeg); self.assertEqual(frame.session_id, session)
        self.assertEqual(frame.printer_id, self.binding.printer_id); self.assertEqual(frame.sequence, 1)
        self.assertEqual(frame.age_ms, 0); self.assertEqual((frame.width, frame.height), (128, 96))
        self.processes[-1].stdout.put(self.jpeg)
        self.wait(lambda: provider.status(session)["sequence"] == 2)
        self.assertEqual(provider.latest(session).sequence, 2)

    def test_rejects_malformed_oversized_and_excess_pixel_frames(self):
        for raw in (b"not JPEG", b"\xff\xd8\xff\xd9", b"\xff\xd8\xff\xfe\x00\x01"):
            with self.subTest(raw=raw), self.assertRaises(CameraError): JPEGFrames().feed(raw)
        parser = JPEGFrames(maximum_bytes=len(self.jpeg)-1)
        with self.assertRaises(CameraError): parser.feed(self.jpeg)
        with self.assertRaises(CameraError): JPEGFrames(maximum_pixels=1).feed(self.jpeg)
        parser = JPEGFrames(maximum_bytes=20000)
        with self.assertRaises(CameraError): parser.feed(self.jpeg[:-2]+b"A"*20000)
        provider, session = self.started(); self.processes[-1].stdout.put(b"invalid")
        self.wait(lambda: not provider.status()["available"])
        self.assert_code("camera_session_expired", lambda: provider.latest(session))

    def test_stale_frame_is_removed_and_process_stops_not_returned_live(self):
        provider, session = self.started(); self.clock.tick(4)
        self.assert_code("camera_session_expired", lambda: provider.latest(session))
        self.assertEqual(provider.status()["state"], "camera_frame_stale")
        self.assertIsNone(provider.frame); self.assertEqual(self.processes[0].terminated, 1)

    def test_subscription_idle_and_first_frame_deadlines(self):
        provider, session = self.started(source_age=60, frame_age=30, subscriber_timeout=5)
        self.clock.tick(6); self.assertFalse(provider.status()["available"])
        self.assertEqual(provider.reason, "camera_no_subscribers")
        provider = self.provider(source_age=60, first_frame_timeout=2)
        session = provider.subscribe()["session_id"]; self.clock.tick(3)
        self.assert_code("camera_session_expired", lambda: provider.latest(session))
        self.assertEqual(provider.reason, "camera_first_frame_timeout")

    def test_idle_watchdog_stops_without_any_later_http_poll(self):
        provider, session = self.started(source_age=60, frame_age=30, subscriber_timeout=5)
        process = self.processes[-1]
        self.clock.tick(6)
        self.wait(lambda: process.terminated == 1)
        self.assertIsNone(provider.process)
        self.assertEqual(provider.reason, "camera_no_subscribers")
        self.assertFalse(provider.release(session))

    def test_polling_renews_only_viewer_lease_not_source_freshness(self):
        provider, session = self.started(source_age=5, frame_age=30, subscriber_timeout=3)
        for _ in range(2): self.clock.tick(2); provider.latest(session)
        self.clock.tick(2)
        self.assert_code("camera_session_expired", lambda: provider.latest(session))
        self.assertEqual(provider.reason, "camera_source_unavailable")

    def test_changed_source_session_invalidates_current_viewer(self):
        provider, session = self.started()
        different = CameraBinding(self.binding.printer_id, self.binding.serial_sha256, str(uuid.uuid4()))
        self.observation = CameraSourceObservation(different, 2, self.clock())
        self.assert_code("camera_source_changed", lambda: provider.latest(session))
        self.assertIsNone(provider.frame); self.assertEqual(self.processes[0].terminated, 1)
        self.assert_code("camera_source_changed", provider.subscribe)

    def test_reordered_or_retimestamped_source_observation_cannot_refresh(self):
        for retimestamp in (False, True):
            provider, session = self.started(); self.clock.tick()
            self.observation = CameraSourceObservation(self.binding, 2, self.clock())
            provider.latest(session); self.clock.tick()
            self.observation = CameraSourceObservation(self.binding, 2 if retimestamp else 1, self.clock())
            self.assert_code("camera_session_expired", lambda: provider.latest(session))
            self.assertEqual(provider.reason, "camera_source_reordered")
            self.observation = CameraSourceObservation(self.binding, 1, self.clock())

    def test_release_background_and_restart_do_not_share_frame_epoch_or_session(self):
        provider, old_session = self.started(); old_epoch = provider.epoch; old_process = self.processes[0]
        self.assertTrue(provider.release(old_session)); self.assertIsNone(provider.frame)
        new_session = provider.subscribe()["session_id"]
        self.assertNotEqual(new_session, old_session); self.assertNotEqual(provider.epoch, old_epoch)
        self.assert_code("camera_session_expired", lambda: provider.latest(old_session))
        self.assert_code("camera_not_ready", lambda: provider.latest(new_session))
        old_process.stdout.put(self.jpeg)
        self.assert_code("camera_not_ready", lambda: provider.latest(new_session))
        self.processes[-1].stdout.put(self.jpeg)
        self.wait(lambda: provider.status(new_session)["available"])
        self.assertEqual(provider.latest(new_session).sequence, 1)

    def test_process_exit_removes_last_frame(self):
        provider, session = self.started(); self.processes[-1].exit()
        self.assert_code("camera_session_expired", lambda: provider.latest(session))
        self.assertEqual(provider.reason, "camera_process_exited"); self.assertIsNone(provider.frame)

    def test_public_error_code_printer_property_and_invalid_sessions(self):
        provider = self.provider()
        self.assertEqual(provider.printer_id, self.binding.printer_id)
        error = CameraError("camera_not_ready")
        self.assertEqual(error.code, "camera_not_ready")
        for invalid in (None, [], {}, "not-a-uuid"):
            self.assert_code("camera_session_expired", lambda: provider.latest(invalid))
            self.assertFalse(provider.release(invalid))
            self.assertFalse(provider.status(invalid)["available"])
        self.assertEqual(self.calls, [])

    def test_failed_process_start_cleans_private_snapshot_and_never_reports_ready(self):
        provider = self.provider()
        directories = []
        def failed(argv, **kwargs):
            directories.append(Path(kwargs["cwd"]))
            raise OSError("private implementation error must not escape")
        provider.process_factory = failed
        self.assert_code("camera_unavailable", provider.subscribe)
        self.assertFalse(directories[0].exists())
        self.assertEqual(provider.status()["state"], "camera_start_failed")
        self.assertEqual(self.calls, [])

    def test_wrong_printer_identity_and_future_observations_never_start(self):
        for changed in (CameraBinding("another-printer", self.binding.serial_sha256, self.binding.source_session_id),
                        CameraBinding(self.binding.printer_id, "0"*64, self.binding.source_session_id)):
            provider = self.provider()
            self.observation = CameraSourceObservation(changed, 1, self.clock())
            self.assert_code("camera_source_changed", provider.subscribe)
        self.observation = CameraSourceObservation(self.binding, 1, self.clock()+.01)
        self.assert_code("camera_unavailable", self.provider().subscribe)
        self.assertEqual(self.calls, [])

    def test_exact_native_freshness_boundary_and_total_session_budget(self):
        provider, session = self.started()
        self.clock.tick(2.5)
        self.assertEqual(provider.latest(session).age_ms, 2500)
        self.clock.tick(.001)
        self.assert_code("camera_session_expired", lambda: provider.latest(session))
        self.observation = CameraSourceObservation(self.binding, 1, self.clock())
        provider, session = self.started(session_timeout=1)
        self.clock.tick(1.01)
        self.assert_code("camera_session_expired", lambda: provider.latest(session))
        self.assertEqual(provider.reason, "camera_session_expired")

    def test_unreaped_process_prevents_another_decoder_and_retains_private_descriptor(self):
        provider, session = self.started(); process = self.processes[-1]; process.stuck = True
        descriptor = provider.directory / "approved.sdp"
        provider.release(session)
        self.assertTrue(descriptor.exists()); self.assertEqual(process.killed, 1)
        self.assert_code("camera_unavailable", provider.subscribe)
        self.assertEqual(len(self.calls), 1)
        process.returncode = 1
        provider.subscribe()
        self.assertFalse(descriptor.exists()); self.assertEqual(len(self.calls), 2)


if __name__ == "__main__":
    unittest.main()
