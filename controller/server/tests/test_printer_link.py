"""Printer-link supervision: SHA pin before every launch, secret-free config fd,
closed NDJSON protocol, helper exit mapping. A synthetic fake helper script
only; no real helper, Keychain, printer, relay or network."""
import hashlib
import io
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
import uuid

from controller.server import printer_link as pl
from controller.server.lan_print import LanPrintError, LanPrintJobs
from controller.server.printer_link import PrinterLink, PrinterLinkConfigError, launch_config, parse_config

CONTROLLER = "11111111-1111-4111-8111-111111111111"
SESSION = "22222222-2222-4222-8222-222222222222"
ARTIFACT = "33333333-3333-4333-8333-333333333333"
SHA = "a" * 64

# The fake helper checks the ledger itself: the row must durably say
# "uploading" (go_issued=0) when it reads start, and "sending" (go_issued=1)
# when it reads send. It reads only its config fd, never a credential.
FAKE_HELPER = r'''import json, os, sqlite3, sys
args = sys.argv[1:]
if len(args) != 2 or args[0] != "--config-fd":
    sys.exit(64)
with os.fdopen(int(args[1]), "rb") as source:
    config = json.loads(source.read())
mode = open("mode.txt").read().strip() if os.path.exists("mode.txt") else "normal"
with open("observed-%d.json" % os.getpid(), "w") as out:
    json.dump({"argv": args, "env": sorted(os.environ), "config": config}, out)
def emit(value):
    sys.stdout.write(json.dumps(value) + "\n"); sys.stdout.flush()
database = os.path.join(os.path.dirname(config["artifacts_root"]), "lan-prints.sqlite3")
def row(job_id):
    db = sqlite3.connect(database)
    try:
        found = db.execute("SELECT state, go_issued FROM lan_print_jobs WHERE job_id=?", (job_id,)).fetchone()
        return None if found is None else tuple(found)
    finally:
        db.close()
emit({"event": "started", "version": "0.1-test", "credential": "unavailable" if mode == "nocred" else "ok"})
if mode == "overlong":
    sys.stdout.write("x" * (300 * 1024) + "\n"); sys.stdout.flush()
    emit({"event": "nozzle_mapping", "request_id": "after-overlong", "reply": {}})
tokens = {}
while True:
    line = sys.stdin.buffer.readline()
    if not line:
        break
    command = json.loads(line)
    name = command.get("cmd")
    if name == "shutdown":
        break
    if name == "start":
        job = command["job_id"]
        if row(job) != ("uploading", 0) or not os.path.isabs(command["artifact_path"]):
            emit({"event": "not_sent", "job_id": job, "stage": "preflight", "code": "ordering_violation"})
            continue
        emit({"event": "upload_progress", "job_id": job, "confirmed_bytes": command["artifact_byte_count"] // 2})
        if mode == "exit_during_upload":
            sys.exit(3)
        tokens[job] = "tok-" + os.urandom(12).hex()
        emit({"event": "ready", "job_id": job, "token": tokens[job], "printer_file": "studio-test.3mf",
              "report_age_ms": 800})
        if mode == "exit_after_ready":
            sys.exit(4)
    elif name == "send":
        job = command["job_id"]
        if tokens.pop(job, None) != command.get("token"):
            emit({"event": "not_sent", "job_id": job, "stage": "command", "code": "bad_token"})
        elif row(job) != ("sending", 1):
            emit({"event": "not_sent", "job_id": job, "stage": "command", "code": "ordering_violation"})
        else:
            emit({"event": "result", "job_id": job, "outcome": "sent", "err_code": 0, "reason": ""})
            emit({"event": "watch", "job_id": job, "state": "printing"})
    elif name == "nozzle_mapping":
        emit({"event": "nozzle_mapping", "request_id": command["request_id"], "reply": {"result": "success", "mapping": [0]}})
'''


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def request(job_id, session_id, **changes):
    value = {"job_id": job_id, "controller_id": CONTROLLER, "session_id": session_id, "artifact_id": ARTIFACT,
             "artifact_sha256": SHA, "artifact_byte_count": 1000, "plate_index": 1, "task_name": "Benchy",
             "options": {"bed_leveling": 2, "flow_calibration": 0, "nozzle_offset_calibration": 0,
                         "timelapse": False, "use_ams": True},
             "mapping": {"ams_mapping": [0], "ams_mapping2": [{"ams_id": 0, "slot_id": 0}]}}
    value.update(changes)
    return value


def wait(predicate, seconds=8):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(0.02)
    return False


class ConfigTests(unittest.TestCase):
    def test_helper_without_home_uses_account_default_instead_of_blank_home(self):
        expected = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"}
        for parent in ({}, {"HOME": ""}):
            with self.subTest(parent=parent):
                self.assertEqual(pl.helper_environment(parent), expected)

    def test_helper_preserves_real_home_without_forwarding_secrets_or_hooks(self):
        parent = {"HOME": "/Users/example", "PATH": "/untrusted", "LC_ALL": "other",
                  "PRINTER_ACCESS_CODE": "synthetic", "DYLD_INSERT_LIBRARIES": "/untrusted.dylib",
                  "PYTHONPATH": "/untrusted", "TOKEN": "synthetic"}
        self.assertEqual(pl.helper_environment(parent), {
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C", "HOME": "/Users/example"})

    def setUp(self):
        self.good = {"enabled": True, "executable": "/Apps/printer-link/StudioPrinterLink.app/Contents/MacOS/StudioPrinterLink",
                     "executable_sha256": "b" * 64, "root": "/Apps/printer-link"}

    def test_lan_print_section_is_closed_absolute_and_pinned(self):
        self.assertEqual(parse_config(self.good), self.good)
        self.assertFalse(parse_config({**self.good, "enabled": False})["enabled"])
        for bad in ({}, {**self.good, "extra": 1}, {**self.good, "enabled": 1}, {**self.good, "executable": "rel/exe"},
                    {**self.good, "root": "/Apps/printer-link/"}, {**self.good, "executable_sha256": "B" * 64},
                    {**self.good, "executable": "/Apps/other/exe"}, {**self.good, "executable": "/Apps/printer-link"},
                    {**self.good, "root": 1}, "x"):
            with self.subTest(bad=bad), self.assertRaises(PrinterLinkConfigError):
                parse_config(bad)
        with self.assertRaises(PrinterLinkConfigError):
            PrinterLink({**self.good, "enabled": False}, printer_host="192.168.1.9", serial="SYNTHETIC12345",
                        artifacts_root="/tmp/state/artifacts")

    def test_launch_config_is_private_ipv4_only_and_secret_free(self):
        value = launch_config("192.168.1.9", "SYNTHETIC12345", "/state/artifacts")
        self.assertEqual(value, {"printer_host": "192.168.1.9", "serial": "SYNTHETIC12345",
                                 "keychain_service": "org.polyform.Studio.controller-print",
                                 "artifacts_root": "/state/artifacts"})
        self.assertEqual(tuple(value), pl.LAUNCH_KEYS)
        for host in ("10.0.0.5", "172.16.4.4", "172.31.255.1"):
            launch_config(host, "SYNTHETIC12345", "/state/artifacts")
        for host in ("8.8.8.8", "127.0.0.1", "169.254.1.9", "172.32.0.1", "::1", "fd00::1", "printer.local",
                     "192.168.001.9", "", None, "0.0.0.0", "224.0.0.1"):
            with self.subTest(host=host), self.assertRaises(PrinterLinkConfigError):
                launch_config(host, "SYNTHETIC12345", "/state/artifacts")
        for serial in ("short", "lower12345678", None, "A" * 33):
            with self.subTest(serial=serial), self.assertRaises(PrinterLinkConfigError):
                launch_config("192.168.1.9", serial, "/state/artifacts")
        with self.assertRaises(PrinterLinkConfigError):
            launch_config("192.168.1.9", "SYNTHETIC12345", "relative")
        with self.assertRaises(PrinterLinkConfigError):
            launch_config("192.168.1.9", "SYNTHETIC12345", "/state", keychain_service="org.polyform.Studio.printer-lan")


class FakeHelperFixture:
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name).resolve()
        self.root = self.base / "printer-link"
        self.root.mkdir(mode=0o700)
        self.state = self.base / "state"
        self.state.mkdir(mode=0o700)
        self.artifacts = self.state / "artifacts"
        self.artifacts.mkdir(mode=0o700)
        self.artifact = self.artifacts / (SHA + "-" + ARTIFACT + ".3mf")
        self.artifact.write_bytes(b"x" * 1000)
        script = self.base / "fake_helper.py"
        script.write_text(FAKE_HELPER)
        # The interpreter path may contain spaces, which a #! line cannot hold.
        self.exe = self.root / "StudioPrinterLink"
        self.exe.write_text('#!/bin/sh\nexec "{}" -I -B "{}" "$@"\n'.format(sys.executable, script))
        self.exe.chmod(0o700)
        self.config = {"enabled": True, "executable": str(self.exe), "executable_sha256": sha(self.exe),
                       "root": str(self.root)}
        self.launches = []

    def mode(self, value):
        (self.root / "mode.txt").write_text(value)

    def spy_popen(self, *args, **kwargs):
        self.launches.append((args, kwargs))
        return subprocess.Popen(*args, **kwargs)

    def start(self, **options):
        self.link = PrinterLink(self.config, printer_host="192.168.1.9", serial="SYNTHETIC12345",
                                artifacts_root=self.artifacts, popen=self.spy_popen, **options)
        self.jobs = LanPrintJobs(self.state / "lan-prints.sqlite3", self.link, enabled=True,
                                 artifact_lookup=lambda a: {"sha256": SHA, "byte_count": 1000, "plates": [1],
                                                            "path": self.artifact} if a == ARTIFACT else None,
                                 controller_id=CONTROLLER, session_id=SESSION)
        self.link.listener = self.jobs
        self.link.start()
        self.addCleanup(self.jobs.close)
        self.addCleanup(self.link.shutdown)
        return self.link

    def observed(self):
        files = sorted(self.root.glob("observed-*.json"))
        return [json.loads(p.read_text()) for p in files]


class PrinterLinkTests(FakeHelperFixture, unittest.TestCase):
    def test_background_launch_without_home_keeps_keychain_account_default(self):
        # Match the sealed guardian's minimal environment. The child must not
        # receive HOME="", which breaks the real sender's Keychain lookup.
        with patch.dict(os.environ, {}, clear=True):
            self.start()
            self.assertTrue(wait(lambda: self.link.helper_state() == "ready"))
            self.assertNotIn("HOME", self.launches[0][1]["env"])
            self.assertNotIn("HOME", self.observed()[0]["env"])
            self.assertEqual(self.jobs.db.execute("SELECT count(*) FROM lan_print_jobs").fetchone()[0], 0)
            self.link.shutdown()

    def test_changed_executable_is_never_launched(self):
        launched = []
        link = PrinterLink(dict(self.config, executable_sha256="0" * 64), printer_host="192.168.1.9",
                           serial="SYNTHETIC12345", artifacts_root=self.artifacts,
                           popen=lambda *a, **k: launched.append(a))
        link._run_once()
        self.assertEqual(launched, [])
        self.assertEqual(link.snapshot()["last_error"], "helper_files_changed")
        self.assertEqual(link.helper_state(), "unavailable")
        self.assertIsNone(link.ready_generation())
        # Checked before every launch, not once: a file changed after start is refused next time.
        link = PrinterLink(self.config, printer_host="192.168.1.9", serial="SYNTHETIC12345",
                           artifacts_root=self.artifacts, popen=lambda *a, **k: launched.append(a))
        self.exe.write_text(self.exe.read_text() + "# changed\n")
        link._run_once()
        self.assertEqual(launched, [])

    def test_only_ledger_commands_can_be_written(self):
        link = PrinterLink(self.config, printer_host="192.168.1.9", serial="SYNTHETIC12345", artifacts_root=self.artifacts)
        for command in ({"cmd": "control", "action": "pause"}, {"cmd": "send_control"}, {"cmd": "shutdown"},
                        {"cmd": "project_file"}, {"cmd": ""}, {}, "start"):
            with self.subTest(command=command), self.assertRaises(ValueError):
                link.send(command)
        self.assertFalse(link.send({"cmd": "start", "job_id": "x"}))   # nothing running
        self.assertTrue(pl.RESERVED_COMMANDS.isdisjoint(pl.COMMANDS))

    def test_overlong_and_malformed_lines_are_dropped(self):
        link = PrinterLink(self.config, printer_host="192.168.1.9", serial="SYNTHETIC12345", artifacts_root=self.artifacts)
        seen = []

        class Listener:
            def handle_event(self, event, generation):
                seen.append(event)
        link.listener = Listener()
        stream = io.BytesIO(b"x" * (pl.MAX_LINE + 10) + b"\n" + b"not json\n" + b"[]\n" +
                            json.dumps({"event": "watch", "job_id": "j", "state": "printing"}).encode() + b"\n" +
                            json.dumps({"event": "unknown"}).encode() + b"\n")
        link._read(stream, 1)
        self.assertEqual(seen, [{"event": "watch", "job_id": "j", "state": "printing"}])
        link.handle_line(json.dumps({"event": "started", "credential": "maybe", "version": "bad version!"}))
        with link.lock:
            self.assertEqual((link.state["credential"], link.state["version"]), ("unavailable", None))

    def test_no_helper_line_can_raise_or_end_the_session(self):
        link = PrinterLink(self.config, printer_host="192.168.1.9", serial="SYNTHETIC12345", artifacts_root=self.artifacts)
        seen = []

        class Listener:
            def handle_event(self, event, generation):
                seen.append(event)
                if event.get("job_id") == "raise":
                    raise RuntimeError("listener failure")
        link.listener = Listener()
        deep = b"[" * 100_000 + b"]" * 100_000   # under MAX_LINE; RecursionError in json.loads
        deep_event = b'{"event":"watch","x":' + b"[" * 100_000 + b"]" * 100_000 + b"}"
        self.assertLess(len(deep_event), pl.MAX_LINE)
        with self.assertRaises(RecursionError):
            json.loads(deep)   # what the old except (ValueError, UnicodeError) let through
        with self.assertRaises(TypeError):
            [] in pl.LEDGER_EVENTS   # what an unhashable "event" value did
        lines = [json.dumps({"event": []}).encode(), json.dumps({"event": {}}).encode(),
                 json.dumps({"event": None}).encode(), json.dumps({"event": 3}).encode(),
                 json.dumps({"event": "started", "credential": [], "version": {}}).encode(),
                 json.dumps({"event": ["watch"], "job_id": "j"}).encode(), deep, deep_event,
                 b"\xff\xfe{\"event\":\"watch\"}", b"null", b"3", b'"watch"', b"{}", b"",
                 json.dumps({"event": "watch", "job_id": "raise"}).encode()]
        for line in lines:
            link.handle_line(line, 1)   # never raises
        self.assertEqual(seen, [{"event": "watch", "job_id": "raise"}])
        link.handle_line(json.dumps({"event": "started", "credential": [], "version": {}}).encode())
        with link.lock:
            self.assertEqual((link.state["credential"], link.state["version"]), ("unavailable", None))
        # The reader keeps going past every one of them on the same stream.
        stream = io.BytesIO(b"\n".join(lines) + b"\n" +
                            json.dumps({"event": "watch", "job_id": "j", "state": "printing"}).encode() + b"\n")
        link._read(stream, 1)
        self.assertEqual(seen[-1], {"event": "watch", "job_id": "j", "state": "printing"})

    def test_only_a_hotend_query_error_reaches_the_ledger(self):
        link = PrinterLink(self.config, printer_host="192.168.1.9", serial="SYNTHETIC12345", artifacts_root=self.artifacts)
        seen = []

        class Listener:
            def handle_event(self, event, generation):
                seen.append(event)
        link.listener = Listener()
        request_id = str(uuid.uuid4())
        for event in ({"event": "error", "code": "invalid_configuration"},
                      {"event": "error", "code": "busy", "job_id": request_id},
                      {"event": "error", "code": "busy", "request_id": 7},
                      {"event": "error", "code": "mapping_busy", "request_id": request_id}):
            link.handle_line(json.dumps(event).encode(), 1)
        self.assertEqual(seen, [{"event": "error", "code": "mapping_busy", "request_id": request_id}])

    def test_helper_error_answers_the_hotend_query_through_the_link(self):
        jobs = LanPrintJobs(self.state / "lan-prints.sqlite3", None, enabled=False, artifact_lookup=lambda a: None,
                            controller_id=CONTROLLER, session_id=SESSION)
        self.addCleanup(jobs.close)
        link = PrinterLink(self.config, printer_host="192.168.1.9", serial="SYNTHETIC12345", artifacts_root=self.artifacts)
        link.listener = jobs
        waiter = {"done": __import__("threading").Event(), "reply": None, "error": None}
        request_id = str(uuid.uuid4())
        jobs.mapping_waiters[request_id] = waiter
        link.handle_line(json.dumps({"event": "error", "code": "printer_unreachable", "request_id": request_id}).encode(), 1)
        self.assertTrue(waiter["done"].is_set())
        self.assertEqual(waiter["error"], "printer_unreachable")

    def test_end_to_end_durable_order_and_secret_free_launch(self):
        self.start()
        self.assertTrue(wait(lambda: self.link.helper_state() == "ready"))
        job_id = str(uuid.uuid4())
        job, created = self.jobs.submit(request(job_id, SESSION))
        self.assertTrue(created)
        self.assertTrue(wait(lambda: self.jobs.get(job_id)["state"] == "printing"))
        job = self.jobs.get(job_id)
        self.assertEqual((job["printer_file"], job["upload_bytes"], job["error"]), ("studio-test.3mf", 1000, None))
        self.assertNotIn("ordering_violation", json.dumps(job))
        self.assertNotIn("tok-", json.dumps([job, self.jobs.status()]))
        (args, kwargs), = self.launches
        self.assertEqual(args[0][0], str(self.exe))
        self.assertEqual(args[0][1], "--config-fd")
        self.assertEqual(len(args[0]), 3)
        self.assertEqual(set(kwargs["env"]), {"PATH", "HOME", "LC_ALL"})
        self.assertEqual(kwargs["stderr"], subprocess.DEVNULL)
        self.assertEqual(kwargs["cwd"], str(self.root))
        (observed,) = self.observed()
        self.assertEqual(observed["config"], {"printer_host": "192.168.1.9", "serial": "SYNTHETIC12345",
                                              "keychain_service": "org.polyform.Studio.controller-print",
                                              "artifacts_root": str(self.artifacts)})
        self.assertEqual(observed["argv"][0], "--config-fd")
        for name in observed["env"]:
            self.assertFalse(any(word in name.upper() for word in ("TOKEN", "SECRET", "CODE", "PASS", "KEY")), name)
        self.assertEqual(kwargs["pass_fds"], (int(observed["argv"][1]),))

    def test_credential_unavailable_refuses_prints(self):
        self.mode("nocred")
        self.start()
        self.assertTrue(wait(lambda: self.link.helper_state() == "credential_unavailable"))
        with self.assertRaises(LanPrintError) as raised:
            self.jobs.submit(request(str(uuid.uuid4()), SESSION))
        self.assertEqual(raised.exception.code, "credential_unavailable")
        self.assertEqual(self.jobs.status()["helper"], "credential_unavailable")

    def test_helper_exit_during_upload_fails_and_restart_gets_no_go(self):
        self.mode("exit_during_upload")
        self.start()
        self.assertTrue(wait(lambda: self.link.helper_state() == "ready"))
        first = self.link.ready_generation()
        job_id = str(uuid.uuid4())
        self.jobs.submit(request(job_id, SESSION))
        self.assertTrue(wait(lambda: self.jobs.get(job_id)["state"] == "failed"))
        self.assertEqual(self.jobs.get(job_id)["error"], "helper_stopped")
        self.assertTrue(wait(lambda: self.link.ready_generation() not in (None, first), seconds=10))
        self.assertEqual(self.jobs.get(job_id)["state"], "failed")
        self.assertEqual(self.link.snapshot()["restarts"], 1)

    def test_helper_exit_between_ready_and_send_is_uncertain_and_never_resent(self):
        self.mode("exit_after_ready")
        self.start()
        self.assertTrue(wait(lambda: self.link.helper_state() == "ready"))
        job_id = str(uuid.uuid4())
        self.jobs.submit(request(job_id, SESSION))
        self.assertTrue(wait(lambda: self.jobs.get(job_id)["state"] == "uncertain"))
        self.assertIn(self.jobs.get(job_id)["error"], ("helper_stopped", "helper_write_failed"))
        self.assertEqual(self.jobs.blocking_job()["job_id"], job_id)
        with self.assertRaises(LanPrintError) as raised:
            self.jobs.submit(request(str(uuid.uuid4()), SESSION))
        self.assertEqual(raised.exception.code, "print_job_in_progress")

    def test_overlong_helper_line_is_dropped_and_stream_continues(self):
        self.mode("overlong")
        self.start()
        self.assertTrue(wait(lambda: self.link.helper_state() == "ready"))
        request_id = str(uuid.uuid4())
        result = self.jobs.nozzle_mapping({"request_id": request_id, "body": {"version": 1}})
        self.assertEqual(result, {"request_id": request_id, "reply": {"result": "success", "mapping": [0]}})

    def test_shutdown_stops_the_helper(self):
        self.start()
        self.assertTrue(wait(lambda: self.link.helper_state() == "ready"))
        self.assertTrue(self.link.shutdown())
        self.assertEqual(self.link.helper_state(), "unavailable")
        self.assertFalse(self.link.send({"cmd": "nozzle_mapping", "request_id": "x", "body": {}}))


if __name__ == "__main__":
    unittest.main()
