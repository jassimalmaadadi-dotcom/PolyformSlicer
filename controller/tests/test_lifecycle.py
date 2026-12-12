"""Offline lifecycle admission/state-machine/real-loopback TLS tests.

Fixtures contain synthetic credentials, jobs and executables. No installed
Studio/Connect instance, production configuration or printer is accessed.
"""
import contextlib
import copy
import datetime
import hashlib
import http.server
import io
import json
import os
from pathlib import Path
import signal
import sqlite3
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

from controller import lifecycle as life


class FakeChild:
    def __init__(self):
        self.returncode = None
    def poll(self):
        return self.returncode


class FakeOperations:
    def __init__(self):
        self.pids = []
        self.process_identity = (17, "start1", "sealed argv", "sealed cwd")
        self.pending = False
        self.launches = []
        self.health_calls = 0
        self.health_error = None
        self.launch_error = False
    def listeners(self):
        return list(self.pids)
    def identity(self, pid):
        if pid != self.process_identity[0]:
            life.reject("foreign_listener")
        return self.process_identity
    def pending_server(self):
        return self.pending
    def healthy(self, config):
        self.health_calls += 1
        if self.health_error:
            life.reject(self.health_error)
        return True
    def launch(self):
        if self.launch_error:
            raise OSError("SYNTHETIC_SECRET_DO_NOT_LOG")
        child = FakeChild()
        self.launches.append(child)
        return child


class LifecycleTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.cert_dir = tempfile.TemporaryDirectory(prefix="studio-lifecycle-test-cert-")
        cert_root = Path(cls.cert_dir.name).resolve()
        config = cert_root / "openssl.cnf"
        config.write_text("[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n[dn]\nCN=localhost\n[ext]\nsubjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=critical,CA:TRUE\n")
        subprocess.run(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-config", str(config),
                        "-keyout", str(cert_root / "key.pem"), "-out", str(cert_root / "cert.pem")],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20)
        cls.cert_bytes = (cert_root / "cert.pem").read_bytes()
        cls.key_bytes = (cert_root / "key.pem").read_bytes()

    @classmethod
    def tearDownClass(cls):
        cls.cert_dir.cleanup()

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="studio-lifecycle-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.root.chmod(0o700)
        self.source = self.root / "source"
        self.source.mkdir()
        (self.source / "stub.py").write_text("# sealed synthetic source\n")
        self.state = self.root / "state"
        self.state.mkdir(mode=0o700)
        self.controller = "11111111-1111-4111-8111-111111111111"
        self.original = "22222222-2222-4222-8222-222222222222"
        self.helper = self.private("helper", b"not an executable printer helper")
        self.interpreter = self.private("interpreter", b"not a production interpreter")
        self.config = self.private("config.json", life.canonical({"api_version": 1, "controller_id": self.controller, "bearer_token": "a" * 43}))
        self.grant = self.private("grant.json", life.canonical({"expires_at": "2020-01-01T00:00:00Z"}))
        worker = {"adapter": "connect", "lamp_control_qualified": False, "executable": str(self.helper),
                  "executable_sha256": life.digest(self.helper.read_bytes()), "supervised_print_authorization_file": str(self.grant)}
        self.worker = self.private("worker.json", life.canonical(worker))
        self.cert = self.private("cert.pem", self.cert_bytes)
        self.key = self.private("key.pem", self.key_bytes)
        db_path = self.state / "jobs.sqlite3"
        db = sqlite3.connect(db_path)
        db.execute("CREATE TABLE jobs(id TEXT PRIMARY KEY,kind TEXT,state TEXT,parameters TEXT,result TEXT)")
        db.execute("INSERT INTO jobs VALUES(?,?,?,?,?)", (self.original, "print", "uncertain", '{"opaque":"kept exactly"}', None))
        db.commit()
        db.row_factory = sqlite3.Row
        row = dict(db.execute("SELECT * FROM jobs").fetchone())
        db.close()
        db_path.chmod(0o600)
        self.data = {"schema_version": 1, "source_root": str(self.source), "interpreter": str(self.interpreter),
            "source_files": {str(self.source / "stub.py"): self.seal(self.source / "stub.py", False)},
            "files": {str(p): self.seal(p, p != self.interpreter) for p in (self.interpreter, self.helper, self.config, self.worker, self.cert, self.key)},
            "config": str(self.config), "worker_config": str(self.worker), "state": str(self.state), "cert": str(self.cert), "key": str(self.key),
            "grant": str(self.grant), "bind": "127.0.0.1", "port": 9443, "tls_host": "localhost", "controller_id": self.controller,
            "certificate_pin": life.digest(ssl.PEM_cert_to_DER_cert(self.cert_bytes.decode())), "original_job_id": self.original,
            "original_job_sha256": life.digest(life.canonical(row)), "allow_start": False, "poll_seconds": 1,
            "start_grace_seconds": 10, "max_start_attempts": 3, "backoff_seconds": 2, "stable_seconds": 60}
        self.manifest = self.private("manifest.json", life.canonical(self.data))
        self.ops = FakeOperations()
        self.wall = 1700000000

    def private(self, name, raw):
        path = self.root / name
        path.write_bytes(raw)
        path.chmod(0o600)
        return path

    @staticmethod
    def seal(path, private):
        return {"sha256": life.digest(path.read_bytes()), "private": private}

    def policy(self, **changes):
        self.data.update(changes)
        self.manifest.write_bytes(life.canonical(self.data))
        return life.Policy(self.manifest)

    def guardian(self, **changes):
        return life.Guardian(self.policy(**changes), self.ops)

    def assertBlocked(self, code, call):
        with self.assertRaisesRegex(life.LifecycleError, "^" + code + "$"):
            call()
        self.assertEqual(len(self.ops.launches), 0)

    def update_worker(self, **changes):
        data = json.loads(self.worker.read_bytes())
        data.update(changes)
        self.worker.write_bytes(life.canonical(data))
        self.data["files"][str(self.worker)] = self.seal(self.worker, True)

    def paired_policy(self):
        data = json.loads(self.worker.read_bytes())
        data.pop("supervised_print_authorization_file", None)
        data.update(paired_print_confirmation=True, supervised_dispatch_authorize=True,
                    supervised_print_qualified=True, prepare_print_qualified=True,
                    review_observation_qualified=True,
                    enrolled_app_instance_id="33333333-3333-4333-8333-333333333333")
        self.worker.write_bytes(life.canonical(data))
        self.data["files"][str(self.worker)] = self.seal(self.worker, True)
        return self.policy(schema_version=3, startup_recovery="quarantine_pending",
                           actuation_policy="paired_print_only")

    def test_integrity_poll_cache_and_tamper(self):
        policy = self.policy()
        now = [100.0]
        with mock.patch.object(life.time, 'monotonic', side_effect=lambda: now[0]), \
             mock.patch.object(policy, 'verify', wraps=policy.verify) as verified:
            for second in range(0, 60, 2):
                now[0] = 100.0 + second
                policy.configuration()
            print('BE001 unchanged_2s_polls=30 verify_calls=', verified.call_count)
            self.assertEqual(verified.call_count, 2)
            self.helper.write_bytes(b'changed synthetic sealed file')
            now[0] += 2
            with self.assertRaisesRegex(life.LifecycleError, 'sealed_file_changed'):
                policy.configuration()
            self.assertEqual(verified.call_count, 3)

    def test_integrity_forced_interval_and_no_launch_after_tamper(self):
        policy = self.policy()
        now = [100.0]
        with mock.patch.object(life.time, 'monotonic', side_effect=lambda: now[0]), \
             mock.patch.object(policy, 'verify', wraps=policy.verify) as verified:
            policy.configuration()
            now[0] += 60
            policy.configuration()
            self.assertEqual(verified.call_count, 2)
            self.helper.write_bytes(b'changed synthetic sealed file')
            guardian = life.Guardian(policy, self.ops)
            with self.assertRaises(life.LifecycleError): guardian.step(100, self.wall)
            self.assertEqual(len(self.ops.launches), 0)

    def test_each_real_spawn_rechecks_the_complete_seal(self):
        policy = self.policy(allow_start=True)
        guardian = life.Guardian(policy, self.ops)
        with mock.patch.object(life.time, "monotonic", return_value=100.0),              mock.patch.object(policy, "verify", wraps=policy.verify) as verified:
            self.assertEqual(guardian.step(0, self.wall)["state"], "starting")
            self.assertEqual(verified.call_count, 2, "initial integrity check plus immediate launch recheck")
            self.ops.launches[0].returncode = 1
            guardian.step(1, self.wall)
            self.assertEqual(guardian.step(5, self.wall)["state"], "starting")
            self.assertEqual(len(self.ops.launches), 2)
            self.assertEqual(verified.call_count, 3, "every restart needs a complete integrity check")

    def test_integrity_interval_detects_changed_bytes_even_if_metadata_appears_unchanged(self):
        policy = self.policy()
        now = [100.0]
        with mock.patch.object(life.time, "monotonic", side_effect=lambda: now[0]):
            policy.configuration()
            prior = policy._verified_metadata
            self.helper.write_bytes(b"changed synthetic sealed file")
            with mock.patch.object(policy, "_metadata", return_value=prior):
                now[0] += 60
                with self.assertRaisesRegex(life.LifecycleError, "sealed_file_changed"):
                    policy.configuration()

    def test_cached_integrity_rejects_intermediate_symlink_replacement(self):
        nested = self.source / "nested"
        nested.mkdir()
        leaf = nested / "sealed.py"
        leaf.write_text("# synthetic nested file\n")
        self.data["source_files"][str(leaf)] = self.seal(leaf, False)
        policy = self.policy()
        policy.configuration()
        moved = self.source / "moved"
        nested.rename(moved)
        nested.symlink_to(moved, target_is_directory=True)
        with self.assertRaises(life.LifecycleError): policy.configuration()
        self.assertEqual(len(self.ops.launches), 0)

    def test_cached_configuration_checks_exact_consumed_bytes(self):
        policy = self.policy()
        policy.configuration()
        read = life.read_file
        def substitute(path, **kwargs):
            value = read(path, **kwargs)
            if str(path) == str(self.config): return value + b" "
            return value
        with mock.patch.object(life, "read_file", side_effect=substitute):
            with self.assertRaisesRegex(life.LifecycleError, "sealed_file_changed"):
                policy.configuration()
        self.assertEqual(len(self.ops.launches), 0)

    def test_slow_inspection_rechecks_due_integrity_before_return(self):
        policy = self.policy(poll_seconds=60)
        now = [100.0]
        with mock.patch.object(life.time, "monotonic", side_effect=lambda: now[0]):
            policy.configuration()
            now[0] = 148.0
            operations = life.MacOperations(policy)
            def slow_fake(*args, **kwargs):
                self.helper.write_bytes(b"changed synthetic sealed file")
                now[0] += 5.0
                return ""
            with mock.patch.object(operations, "run", side_effect=slow_fake):
                with self.assertRaisesRegex(life.LifecycleError, "sealed_file_changed"):
                    operations.listeners()
            self.assertEqual(now[0], 153.0)
            self.assertEqual(len(self.ops.launches), 0)

    def test_main_idle_deadline_rechecks_during_sixty_second_poll(self):
        self.policy(poll_seconds=60)
        now = [100.0]
        changed = [False]
        def sleep(delay):
            now[0] += delay
            if now[0] >= 149.0 and not changed[0]:
                changed[0] = True
                self.helper.write_bytes(b"changed synthetic sealed file")
        output = io.StringIO()
        with mock.patch.object(sys, "argv", ["guardian", "--manifest", str(self.manifest)]),              mock.patch.object(life, "MacOperations", return_value=self.ops),              mock.patch.object(life.time, "monotonic", side_effect=lambda: now[0]),              mock.patch.object(life.time, "sleep", side_effect=sleep),              mock.patch.object(life.signal, "signal"), contextlib.redirect_stdout(output):
            result = life.main()
        self.assertEqual(result, 2)
        self.assertTrue(changed[0])
        self.assertLessEqual(now[0], 150.25)
        self.assertIn("sealed_file_changed", output.getvalue())
        self.assertEqual(self.ops.launches, [])

    def test_mutable_state_churn_does_not_repeat_full_integrity_check(self):
        policy = self.policy()
        now = [100.0]
        marker = self.state / "synthetic-wal-marker"
        with mock.patch.object(life.time, "monotonic", side_effect=lambda: now[0]),              mock.patch.object(policy, "verify", wraps=policy.verify) as verified:
            for second in range(0, 60, 2):
                if second % 4: marker.unlink()
                else: marker.write_bytes(b"synthetic")
                now[0] = 100 + second
                policy.configuration()
            self.assertEqual(verified.call_count, 2)
            self.assertEqual(self.ops.launches, [])

    def test_source_root_addition_still_forces_immediate_rejection(self):
        policy = self.policy()
        with mock.patch.object(life.time, "monotonic", return_value=100.0):
            policy.configuration()
            (self.source / "extra.py").write_text("# unsealed synthetic source\n")
            with self.assertRaisesRegex(life.LifecycleError, "source_changed"):
                policy.configuration()

    def test_noncritical_resource_is_checked_on_schedule_and_before_spawn(self):
        resource = self.private("synthetic-resource", b"original")
        self.data["files"][str(resource)] = self.seal(resource, True)
        policy = self.policy(allow_start=True)
        now = [100.0]
        with mock.patch.object(life.time, "monotonic", side_effect=lambda: now[0]):
            policy.configuration()
            self.assertNotIn(str(resource), policy._critical_files)
            resource.write_bytes(b"changed!")
            now[0] += 2
            policy.configuration()
            guardian = life.Guardian(policy, self.ops)
            with self.assertRaisesRegex(life.LifecycleError, "sealed_file_changed"):
                guardian.step(0, self.wall)
            self.assertEqual(self.ops.launches, [])
            now[0] += 48
            with self.assertRaisesRegex(life.LifecycleError, "sealed_file_changed"):
                policy.configuration()

    def test_nested_source_addition_is_detected_by_scheduled_full_walk(self):
        nested = self.source / "nested"; nested.mkdir()
        leaf = nested / "sealed.py"; leaf.write_text("# sealed\n")
        self.data["source_files"][str(leaf)] = self.seal(leaf, False)
        policy = self.policy(); now = [100.0]
        with mock.patch.object(life.time, "monotonic", side_effect=lambda: now[0]):
            policy.configuration()
            (nested / "extra.py").write_text("# unsealed\n")
            now[0] += 2; policy.configuration()
            now[0] += 48
            with self.assertRaisesRegex(life.LifecycleError, "source_changed"):
                policy.configuration()

    def test_enabled_report_and_motion_qualification_are_critical(self):
        policy = self.paired_motion_policy()
        policy.configuration()
        self.assertIn(str(self.reader), policy._critical_files)
        self.assertIn(str(self.motion_qualification), policy._critical_files)
        self.reader.write_bytes(b"tampered synthetic helper")
        with self.assertRaises(life.LifecycleError): policy.configuration()
        self.assertEqual(self.ops.launches, [])

    def test_unsealed_bridge_uses_full_scan_fallback(self):
        self.paired_motion_policy()
        bridge = {"executable": "/private/bridge/studio-bambu-bridge", "executable_sha256": "a" * 64,
                  "plugin": "/private/plugins/libbambu_networking.dylib", "plugin_sha256": "b" * 64,
                  "root": "/private/bridge", "cert_dir": "/private/bridge/cert"}
        self.update_worker(bambu_bridge=bridge)
        policy = self.policy(); policy.configuration()
        self.assertEqual(policy._critical_files, frozenset(policy.data["files"]))
        self.assertEqual(self.ops.launches, [])

    def test_critical_bootstrap_rejects_mutation_between_snapshots(self):
        policy = self.policy()
        original = policy._metadata
        changed = [False]
        def metadata():
            if policy._critical_files is not None and not changed[0]:
                changed[0] = True
                self.helper.write_bytes(b"synthetic changed at bootstrap")
            return original()
        with mock.patch.object(policy, "_metadata", side_effect=metadata):
            with self.assertRaisesRegex(life.LifecycleError, "file_changed_during_read"):
                policy.configuration()
        self.assertTrue(changed[0])
        self.assertEqual(self.ops.launches, [])

    def test_paired_policy_admits_without_grant_authority_and_preserves_history(self):
        before = (self.state / "jobs.sqlite3").read_bytes()
        grant = self.grant.read_bytes()
        self.paired_policy().admission(self.wall)
        self.assertNotIn("supervised_print_authorization_file", json.loads(self.worker.read_bytes()))
        self.assertEqual((self.state / "jobs.sqlite3").read_bytes(), before)
        self.assertEqual(self.grant.read_bytes(), grant)

    def test_paired_policy_requires_exact_qualifications_and_enrollment(self):
        self.paired_policy()
        original = self.worker.read_bytes()
        cases = [(key, value) for key in ("paired_print_confirmation", "supervised_dispatch_authorize",
                 "supervised_print_qualified", "prepare_print_qualified", "review_observation_qualified")
                 for value in (False, 1, None)]
        cases += [("enrolled_app_instance_id", v) for v in (None, "bad", 1)]
        cases += [("supervised_print_authorization_file", str(self.grant))]
        for key, value in cases:
            with self.subTest(key=key, value=value):
                self.worker.write_bytes(original)
                self.update_worker(**{key: value})
                self.assertBlocked("unqualified_worker", lambda: self.policy().configuration())

    def test_paired_policy_cannot_be_downgraded_or_mixed(self):
        self.paired_policy()
        original = dict(self.data)
        cases = [{"schema_version": 1}, {"schema_version": 2}, {"schema_version": True},
                 {"actuation_policy": None}, {"actuation_policy": "all_commands"},
                 {"startup_recovery": "replay"}]
        for changes in cases:
            with self.subTest(changes=changes):
                self.data = dict(original)
                self.assertBlocked("invalid_manifest", lambda: self.policy(**changes))
        for schema in (1, 2):
            self.data = {k: v for k, v in original.items() if k not in ("actuation_policy", "startup_recovery")}
            self.data["schema_version"] = schema
            if schema == 2: self.data["startup_recovery"] = "quarantine_pending"
            self.assertBlocked("unqualified_worker", lambda: self.policy().configuration())

    def paired_motion_policy(self, targets=("xPlus1",)):
        self.paired_policy()
        self.reader = self.private("report-reader", b"synthetic report helper; never executed")
        self.motion_app = self.root / "SyntheticStudio.app"
        self.motion_app.mkdir(exist_ok=True)
        connect_app = self.root / "SyntheticConnect.app"; connect_app.mkdir(exist_ok=True)
        stage = self.root / "stage"; stage.mkdir(mode=0o700, exist_ok=True)
        self.motion_state = self.root / "motion-state"
        self.motion_state.mkdir(mode=0o700, exist_ok=True)
        # Startup metadata only. The real worker independently validates the
        # entire signed-app layout before input; this is not a qualified layout.
        qualification = {"schemaVersion": 1, "qualificationID": "44444444-4444-4444-8444-444444444444",
            "approvedForInput": True, "applicationVersion": "02.08.02.61", "windowWidth": 1598, "windowHeight": 965,
            "targets": [{"key": target} for target in targets],
            "serialNavigation": {key: {} for key in ("updateBounds", "updatePoint", "statusBounds", "statusPoint", "serialBounds")}}
        if "home" in targets: qualification["homeDialog"] = {}  # Header only; not real worker geometry.
        self.motion_qualification = self.private("motion-qualification.json", life.canonical(qualification))
        self.update_worker(application=str(connect_app), stage_root=str(stage), printer_id="synthetic-printer",
            printer_label="Synthetic printer", expectedPrinterSerial="SYNTHETIC12345",
            reports={"enabled": True, "executable": str(self.reader), "executable_sha256": life.digest(self.reader.read_bytes()),
                     "host": "192.168.1.9", "request_initial_status": False},
            motion={"enabled": True, "application": str(self.motion_app), "qualification_path": str(self.motion_qualification),
                    "qualification_sha256": life.digest(self.motion_qualification.read_bytes()), "state_root": str(self.motion_state)})
        for path in (self.reader, self.motion_qualification):
            self.data["files"][str(path)] = self.seal(path, True)
        return self.policy(schema_version=4, actuation_policy="paired_print_and_motion")

    def motion_status(self, active=("xPlus1",)):
        stamp = datetime.datetime.fromtimestamp(self.wall, datetime.timezone.utc).isoformat().replace("+00:00", "Z")
        actions = {"home"} | {axis + sign + str(step) for axis in "xyz" for sign in ("Minus", "Plus") for step in (1, 10)}
        serial = life.digest(b"SYNTHETIC12345")
        return {"api_version": 1, "controller_id": self.controller,
            "capabilities": {"jog": bool(set(active) - {"home"}), "home": "home" in active,
                "ams_dry_start": False, "ams_dry_stop": False, "print": False, "set_chamber_light": False,
                "refresh_status": True, "prepare_print": True, "supervised_print_check": True,
                "supervised_dispatch_authorize": True, "paired_print_confirmation": True},
            "worker": {"connected": True, "heartbeat_age_seconds": 0},
            "printer": {"id": "synthetic-printer", "state": "unknown", "observed_at": stamp, "cloud_connected": None,
                "identity": {"schema_version": 1, "serial_sha256": serial, "source": "connect_selected_device_ui"}},
            "motion_control": {"schema_version": 1, "printer_id": "synthetic-printer", "serial_sha256": serial,
                "adapter_session_id": "55555555-5555-4555-8555-555555555555", "provider_id": "66666666-6666-4666-8666-666666666666",
                "snapshot_id": "77777777-7777-4777-8777-777777777777", "selection_generation": 0, "hardware_generation": 0,
                "revision": 1, "observed_at": stamp, "home_flags": 7, "idle": True, "upgrading": False,
                "actions": {key: key in active for key in actions}}}

    def healthy_motion(self, policy, status):
        requests = []
        certificate = ssl.PEM_cert_to_DER_cert(self.cert_bytes.decode())
        class Connection:
            sock = None
            def connect(self):
                self.sock = mock.Mock(); self.sock.getpeercert.return_value = certificate
            def request(self, method, path, **kwargs):
                requests.append((method, path)); self.path = path
            def getresponse(self):
                response = mock.Mock(status=200)
                value = status if self.path == "/v1/status" else {"api_version": 1, "controller_id": policy.data["controller_id"]}
                response.read.return_value = life.canonical(value)
                return response
            def close(self):
                pass
        with mock.patch.object(life.ssl, "VERIFY_X509_PARTIAL_CHAIN", 0x80000, create=True), \
                mock.patch.object(life.http.client, "HTTPSConnection", return_value=Connection()), \
                mock.patch.object(life.time, "time", return_value=self.wall):
            try:
                return life.MacOperations(policy).healthy(json.loads(self.config.read_bytes()))
            finally:
                self.assertEqual(requests, [("GET", "/v1/health"), ("GET", "/v1/status")])

    def test_motion_policy_preserves_original_job_and_paired_authority_boundaries(self):
        before = (self.state / "jobs.sqlite3").read_bytes(); grant = self.grant.read_bytes()
        policy = self.paired_motion_policy(); policy.admission(self.wall)
        self.assertEqual(policy.motion_policy["targets"], frozenset({"xPlus1"}))
        self.assertEqual(policy.motion_policy["serial_sha256"], life.digest(b"SYNTHETIC12345"))
        self.assertEqual((self.state / "jobs.sqlite3").read_bytes(), before)
        self.assertEqual(self.grant.read_bytes(), grant); self.assertEqual(self.ops.launches, [])
        self.assertNotIn("supervised_print_authorization_file", json.loads(self.worker.read_bytes()))

    def test_motion_policy_validates_in_real_isolated_standalone_guardian_mode(self):
        self.paired_motion_policy()
        code = "import runpy,sys; g=runpy.run_path(sys.argv[1],run_name='sealed_guardian_test'); p=g['Policy'](sys.argv[2]); p.configuration(); print('validated')"
        result = subprocess.run([sys.executable, "-I", "-S", "-B", "-c", code, str(Path(life.__file__).resolve()), str(self.manifest)],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=10, text=True,
            env={"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "PYTHONDONTWRITEBYTECODE": "1"})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "validated\n"); self.assertEqual(result.stderr, "")
        self.assertEqual(self.ops.launches, [])

    def test_motion_policy_cannot_mix_with_legacy_manifest_policy(self):
        self.paired_motion_policy(); original = copy.deepcopy(self.data)
        for changes in ({"schema_version": 3}, {"actuation_policy": "paired_print_only"},
                        {"schema_version": True}, {"startup_recovery": "replay"}):
            self.data = copy.deepcopy(original)
            self.assertBlocked("invalid_manifest", lambda: self.policy(**changes))
        self.data = original
        self.assertBlocked("unqualified_worker", lambda: self.policy(schema_version=3, actuation_policy="paired_print_only").configuration())

    def test_motion_policy_requires_enabled_reports_motion_and_preserved_print_enrollment(self):
        self.paired_motion_policy(); original = json.loads(self.worker.read_bytes())
        cases = [("reports", None), ("reports", {"enabled": False}), ("motion", {"enabled": False}),
                 ("expectedPrinterSerial", "bad"), ("motion", {"enabled": 1}),
                 ("paired_print_confirmation", False), ("enrolled_app_instance_id", "bad")]
        for key, value in cases:
            with self.subTest(key=key, value=value):
                self.worker.write_bytes(life.canonical(original)); self.update_worker(**{key: value})
                with self.assertRaises(life.LifecycleError): self.policy().configuration()
        self.assertEqual(self.ops.launches, [])

    def test_motion_policy_rejects_unsealed_or_mismatched_helpers_qualification_and_private_state(self):
        self.paired_motion_policy(); original = copy.deepcopy(self.data)
        for path in (self.reader, self.motion_qualification):
            self.data = copy.deepcopy(original); del self.data["files"][str(path)]
            self.assertBlocked("unsealed_motion_file", lambda: self.policy().configuration())
        self.data = copy.deepcopy(original)
        worker = json.loads(self.worker.read_bytes()); motion = dict(worker["motion"]); motion["qualification_sha256"] = "a" * 64
        self.update_worker(motion=motion)
        self.assertBlocked("unsealed_motion_file", lambda: self.policy().configuration())
        self.worker.write_bytes(life.canonical(worker)); self.data = copy.deepcopy(original)
        self.motion_state.chmod(0o755)
        self.assertBlocked("unsafe_private_directory", lambda: self.policy().configuration())

    def test_motion_policy_rejects_extra_configuration_authority_or_unqualified_targets(self):
        self.paired_motion_policy(); worker = json.loads(self.worker.read_bytes())
        for field, key, value in [("reports", "credential_source", "file"), ("reports", "serial", "OTHER123456"),
                                  ("motion", "approved", True), ("reports", "host", "8.8.8.8")]:
            self.worker.write_bytes(life.canonical(worker)); changed = dict(worker[field]); changed[key] = value
            self.update_worker(**{field: changed})
            self.assertBlocked("unqualified_motion_configuration", lambda: self.policy().configuration())
        for changes in ({"unknown_authority": True}, {"stage_root": None}):
            self.worker.write_bytes(life.canonical(worker)); self.update_worker(**changes)
            self.assertBlocked("unqualified_motion_configuration", lambda: self.policy().configuration())
        self.worker.write_bytes(life.canonical(worker)); self.data["files"][str(self.worker)] = self.seal(self.worker, True)
        qualification = json.loads(self.motion_qualification.read_bytes()); qualification["targets"] = [{"key": "extrude"}]
        self.motion_qualification.write_bytes(life.canonical(qualification))
        self.data["files"][str(self.motion_qualification)] = self.seal(self.motion_qualification, True)
        changed = dict(worker["motion"]); changed["qualification_sha256"] = life.digest(self.motion_qualification.read_bytes()); self.update_worker(motion=changed)
        self.assertBlocked("unqualified_motion_configuration", lambda: self.policy().configuration())

    def test_motion_policy_accepts_only_exact_read_only_bambu_bridge_section(self):
        self.paired_motion_policy(); worker = json.loads(self.worker.read_bytes())
        good = {"executable": "/private/bridge/studio-bambu-bridge", "executable_sha256": "a" * 64,
                "plugin": "/private/plugins/libbambu_networking.dylib", "plugin_sha256": "b" * 64,
                "root": "/private/bridge", "cert_dir": "/private/bridge/cert"}
        self.update_worker(bambu_bridge=good)
        self.policy().configuration()
        for bad in ({**good, "commands": True}, {k: v for k, v in good.items() if k != "root"},
                    {**good, "plugin": "relative.dylib"}, {**good, "plugin_sha256": "B" * 64}, {**good, "root": 1}, "x"):
            with self.subTest(bad=bad):
                self.worker.write_bytes(life.canonical(worker)); self.update_worker(bambu_bridge=bad)
                self.assertBlocked("unqualified_motion_configuration", lambda: self.policy().configuration())
        self.assertEqual(self.ops.launches, [])

    def test_camera_qualification_requires_the_existing_enabled_sealed_helper(self):
        self.paired_motion_policy()
        worker = self.worker.read_bytes()
        helper_sha = life.digest(self.reader.read_bytes())
        link = {"enabled": True, "executable": str(self.reader), "executable_sha256": helper_sha, "root": str(self.root)}
        jobs = (self.state / "jobs.sqlite3").read_bytes()
        cases = [(helper_sha, link, True), (True, link, False), ("F" * 64, link, False),
                 ("0" * 64, link, False), (helper_sha, {**link, "enabled": False}, False),
                 (helper_sha, None, False)]
        for pin, selected, accepted in cases:
            with self.subTest(pin=pin, helper=selected):
                self.worker.write_bytes(worker)
                change = {"camera_h264_qualified_sha256": pin}
                if selected is not None: change["lan_print"] = selected
                self.update_worker(**change)
                if accepted: self.policy().configuration()
                else:
                    self.assertBlocked("unqualified_camera_configuration", lambda: self.policy().configuration())
                self.assertEqual((self.state / "jobs.sqlite3").read_bytes(), jobs)
        self.assertEqual(self.ops.launches, [])

    def test_motion_policy_seals_optional_bounded_report_refresh_without_new_authority(self):
        self.paired_motion_policy(); worker = json.loads(self.worker.read_bytes())
        for interval in (3, 10, 300):
            reports = {**worker["reports"], "request_initial_status": True, "status_refresh_seconds": interval}
            self.update_worker(reports=reports)
            self.policy().configuration()
        for interval, initial in ((2, True), (301, True), (True, True), (3.0, True), (3, False)):
            reports = {**worker["reports"], "request_initial_status": initial, "status_refresh_seconds": interval}
            self.update_worker(reports=reports)
            self.assertBlocked("unqualified_motion_configuration", lambda: self.policy().configuration())
        self.assertEqual(self.ops.launches, [])

    def test_three_second_motion_report_admission_and_omitted_default_preserve_history(self):
        policy = self.paired_motion_policy()
        original_worker = self.worker.read_bytes()
        before = (self.state / "jobs.sqlite3").read_bytes()
        policy.admission(self.wall)
        self.assertEqual(self.worker.read_bytes(), original_worker)
        worker = json.loads(original_worker)
        self.assertNotIn("status_refresh_seconds", worker["reports"])
        self.assertFalse(worker["reports"]["request_initial_status"])
        reports = {**worker["reports"], "request_initial_status": True, "status_refresh_seconds": 3}
        self.update_worker(reports=reports)
        self.policy().admission(self.wall)
        self.assertEqual((self.state / "jobs.sqlite3").read_bytes(), before)
        self.update_worker(reports={**reports, "status_refresh_seconds": 2})
        self.assertBlocked("unqualified_motion_configuration", lambda: self.policy().admission(self.wall))
        self.assertEqual((self.state / "jobs.sqlite3").read_bytes(), before)
        self.assertEqual(self.ops.launches, [])

    def test_motion_health_accepts_only_sealed_targets_and_never_requires_fabricated_cloud(self):
        policy = self.paired_motion_policy(); policy.configuration()
        status = self.motion_status()
        self.assertTrue(self.healthy_motion(policy, status)); self.assertIsNone(status["printer"]["cloud_connected"])
        for action in ("xMinus1", "xPlus10", "home"):
            with self.subTest(action=action):
                with self.assertRaisesRegex(life.LifecycleError, "physical_capability_enabled"):
                    self.healthy_motion(policy, self.motion_status((action,)))
        for capability in ("print", "ams_dry_start", "ams_dry_stop", "set_chamber_light", "future_heater_control"):
            changed = copy.deepcopy(status); changed["capabilities"][capability] = True
            with self.assertRaisesRegex(life.LifecycleError, "physical_capability_enabled"):
                self.healthy_motion(policy, changed)

        home_policy = self.paired_motion_policy(targets=("home",)); home_policy.configuration()
        home_status = self.motion_status(("home",)); home_status["motion_control"]["home_flags"] = None
        self.assertTrue(self.healthy_motion(home_policy, home_status))

    def test_motion_health_missing_reports_is_healthy_but_advertised_stale_or_mismatched_motion_is_not(self):
        policy = self.paired_motion_policy(); policy.configuration()
        unavailable = self.motion_status(()); unavailable["motion_control"] = None
        self.assertTrue(self.healthy_motion(policy, unavailable))
        cases = [("motion_control", "serial_sha256", "b" * 64), ("motion_control", "idle", False),
                 ("motion_control", "upgrading", True), ("motion_control", "home_flags", 0),
                 ("motion_control", "selection_generation", 2**53), ("motion_control", "observed_at", "2020-01-01T00:00:00Z"),
                 ("motion_control", "observed_at", "bad"), ("worker", "heartbeat_age_seconds", 16),
                 ("printer", "state", "printing")]
        for field, key, value in cases:
            changed = self.motion_status(); changed[field][key] = value
            with self.subTest(field=field, key=key):
                with self.assertRaisesRegex(life.LifecycleError, "physical_capability_enabled"):
                    self.healthy_motion(policy, changed)
        changed = self.motion_status(); changed["printer"]["identity"]["serial_sha256"] = "b" * 64
        with self.assertRaisesRegex(life.LifecycleError, "physical_capability_enabled"):
            self.healthy_motion(policy, changed)

    def test_legacy_health_still_rejects_motion_even_with_a_matching_motion_report(self):
        for schema in (1, 2, 3):
            self.data.pop("actuation_policy", None); self.data.pop("startup_recovery", None)
            if schema == 3: policy = self.paired_policy()
            else: policy = self.policy(schema_version=schema, **({"startup_recovery": "quarantine_pending"} if schema == 2 else {}))
            status = self.motion_status(); status["capabilities"]["paired_print_confirmation"] = schema == 3
            with self.assertRaisesRegex(life.LifecycleError, "physical_capability_enabled"):
                self.healthy_motion(policy, status)

    def test_adopts_healthy_exact_listener_without_launch(self):
        self.ops.pids = [17]
        guard = self.guardian(allow_start=True)
        self.assertEqual(guard.step(0, self.wall), {"state": "observing", "start_attempts": 0, "adopted": True})
        self.assertEqual(self.ops.health_calls, 1)
        self.assertEqual(self.ops.launches, [])

    def test_os_inspection_timeout_never_becomes_absence_or_logs_private_output(self):
        timeout = subprocess.TimeoutExpired(["private argument"], 5, output="PRIVATE", stderr="SECRET")
        with mock.patch.object(life.subprocess, "run", side_effect=timeout):
            with self.assertRaises(life.ProcessInspectionDeferred) as caught:
                life.MacOperations.run(["/usr/sbin/lsof"], absence=True)
        self.assertEqual(str(caught.exception), "")

    def test_observation_timeouts_at_each_admission_boundary_never_launch(self):
        cases = [("listeners", [life.ProcessInspectionDeferred()], []),
                 ("identity", [life.ProcessInspectionDeferred()], [17]),
                 ("listeners", [[17], life.ProcessInspectionDeferred()], [17]),
                 ("pending_server", [life.ProcessInspectionDeferred()], []),
                 ("listeners", [[], life.ProcessInspectionDeferred()], []),
                 ("pending_server", [False, life.ProcessInspectionDeferred()], [])]
        for operation, responses, pids in cases:
            with self.subTest(operation=operation, position=len(responses)):
                self.ops = FakeOperations(); self.ops.pids = pids
                guard = self.guardian(allow_start=True)
                guard.attempts = 2; guard.stable_since = 0; guard.missing_since = 0
                with mock.patch.object(self.ops, operation, side_effect=responses):
                    self.assertEqual(guard.step(100, self.wall), {
                        "state": "observation_deferred", "code": "process_inspection_timed_out", "start_attempts": 2})
                self.assertIsNone(guard.stable_since); self.assertIsNone(guard.missing_since)
                self.assertEqual(self.ops.launches, [])

    def test_repeated_observation_timeout_preserves_owned_child_attempts_and_identity(self):
        self.ops.pids = [17]
        guard = self.guardian(allow_start=True)
        guard.step(0, self.wall)
        original = guard.last_identity
        child = FakeChild(); guard.child = child; guard.attempts = 2; guard.next_attempt = 77
        with mock.patch.object(self.ops, "listeners", side_effect=life.ProcessInspectionDeferred()):
            for now in [30, 60, 90]:
                self.assertEqual(guard.step(now, self.wall)["start_attempts"], 2)
                self.assertIs(guard.child, child); self.assertEqual(guard.last_identity, original)
                self.assertEqual(guard.next_attempt, 77)
        self.assertEqual(guard.step(100, self.wall)["state"], "observing")
        self.assertEqual(guard.attempts, 2)
        self.ops.process_identity = (17, "changed", "sealed argv", "sealed cwd")
        self.assertBlocked("process_identity_changed", lambda: guard.step(101, self.wall))

    def test_main_retries_deferred_observation_and_once_exits_nonzero(self):
        self.policy()
        deferred = {"state": "observation_deferred", "code": "process_inspection_timed_out", "start_attempts": 0}
        def step(guard, now, wall):
            if not getattr(guard, "observed_deferred", False):
                guard.observed_deferred = True
                return deferred
            guard.stop()
            return {"state": "stopped", "start_attempts": 0}
        for once in [False, True]:
            output = io.StringIO()
            with mock.patch.object(sys, "argv", ["guardian", "--manifest", str(self.manifest)] + (["--once"] if once else [])), \
                 mock.patch.object(life.Guardian, "step", step), \
                 mock.patch.object(life.time, "sleep"), contextlib.redirect_stdout(output):
                self.assertEqual(life.main(), 3 if once else 0)
            self.assertIn("observation_deferred", output.getvalue())

    def test_observation_only_never_starts_absent_server(self):
        self.assertEqual(self.guardian().step(0, self.wall)["state"], "server_absent_observation_only")
        self.assertEqual(self.ops.launches, [])

    def test_opt_in_absent_server_starts_once_then_waits(self):
        guard = self.guardian(allow_start=True)
        self.assertEqual(guard.step(0, self.wall)["state"], "starting")
        self.assertEqual(guard.step(1, self.wall)["state"], "waiting_for_existing_server")
        self.assertEqual(len(self.ops.launches), 1)

    def test_existing_slow_start_prevents_duplicate(self):
        self.ops.pending = True
        guard = self.guardian(allow_start=True)
        self.assertEqual(guard.step(0, self.wall)["state"], "waiting_for_existing_server")
        self.assertBlocked("server_start_not_ready", lambda: guard.step(10, self.wall))

    def test_unhealthy_listener_is_never_killed_or_replaced(self):
        self.ops.pids, self.ops.health_error = [17], "endpoint_unavailable"
        self.assertBlocked("endpoint_unavailable", lambda: self.guardian(allow_start=True).step(0, self.wall))

    def test_later_controls_or_network_timeout_preserve_existing_process_without_restart(self):
        self.ops.pids = [17]
        guard = self.guardian(allow_start=True)
        self.ops.health_error = "physical_capability_enabled"
        result = guard.step(0, self.wall)
        self.assertEqual(result["code"], "physical_capability_enabled")
        self.assertEqual(result["state"], "observing_existing_runtime")
        self.ops.healthy = mock.Mock(side_effect=TimeoutError("not logged"))
        self.assertEqual(guard.step(1, self.wall)["code"], "endpoint_temporarily_unavailable")
        self.ops.healthy = mock.Mock(return_value=True)
        self.assertEqual(guard.step(2, self.wall)["state"], "observing")
        self.assertEqual(self.ops.launches, [])

    def test_rotating_expired_grant_allows_safe_restart_without_resealing_config(self):
        guard = self.guardian(allow_start=True)
        self.grant.write_bytes(life.canonical({"expires_at": "2099-01-01T00:00:00Z"}))
        self.assertEqual(guard.step(0, self.wall)["code"], "owner_authority_active")
        self.grant.write_bytes(life.canonical({"expires_at": "2020-02-01T00:00:00Z"}))
        self.assertEqual(guard.step(1, self.wall)["state"], "starting")
        self.assertEqual(len(self.ops.launches), 1)

    def test_unknown_listener_blocks(self):
        self.ops.pids = [999]
        self.assertBlocked("foreign_listener", lambda: self.guardian(allow_start=True).step(0, self.wall))

    def test_multiple_listeners_block(self):
        self.ops.pids = [17, 18]
        self.assertBlocked("multiple_listeners", lambda: self.guardian(allow_start=True).step(0, self.wall))

    def test_pid_reuse_is_not_adoption(self):
        self.ops.pids = [17]
        guard = self.guardian()
        guard.step(0, self.wall)
        self.ops.process_identity = (17, "start2", "sealed argv", "sealed cwd")
        self.assertBlocked("process_identity_changed", lambda: guard.step(1, self.wall))

    def test_identity_change_during_health_probe_blocks(self):
        self.ops.pids = [17]
        def changed(_):
            self.ops.process_identity = (17, "new", "sealed argv", "sealed cwd")
            return True
        self.ops.healthy = changed
        self.assertBlocked("process_identity_changed", lambda: self.guardian().step(0, self.wall))

    def test_crash_recovery_backs_off_and_caps_attempts(self):
        guard = self.guardian(allow_start=True)
        guard.step(0, self.wall)
        for index, died_at, resumed_at in ((0, 1, 3), (1, 4, 8)):
            self.ops.launches[index].returncode = 1
            self.assertEqual(guard.step(died_at, self.wall)["state"], "backoff")
            self.assertEqual(guard.step(resumed_at, self.wall)["state"], "starting")
        self.ops.launches[2].returncode = 1
        with self.assertRaisesRegex(life.LifecycleError, "start_attempt_limit"):
            guard.step(9, self.wall)
        self.assertEqual(len(self.ops.launches), 3)

    def test_launch_exception_is_redacted_and_delayed(self):
        self.ops.launch_error = True
        guard = self.guardian(allow_start=True)
        self.assertEqual(guard.step(0, self.wall), {"state": "start_failed", "start_attempts": 1})
        self.assertEqual(guard.step(1, self.wall)["state"], "backoff")
        self.assertNotIn("SYNTHETIC_SECRET", json.dumps(guard.step(2, self.wall)))

    def test_stable_runtime_resets_attempt_counter_only_after_window(self):
        guard = self.guardian(allow_start=True)
        guard.step(0, self.wall)
        self.ops.pids = [17]
        self.assertEqual(guard.step(1, self.wall)["start_attempts"], 1)
        self.assertEqual(guard.step(60, self.wall)["start_attempts"], 1)
        self.assertEqual(guard.step(61, self.wall)["start_attempts"], 0)

    def test_stop_does_not_poll_signal_or_kill_adopted_or_owned_server(self):
        for owns_child in (False, True):
            guard = self.guardian(allow_start=owns_child)
            self.ops.pids = [] if owns_child else [17]
            guard.step(0, self.wall)
            guard.stop()
            self.assertEqual(guard.step(1, self.wall)["state"], "stopped")
            if owns_child:
                self.assertIsNone(self.ops.launches[-1].poll())

    def test_manifest_tampering_blocks(self):
        guard = self.guardian()
        self.manifest.write_bytes(self.manifest.read_bytes() + b"\n")
        self.assertBlocked("manifest_changed", lambda: guard.step(0, self.wall))

    def test_added_or_removed_source_blocks(self):
        guard = self.guardian()
        (self.source / "injected.py").write_text("# not sealed\n")
        self.assertBlocked("source_changed", lambda: guard.step(0, self.wall))

    def test_modified_source_blocks(self):
        guard = self.guardian()
        (self.source / "stub.py").write_text("# changed\n")
        self.assertBlocked("sealed_file_changed", lambda: guard.step(0, self.wall))

    def test_config_helper_interpreter_key_grant_drift_block(self):
        for path in (self.config, self.worker, self.helper, self.interpreter, self.key):
            with self.subTest(file=path.name):
                guard = self.guardian()
                before = path.read_bytes()
                path.write_bytes(before + b"\n")
                self.assertBlocked("sealed_file_changed", lambda: guard.step(0, self.wall))
                path.write_bytes(before)

    def test_symlink_and_hardlink_private_config_block(self):
        target = self.private("target.json", self.config.read_bytes())
        self.config.unlink()
        self.config.symlink_to(target)
        self.assertBlocked("invalid_path", lambda: self.policy())
        self.config.unlink()
        os.link(target, self.config)
        self.assertBlocked("unsafe_file", lambda: self.guardian().step(0, self.wall))

    def test_world_readable_private_configuration_blocks(self):
        guard = self.guardian()
        self.config.chmod(0o644)
        self.assertBlocked("unsafe_file", lambda: guard.step(0, self.wall))

    def test_unsafe_private_directory_blocks(self):
        guard = self.guardian()
        self.state.chmod(0o755)
        self.assertBlocked("unsafe_private_directory", lambda: guard.step(0, self.wall))

    def test_active_owner_grant_defers_restart_without_interrupting_healthy_adoption(self):
        self.grant.write_bytes(life.canonical({"expires_at": "2099-01-01T00:00:00Z"}))
        guard = self.guardian(allow_start=True)
        self.assertEqual(guard.step(0, self.wall), {"state": "restart_deferred", "code": "owner_authority_active", "start_attempts": 0})
        self.ops.pids = [17]
        self.assertEqual(guard.step(1, self.wall)["state"], "observing")
        self.assertEqual(self.ops.launches, [])

    def test_pending_accepted_claimed_running_work_blocks(self):
        for state in ("accepted", "awaiting_execution", "running"):
            with self.subTest(state=state):
                db = sqlite3.connect(self.state / "jobs.sqlite3")
                db.execute("INSERT OR REPLACE INTO jobs VALUES('pending','prepare_print',?,'{}',NULL)", (state,))
                db.commit(); db.close()
                guard = self.guardian(allow_start=True)
                self.assertEqual(guard.step(0, self.wall), {"state": "restart_deferred", "code": "pending_work", "start_attempts": 0})
                self.ops.pids = [17]
                self.assertEqual(guard.step(1, self.wall)["state"], "observing")
                self.ops.pids = []
                self.assertEqual(self.ops.launches, [])

    def test_original_job_payload_status_or_disappearance_blocks(self):
        guard = self.guardian()
        db = sqlite3.connect(self.state / "jobs.sqlite3")
        db.execute("UPDATE jobs SET parameters='changed'")
        db.commit(); db.close()
        self.assertEqual(guard.step(0, self.wall)["code"], "original_job_changed")
        self.assertEqual(self.ops.launches, [])

    def test_read_only_adoption_leaves_database_and_original_bytes_unchanged(self):
        db_path = self.state / "jobs.sqlite3"
        before = db_path.read_bytes()
        self.ops.pids = [17]
        self.guardian().step(0, self.wall)
        self.assertEqual(before, db_path.read_bytes())

    def test_certificate_pin_mismatch_blocks(self):
        self.assertBlocked("certificate_changed", lambda: self.guardian(certificate_pin="0" * 64).step(0, self.wall))

    def test_new_lamp_qualification_is_not_admitted(self):
        self.update_worker(lamp_control_qualified=True)
        self.assertBlocked("unqualified_worker", lambda: self.guardian().step(0, self.wall))

    def test_unsealed_helper_is_not_admitted(self):
        self.update_worker(executable="/unsealed/printer/helper")
        self.assertBlocked("unqualified_worker", lambda: self.guardian().step(0, self.wall))

    def test_invalid_manifest_rejects_broad_bind_bool_numbers_unknown_fields(self):
        baseline = dict(self.data)
        for change in ({"bind": "0.0.0.0"}, {"bind": "8.8.8.8"}, {"port": True}, {"allow_start": 1}, {"unknown": "value"}):
            with self.subTest(change=change):
                self.data = dict(baseline)
                with self.assertRaises(life.LifecycleError):
                    self.policy(**change)

    def test_duplicate_json_keys_and_nan_rejected(self):
        for raw in (b'{"same":1,"same":2}', b'{"number":NaN}'):
            self.assertBlocked("invalid_json", lambda: life.json_object(raw))

    def test_guard_race_rechecks_before_start(self):
        guard = self.guardian(allow_start=True)
        self.ops.listeners = mock.Mock(side_effect=[[], [99]])
        self.assertBlocked("runtime_changed_before_start", lambda: guard.step(0, self.wall))

    def test_launcher_uses_exact_argv_minimal_environment_no_shell(self):
        policy = self.policy()
        with mock.patch.dict(os.environ, {"PYTHONINSPECT": "1", "DYLD_INSERT_LIBRARIES": "secret", "PYTHONPATH": "foreign"}):
            with mock.patch.object(life.subprocess, "Popen") as launch:
                life.MacOperations(policy).launch()
        args, kwargs = launch.call_args
        self.assertEqual(args[0], policy.argv)
        self.assertEqual(kwargs["cwd"], self.source)
        self.assertTrue(kwargs["start_new_session"])
        self.assertNotIn("shell", kwargs)
        self.assertNotIn("PYTHONINSPECT", kwargs["env"])
        self.assertNotIn("DYLD_INSERT_LIBRARIES", kwargs["env"])
        self.assertEqual(kwargs["env"]["PYTHONPATH"], str(self.source))

    def test_cli_errors_do_not_include_paths_tokens_or_exception_text(self):
        output = io.StringIO()
        with mock.patch.object(sys, "argv", ["lifecycle", "--manifest", str(self.manifest), "--once"]):
            with mock.patch.object(life, "Policy", side_effect=OSError("SYNTHETIC_SECRET_DO_NOT_LOG")):
                with contextlib.redirect_stdout(output):
                    result = life.main()
        self.assertEqual(result, 2)
        self.assertEqual(json.loads(output.getvalue()), {"state": "blocked", "code": "runtime_verification_failed"})
        self.assertNotIn(str(self.root), output.getvalue())

    def test_real_fake_child_crash_and_restart_stop_preserves_child(self):
        children = []
        def launch():
            child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"],
                                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            children.append(child)
            return child
        self.ops.launch = launch
        guard = self.guardian(allow_start=True)
        try:
            self.assertEqual(guard.step(0, self.wall)["state"], "starting")
            children[0].terminate(); children[0].wait(timeout=3)
            self.assertEqual(guard.step(1, self.wall)["state"], "backoff")
            self.assertEqual(guard.step(3, self.wall)["state"], "starting")
            self.assertEqual(len(children), 2)
            guard.stop()
            self.assertEqual(guard.step(4, self.wall)["state"], "stopped")
            self.assertIsNone(children[1].poll())
        finally:
            # Test harness only: these are the exact synthetic sleepers it owns,
            # never any controller/worker/Studio/Connect process.
            for child in children:
                if child.poll() is None:
                    child.terminate(); child.wait(timeout=3)

    def test_mac_process_identity_requires_exact_command_cwd_and_start(self):
        policy = self.policy()
        ops = life.MacOperations(policy)
        expected = " ".join(policy.argv)
        started = "Thu Oct 15 01:00:00 2026"
        self.assertEqual(len(started), 24)
        with mock.patch.object(ops, "run", side_effect=[started + " " + expected, "p17\nn" + str(self.source)]):
            self.assertEqual(ops.identity(17), (17, started, expected, str(self.source)))
        with mock.patch.object(ops, "run", side_effect=[started + " " + expected + " --changed", "p17\nn" + str(self.source)]):
            with self.assertRaisesRegex(life.LifecycleError, "foreign_listener"):
                ops.identity(17)
        with mock.patch.object(ops, "run", side_effect=[started + " " + expected, "p17\nn/foreign/cwd"]):
            with self.assertRaisesRegex(life.LifecycleError, "foreign_listener"):
                ops.identity(17)

    def test_other_server_using_same_private_state_blocks_even_before_listening(self):
        policy = self.policy()
        ops = life.MacOperations(policy)
        other = " ".join(policy.argv).replace("--port 9443", "--port 9444")
        with mock.patch.object(ops, "run", return_value="17 " + other):
            with self.assertRaisesRegex(life.LifecycleError, "conflicting_server_process"):
                ops.pending_server()

    def test_missing_source_and_missing_original_job_block(self):
        guard = self.guardian()
        (self.source / "stub.py").unlink()
        self.assertBlocked("source_changed", lambda: guard.step(0, self.wall))
        (self.source / "stub.py").write_text("# sealed synthetic source\n")
        db = sqlite3.connect(self.state / "jobs.sqlite3")
        db.execute("DELETE FROM jobs"); db.commit(); db.close()
        self.assertEqual(guard.step(0, self.wall)["code"], "original_job_changed")
        self.assertEqual(self.ops.launches, [])

    def test_shared_state_lock_prevents_second_guardian_before_any_probe(self):
        import fcntl
        self.policy()
        fd = os.open(self.state / "lifecycle.lock", os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            output = io.StringIO()
            with mock.patch.object(sys, "argv", ["lifecycle", "--manifest", str(self.manifest), "--once"]):
                with contextlib.redirect_stdout(output):
                    self.assertEqual(life.main(), 2)
            self.assertEqual(json.loads(output.getvalue())["code"], "guardian_already_running")
        finally:
            os.close(fd)

    def test_normal_expired_authority_missing_file_never_becomes_an_active_grant(self):
        self.grant.write_bytes(life.canonical({"expires_at": "not-a-timestamp"}))
        self.assertBlocked("invalid_expiry", lambda: self.guardian().step(0, self.wall))

    def test_reconnected_socket_is_pinned_before_its_bearer_is_sent(self):
        policy = self.policy()
        good_cert = ssl.PEM_cert_to_DER_cert(self.cert_bytes.decode())
        requests = []
        class Connection:
            def __init__(self):
                self.sock = None
                self.connects = 0
            def connect(self):
                self.connects += 1
                raw = good_cert if self.connects == 1 else b"different peer on reconnect"
                self.sock = mock.Mock()
                self.sock.getpeercert.return_value = raw
            def request(self, method, path, **kwargs):
                requests.append((method, path))
            def getresponse(self):
                response = mock.Mock(status=200)
                response.read.return_value = life.canonical({"controller_id": policy.data["controller_id"], "api_version": 1})
                self.sock = None  # HTTP/1.0 closes the initial TLS connection.
                return response
            def close(self):
                pass
        connection = Connection()
        with mock.patch.object(life.ssl, "VERIFY_X509_PARTIAL_CHAIN", 0x80000, create=True), \
                mock.patch.object(life.http.client, "HTTPSConnection", return_value=connection):
            with self.assertRaisesRegex(life.LifecycleError, "foreign_endpoint"):
                life.MacOperations(policy).healthy(json.loads(self.config.read_bytes()))
        self.assertEqual(connection.connects, 2)
        self.assertEqual(requests, [("GET", "/v1/health")])

    def test_camera_health_flags_remain_read_only_and_unknown_capabilities_fail_closed(self):
        policy = self.policy()
        certificate = ssl.PEM_cert_to_DER_cert(self.cert_bytes.decode())
        physical = {key: False for key in ("jog", "home", "ams_dry_start", "ams_dry_stop", "print", "set_chamber_light")}
        for extra, accepted in [({"camera": True}, True), ({"camera_h264_live": True}, True),
                                ({"print_notifications": True}, True),
                                ({"camera": True, "camera_h264_live": True, "print_notifications": True}, True),
                                ({"camera": 1}, False), ({"camera_h264_live": "true"}, False),
                                ({"camera_control": True}, False), ({"future_heater_control": True}, False),
                                ({"camera": True, "print": True}, False), ({"camera": True, "home": True}, False)]:
            with self.subTest(extra=extra):
                requests = []
                class Connection:
                    sock = None
                    path = None
                    def connect(inner):
                        inner.sock = mock.Mock()
                        inner.sock.getpeercert.return_value = certificate
                    def request(inner, method, path, **kwargs):
                        requests.append((method, path)); inner.path = path
                    def getresponse(inner):
                        value = {"controller_id": policy.data["controller_id"], "api_version": 1}
                        if inner.path == "/v1/status": value["capabilities"] = {**physical, **extra}
                        return mock.Mock(status=200, read=lambda _: life.canonical(value))
                    def close(inner): pass
                with mock.patch.object(life.ssl, "VERIFY_X509_PARTIAL_CHAIN", 0x80000, create=True), \
                        mock.patch.object(life.http.client, "HTTPSConnection", return_value=Connection()):
                    operation = life.MacOperations(policy)
                    config = json.loads(self.config.read_bytes())
                    if accepted: self.assertTrue(operation.healthy(config))
                    else:
                        with self.assertRaisesRegex(life.LifecycleError, "physical_capability_enabled"):
                            operation.healthy(config)
                self.assertEqual(requests, [("GET", "/v1/health"), ("GET", "/v1/status")])

    def test_pinned_tls_gets_and_physical_guard_or_explicit_unsupported_client_runtime(self):
        if not hasattr(ssl, "VERIFY_X509_PARTIAL_CHAIN"):
            with self.assertRaisesRegex(life.LifecycleError, "tls_runtime_unsupported"):
                life.MacOperations(self.policy()).healthy(json.loads(self.config.read_bytes()))
            return
        requests = []
        test = self
        mode = {"physical": False, "identity": self.controller, "future": False, "version": 1, "paired": False}
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                requests.append((self.command, self.path))
                if self.headers.get("Authorization") != "Bearer " + "a" * 43:
                    self.send_error(401); return
                value = {"controller_id": mode["identity"], "api_version": mode["version"]}
                if self.path == "/v1/status":
                    value["capabilities"] = {k: False for k in ("jog", "home", "ams_dry_start", "ams_dry_stop", "print", "set_chamber_light")}
                    value["capabilities"]["print"] = mode["physical"]
                    value["capabilities"]["future_heater_control"] = mode["future"]
                    value["capabilities"]["paired_print_confirmation"] = mode["paired"]
                raw = life.canonical(value)
                self.send_response(200); self.send_header("Content-Length", str(len(raw))); self.end_headers(); self.wfile.write(raw)
            def log_message(self, *args):
                pass
        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(str(self.cert), str(self.key))
        server.socket = context.wrap_socket(server.socket, server_side=True)
        thread = threading.Thread(target=server.serve_forever, daemon=True); thread.start()
        self.addCleanup(thread.join, 2)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        policy = self.policy(port=server.server_port)
        ops = life.MacOperations(policy)
        config = json.loads(self.config.read_bytes())
        self.assertTrue(ops.healthy(config))
        self.assertEqual(requests, [("GET", "/v1/health"), ("GET", "/v1/status")])
        mode["physical"] = True
        with self.assertRaisesRegex(life.LifecycleError, "physical_capability_enabled"):
            ops.healthy(config)
        mode["physical"] = False; mode["future"] = True
        with self.assertRaisesRegex(life.LifecycleError, "physical_capability_enabled"):
            ops.healthy(config)
        mode["future"] = False; mode["version"] = True
        with self.assertRaisesRegex(life.LifecycleError, "foreign_endpoint"):
            ops.healthy(config)
        mode["version"] = 1; mode["identity"] = "foreign"
        with self.assertRaisesRegex(life.LifecycleError, "foreign_endpoint"):
            ops.healthy(config)
        mode["identity"] = self.controller; mode["paired"] = True
        with self.assertRaisesRegex(life.LifecycleError, "physical_capability_enabled"):
            ops.healthy(config)
        self.paired_policy()
        ops = life.MacOperations(self.policy(port=server.server_port))
        self.assertTrue(ops.healthy(config))
        for key in ("physical", "future"):
            mode[key] = True
            with self.assertRaisesRegex(life.LifecycleError, "physical_capability_enabled"):
                ops.healthy(config)
            mode[key] = False
        mode["paired"] = False
        with self.assertRaisesRegex(life.LifecycleError, "physical_capability_enabled"):
            ops.healthy(config)


if __name__ == "__main__":
    unittest.main()
