"""Synthetic ledger/helper/HTTP tests only; no printer, process or credentials."""
import hashlib
import http.client
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import unittest
import uuid

from controller.server import printer_storage as ps
from controller.server.printer_storage import PrinterStorageOperations, PrinterStorageError
import test_lan_print as lan_fixture

CONTROLLER = "11111111-1111-4111-8111-111111111111"
SESSION = "22222222-2222-4222-8222-222222222222"
ARTIFACT = "33333333-3333-4333-8333-333333333333"
PRINTER = "d" * 64


def uid(): return str(uuid.uuid4())


class FakeLink:
    def __init__(self):
        self.sent = []; self.generation = 1; self.accept = True; self.version = ps.HELPER_VERSION; self.on_send = None
    def snapshot(self): return {"version": self.version}
    def ready_generation(self): return self.generation
    def helper_state(self): return "ready"
    def send(self, command, *, generation=None):
        self.sent.append((json.loads(json.dumps(command)), generation))
        if self.on_send: self.on_send(command)
        return self.accept


class StorageFixture:
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(); self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name); self.root.chmod(0o700)
        self.link = FakeLink(); self.now = 1_800_000_000.0
        self.data = b"synthetic sliced archive bytes"; self.sha = hashlib.sha256(self.data).hexdigest()
        self.artifact = self.root / "artifact.3mf"; self.artifact.write_bytes(self.data); self.artifact.chmod(0o400)
        self.record = {"path": self.artifact, "sha256": self.sha, "byte_count": len(self.data), "plates": [1, 2]}
        self.ops = self.make()
    def make(self, session=SESSION):
        value = PrinterStorageOperations(self.root / "storage.sqlite3", self.link, enabled=True,
            artifact_lookup=lambda value: self.record if value == ARTIFACT else None, artifacts_root=self.root,
            controller_id=CONTROLLER, session_id=session, printer_serial_sha256=PRINTER, wall=lambda: self.now)
        self.addCleanup(value.close); return value
    def body(self, kind, **extra):
        return {"operation_id": uid(), "controller_id": CONTROLLER, "session_id": SESSION, "printer_serial_sha256": PRINTER, "kind": kind, **extra}
    def store(self):
        return self.body("store_file", artifact_id=ARTIFACT, artifact_sha256=self.sha, artifact_byte_count=len(self.data))
    def identity(self): return {"controller_id": CONTROLLER, "session_id": SESSION, "printer_serial_sha256": PRINTER}
    def error(self, code, action):
        with self.assertRaises(PrinterStorageError) as raised: action()
        self.assertEqual(raised.exception.code, code)
    def event(self, operation, result=None, outcome="completed", error=None, generation=1):
        self.ops.handle_event({"event": "storage_result", "operation_id": operation, "outcome": outcome, "result": result, "error": error}, generation)
    def listing(self, *, size=4, kind="file", name="part.gcode.3mf"):
        request = self.body("list", directory_entry_id=None); self.ops.submit(request)
        self.event(request["operation_id"], {"directory": [], "entries": [{"name": name, "kind": kind, "size": size, "modified_ms": 1800000000000}], "mode": "mlsd", "skipped_lines": 0})
        return self.ops.get(request["operation_id"])["result"]["entries"][0]["entry_id"]
    def download(self, entry, data=b"part"):
        request = self.body("download", entry_id=entry); self.ops.submit(request)
        output = self.root / ("storage-download-" + request["operation_id"] + ".bin")
        output.write_bytes(data); output.chmod(0o600)
        self.event(request["operation_id"], {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()})
        return request


class StorageLedgerTests(StorageFixture, unittest.TestCase):
    def test_identity_revoked_after_admission_prevents_helper_write(self):
        calls = []
        def fence():
            calls.append(1)
            return None if len(calls) == 1 else "printer_identity_unavailable"
        self.ops.mutation_fence = fence
        result, created = self.ops.submit(self.store())
        self.assertEqual(len(self.link.sent), 0, 'unsafe helper writes')
        self.assertTrue(created)
        self.assertEqual(result['state'], 'failed')
        self.assertEqual(result['error'], 'printer_identity_unavailable')

    def test_identity_revoked_before_delete_dispatch_never_sends(self):
        entry = self.listing(); downloaded = self.download(entry)
        self.link.sent.clear(); calls = []
        def fence():
            calls.append(1)
            return None if len(calls) == 1 else 'printer_identity_unavailable'
        self.ops.mutation_fence = fence
        result, created = self.ops.submit(self.body('delete', entry_id=entry, download_operation_id=downloaded['operation_id']))
        self.assertEqual(len(self.link.sent), 0, 'unsafe delete helper writes')
        self.assertTrue(created); self.assertEqual(result['state'], 'failed')

    def test_unknown_synthetic_report_blocks_real_ledger_helper_send(self):
        report = json.loads('{"print":{"command":"push_status","msg":0,"printer_type":"FUTURE","gcode_state":"IDLE"}}')
        self.ops.mutation_fence = lambda: None if report['print']['printer_type'] == 'O1C2' else 'printer_identity_unavailable'
        try: self.ops.submit(self.store())
        except PrinterStorageError: pass
        self.assertEqual(len(self.link.sent), 0, 'unsafe helper writes for unknown report')

    def test_supported_synthetic_report_keeps_existing_ledger_send(self):
        report = json.loads('{"print":{"command":"push_status","msg":0,"printer_type":"O1C2","gcode_state":"IDLE"}}')
        self.ops.mutation_fence = lambda: None if report['print']['printer_type'] == 'O1C2' else 'printer_identity_unavailable'
        self.ops.submit(self.store())
        self.assertEqual(len(self.link.sent), 1, 'supported helper writes')

    def test_read_listing_does_not_require_mutation_admission(self):
        self.ops.mutation_fence = lambda: "printer_identity_unavailable"
        self.ops.submit(self.body("list", directory_entry_id=None))
        self.assertEqual(len(self.link.sent), 1)

    def test_strict_request_shapes_size_and_identity_before_helper(self):
        for field, value in (("artifact_byte_count", True), ("artifact_byte_count", 1.0), ("artifact_sha256", "bad"), ("operation_id", "UPPER")):
            body = self.store(); body[field] = value
            self.error("storage_invalid_request", lambda: self.ops.submit(body))
        body = self.store(); body["artifact_byte_count"] = ps.MAX_BYTES + 1
        self.error("storage_file_too_large", lambda: self.ops.submit(body))
        body = self.store(); body["project"] = {"command": "project_file"}
        self.error("storage_invalid_request", lambda: self.ops.submit(body))
        body = self.store(); body["printer_serial_sha256"] = "e" * 64
        self.error("storage_controller_changed", lambda: self.ops.submit(body))
        self.assertEqual(self.link.sent, [])

    def test_durable_before_one_store_write_and_repeat_never_replays(self):
        body = self.store()
        def observe(command):
            connection = sqlite3.connect(self.root / "storage.sqlite3")
            self.assertEqual(connection.execute("SELECT state FROM printer_storage_operations WHERE id=?", (body["operation_id"],)).fetchone()[0], "running")
            connection.close()
        self.link.on_send = observe
        first, created = self.ops.submit(body); self.assertTrue(created)
        again, repeated = self.ops.submit(body); self.assertFalse(repeated); self.assertEqual(first, again)
        command = self.link.sent[0][0]
        self.assertEqual(command["cmd"], "storage"); self.assertEqual(command["kind"], "store_file")
        self.assertFalse({"project", "plate_index", "options", "mapping", "token"} & set(command))
        filename = "native-" + uid() + ".gcode.3mf"
        self.event(body["operation_id"], {"filename": filename})
        completed = self.ops.get(body["operation_id"])
        self.assertEqual(completed["result"]["file"], {"path": filename, "filename": filename, "size": len(self.data), "sha256": self.sha})
        self.assertEqual(completed["state"], "completed")
        self.ops.submit(body); self.assertEqual(len(self.link.sent), 1)
        changed = dict(body, artifact_sha256="e" * 64)
        self.error("operation_id_conflict", lambda: self.ops.submit(changed))

    def test_write_loss_uncertain_ack_is_not_retry(self):
        self.link.accept = False; body = self.store(); result, _ = self.ops.submit(body)
        self.assertEqual(result["state"], "uncertain")
        self.ops.submit(body); self.assertEqual(len(self.link.sent), 1)
        self.error("storage_outcome_unresolved", lambda: self.ops.submit(self.store()))
        self.ops.acknowledge(body["operation_id"], self.identity())
        self.assertEqual(len(self.link.sent), 1)
        self.assertTrue(self.ops.get(body["operation_id"])["acknowledged"])

    def test_mutation_fence_survives_watchdog_ack_until_final_helper_or_exit(self):
        body = self.store(); self.ops.submit(body)
        self.now += ps.OPERATION_TIMEOUT + 1
        self.assertEqual(self.ops.get(body["operation_id"])["state"], "uncertain")
        self.ops.acknowledge(body["operation_id"], self.identity())
        self.assertEqual(self.ops.fence_code(), "print_job_in_progress")
        self.error("storage_busy", lambda: self.ops.submit(self.store()))
        self.event(body["operation_id"], outcome="uncertain", error="storage_timeout")
        self.assertIsNone(self.ops.fence_code())
        next_body = self.store(); self.ops.submit(next_body)
        self.ops.helper_stopped(1)
        self.assertIsNone(self.ops.fence_code())
        self.assertEqual(self.ops.get(next_body["operation_id"])["state"], "uncertain")

    def test_restart_and_previous_session_get_preserve_original_identity_no_replay(self):
        body = self.store(); self.ops.submit(body); self.ops.close()
        new_session = uid(); self.ops = self.make(new_session)
        result = self.ops.get(body["operation_id"])
        self.assertEqual((result["state"], result["session_id"]), ("uncertain", SESSION))
        self.ops.submit(body); self.assertEqual(len(self.link.sent), 1)
        self.assertNotEqual(new_session, result["session_id"])

    def test_stale_generation_late_result_and_watchdog_cannot_restore_operation(self):
        body = self.store(); self.ops.submit(body)
        self.event(body["operation_id"], {"filename": "native-" + uid() + ".gcode.3mf"}, generation=99)
        self.assertEqual(self.ops.get(body["operation_id"])["state"], "running")
        self.now += ps.OPERATION_TIMEOUT + 1
        self.assertEqual(self.ops.get(body["operation_id"])["state"], "uncertain")
        self.event(body["operation_id"], {"filename": "native-" + uid() + ".gcode.3mf"})
        self.assertEqual(self.ops.get(body["operation_id"])["state"], "uncertain"); self.assertEqual(len(self.link.sent), 1)

    def test_void_tombstone_prevents_delayed_submission_without_canceling_existing(self):
        body = self.store(); result = self.ops.void(body["operation_id"], self.identity())
        self.assertTrue(result["voided"]); self.assertIsNone(result["operation"])
        self.error("operation_voided", lambda: self.ops.submit(body)); self.assertEqual(self.link.sent, [])
        other = self.store(); self.ops.submit(other)
        result = self.ops.void(other["operation_id"], self.identity())
        self.assertFalse(result["voided"]); self.assertEqual(result["operation"]["state"], "running")
        self.assertEqual(len(self.link.sent), 1)

    def test_directory_reference_does_not_allow_arbitrary_path(self):
        entry = self.listing(size=None, kind="directory", name="Models")
        body = self.body("list", directory_entry_id=entry); self.ops.submit(body)
        self.assertEqual(self.link.sent[-1][0]["path_components"], ["Models"])
        self.event(body["operation_id"], {"directory": ["Models"], "entries": [], "mode": "mlsd", "skipped_lines": 0})
        bad = self.body("list", directory_entry_id=None); bad["path_components"] = ["arbitrary"]
        self.error("storage_invalid_request", lambda: self.ops.submit(bad))

    def test_oversized_unknown_expired_entries_reject_before_download(self):
        for size, code in ((ps.MAX_BYTES + 1, "storage_file_too_large"), (None, "storage_file_size_unknown")):
            entry = self.listing(size=size)
            count = len(self.link.sent); self.error(code, lambda: self.ops.submit(self.body("download", entry_id=entry)))
            self.assertEqual(len(self.link.sent), count)
        entry = self.listing(); self.now += ps.ENTRY_LIFETIME + 1
        self.error("storage_entry_expired", lambda: self.ops.submit(self.body("download", entry_id=entry)))

    def test_verified_download_content_hash_modes_and_changed_file_rejection(self):
        entry = self.listing(); body = self.download(entry)
        result = self.ops.get(body["operation_id"])
        self.assertEqual(result["state"], "completed")
        self.assertEqual(result["result"]["file"]["path"], "part.gcode.3mf")
        handle, file = self.ops.content(body["operation_id"])
        with handle: self.assertEqual(handle.read(), b"part")
        self.assertEqual(file["sha256"], hashlib.sha256(b"part").hexdigest())
        path = self.root / ("storage-download-" + body["operation_id"] + ".bin")
        self.assertEqual(path.stat().st_mode & 0o777, 0o400)
        path.chmod(0o600); path.write_bytes(b"evil"); path.chmod(0o400)
        self.error("storage_download_changed", lambda: self.ops.content(body["operation_id"]))

    def test_delete_requires_exact_completed_download_identity_and_never_replays(self):
        entry = self.listing()
        self.error("storage_download_required", lambda: self.ops.submit(self.body("delete", entry_id=entry, download_operation_id=uid())))
        download = self.download(entry)
        body = self.body("delete", entry_id=entry, download_operation_id=download["operation_id"])
        self.ops.submit(body)
        command = self.link.sent[-1][0]
        self.assertEqual(command["expected_sha256"], hashlib.sha256(b"part").hexdigest())
        self.assertEqual(command["entry"]["path_components"], ["part.gcode.3mf"])
        self.event(body["operation_id"], {"size": 4, "sha256": command["expected_sha256"]})
        self.assertTrue(self.ops.get(body["operation_id"])["result"]["deleted"])
        count = len(self.link.sent); self.ops.submit(body); self.assertEqual(len(self.link.sent), count)

    def test_malformed_or_symlink_download_is_never_exposed(self):
        entry = self.listing(); body = self.body("download", entry_id=entry); self.ops.submit(body)
        path = self.root / ("storage-download-" + body["operation_id"] + ".bin"); path.symlink_to(self.artifact)
        self.event(body["operation_id"], {"size": 4, "sha256": hashlib.sha256(b"part").hexdigest()})
        self.assertEqual(self.ops.get(body["operation_id"])["state"], "failed")
        self.error("storage_download_unavailable", lambda: self.ops.content(body["operation_id"]))
        self.assertEqual(self.artifact.read_bytes(), self.data)

    def test_unsafe_listing_and_invalid_mutation_result_fail_closed(self):
        body = self.body("list", directory_entry_id=None); self.ops.submit(body)
        self.event(body["operation_id"], {"directory": [], "entries": [{"name": "../escape", "kind": "file", "size": 4, "modified_ms": None}], "mode": "mlsd", "skipped_lines": 0})
        self.assertEqual(self.ops.get(body["operation_id"])["state"], "failed")
        store = self.store(); self.ops.submit(store)
        self.event(store["operation_id"], {"filename": "other-file.3mf"})
        self.assertEqual(self.ops.get(store["operation_id"])["state"], "uncertain")

    def test_old_helper_never_advertises_or_accepts_storage(self):
        self.link.version = "studio-printer-link-1.0.1-20261024"
        self.assertFalse(self.ops.status()["enabled"])
        self.error("storage_helper_unsupported", lambda: self.ops.submit(self.store()))
        self.assertEqual(self.link.sent, [])

    def test_budget_is_held_until_final_helper_event_even_after_watchdog(self):
        class Allocation:
            def __init__(self): self.held = False
            def __enter__(self): self.held = True
            def __exit__(self, *args): self.held = False
        class Budget:
            def __init__(self): self.allocation = Allocation(); self.amount = None
            def reservation(self, count): self.amount = count; return self.allocation
        budget = Budget(); self.ops.storage_budget = budget
        entry = self.listing(); body = self.body("download", entry_id=entry)
        self.ops.submit(body); self.assertEqual(budget.amount, 4); self.assertTrue(budget.allocation.held)
        self.now += ps.OPERATION_TIMEOUT + 1
        self.assertEqual(self.ops.get(body["operation_id"])["state"], "failed")
        self.assertTrue(budget.allocation.held); self.assertEqual(self.ops.fence_code(), "print_job_in_progress")
        self.event(body["operation_id"], outcome="failed", error="storage_cancelled")
        self.assertFalse(budget.allocation.held)
        self.assertEqual(self.ops.get(body["operation_id"])["state"], "failed")

    def test_shared_budget_refusal_never_submits_download(self):
        from controller.server.storage import StorageError
        class Allocation:
            def __enter__(self): raise StorageError("storage_free_space_reserve")
        class Budget:
            def reservation(self, count): return Allocation()
        self.ops.storage_budget = Budget(); entry = self.listing(); count = len(self.link.sent)
        self.error("storage_free_space_reserve", lambda: self.ops.submit(self.body("download", entry_id=entry)))
        self.assertEqual(len(self.link.sent), count)

    def test_large_capacity_is_negotiated_and_old_helper_stays_bounded(self):
        self.assertEqual(self.ops.status()['max_download_bytes'],1<<30)
        self.link.version=ps.LEGACY_HELPER_VERSION
        self.assertEqual(self.ops.status()['max_store_bytes'],30*1024*1024)
        entry=self.listing(size=31*1024*1024);before=len(self.link.sent)
        self.error('storage_file_too_large',lambda:self.ops.submit(self.body('download',entry_id=entry)))
        self.assertEqual(len(self.link.sent),before)

    def test_helper_stop_settles_reads_without_retry(self):
        body = self.body("list", directory_entry_id=None); self.ops.submit(body)
        self.ops.helper_stopped(1)
        self.assertEqual(self.ops.get(body["operation_id"])["state"], "failed")
        self.ops.submit(body); self.assertEqual(len(self.link.sent), 1)


class StorageHTTPTests(unittest.TestCase):
    setUpClass = classmethod(lan_fixture.HTTPRouteTests.setUpClass.__func__)
    tearDownClass = classmethod(lan_fixture.HTTPRouteTests.tearDownClass.__func__)
    setUp = lan_fixture.HTTPRouteTests.setUp
    stop = lan_fixture.HTTPRouteTests.stop
    call = lan_fixture.HTTPRouteTests.call

    def enable_storage(self):
        self.link = FakeLink()
        self.ops = PrinterStorageOperations(self.service.root / "printer-storage.sqlite3", self.link, enabled=True,
            artifact_lookup=self.service.lan_print_artifact, artifacts_root=self.service.artifacts,
            controller_id=CONTROLLER, session_id=self.service.session_id, printer_serial_sha256=PRINTER)
        self.addCleanup(self.ops.close); self.service.printer_storage = self.ops
    def body(self):
        return {"operation_id": uid(), "controller_id": CONTROLLER, "session_id": self.service.session_id,
                "printer_serial_sha256": PRINTER, "kind": "store_file", "artifact_id": ARTIFACT,
                "artifact_sha256": self.sha, "artifact_byte_count": self.size}
    def test_authentication_identity_and_idempotent_http_contract(self):
        self.enable_storage(); body = self.body(); path = "/v1/printer-storage/operations"
        self.assertEqual(self.call("POST", path, body, token=False)[0], 401)
        self.assertEqual(self.link.sent, [])
        bad = dict(body, printer_serial_sha256="e" * 64)
        self.assertEqual(self.call("POST", path, bad)[0], 409)
        code, response = self.call("POST", path, body)
        self.assertEqual(code, 201); self.assertEqual(response["operation"]["state"], "running")
        self.assertEqual(self.call("POST", path, body)[0], 200)
        code, response = self.call("GET", path + "/" + body["operation_id"])
        self.assertEqual(code, 200); self.assertEqual(response["operation"]["printer_serial_sha256"], PRINTER)
        self.assertEqual(len(self.link.sent), 1)
        self.assertEqual(self.call("GET", path + "/" + body["operation_id"] + "/content")[0], 409)
        status = self.call("GET", "/v1/status")[1]
        self.assertTrue(status["printer_storage"]["enabled"])
        self.assertNotIn("printer_storage", status["capabilities"])
    def test_download_http_content_is_authenticated_bounded_and_digest_bound(self):
        self.enable_storage()
        base = {"controller_id": CONTROLLER, "session_id": self.service.session_id, "printer_serial_sha256": PRINTER}
        listing = {**base, "operation_id": uid(), "kind": "list", "directory_entry_id": None}
        self.call("POST", "/v1/printer-storage/operations", listing)
        self.ops.handle_event({"event": "storage_result", "operation_id": listing["operation_id"], "outcome": "completed",
            "result": {"directory": [], "entries": [{"name": "part.3mf", "kind": "file", "size": 4, "modified_ms": None}],
            "mode": "mlsd", "skipped_lines": 0}}, 1)
        entry = self.ops.get(listing["operation_id"])["result"]["entries"][0]["entry_id"]
        download = {**base, "operation_id": uid(), "kind": "download", "entry_id": entry}
        self.call("POST", "/v1/printer-storage/operations", download)
        output = self.service.artifacts / ("storage-download-" + download["operation_id"] + ".bin")
        output.write_bytes(b"part"); output.chmod(0o600); checksum = hashlib.sha256(b"part").hexdigest()
        self.ops.handle_event({"event": "storage_result", "operation_id": download["operation_id"], "outcome": "completed",
            "result": {"sha256": checksum, "size": 4}}, 1)
        path = "/v1/printer-storage/operations/" + download["operation_id"] + "/content"
        self.assertEqual(self.call("GET", path, token=False)[0], 401)
        connection = http.client.HTTPSConnection("127.0.0.1", self.server.server_port, context=self.context, timeout=5)
        connection.request("GET", path, headers={"Authorization": "Bearer " + self.token})
        response = connection.getresponse()
        self.assertEqual(response.status, 200); self.assertEqual(response.getheader("Content-Length"), "4")
        self.assertEqual(response.getheader("X-Artifact-SHA256"), checksum); self.assertEqual(response.read(), b"part")
        connection.close(); self.assertEqual(len(self.link.sent), 2)

    def test_storage_fence_fails_closed_and_does_not_add_actuation_capability(self):
        self.enable_storage(); body = self.body(); self.ops.submit(body)
        self.assertEqual(self.service.lan_print_block(), "print_job_in_progress")
        self.assertEqual(self.service.lan_print_fence(PRINTER), "print_job_in_progress")
        self.ops.fence_code = lambda: (_ for _ in ()).throw(sqlite3.ProgrammingError("closed"))
        self.assertEqual(self.service.lan_print_block(), "printer_action_unresolved")

    def test_get_without_provider_and_unapproved_route_never_calls_helper(self):
        self.assertEqual(self.call("GET", "/v1/printer-storage/operations/" + uid())[0], 409)
        self.enable_storage()
        self.assertEqual(self.call("POST", "/v1/printer-storage/raw-ftp", {"command": "DELE any"})[0], 404)
        self.assertEqual(self.link.sent, [])
