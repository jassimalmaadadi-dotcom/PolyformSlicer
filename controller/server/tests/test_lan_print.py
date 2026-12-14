"""LAN print ledger: durable record before upload and before the go, one go per
job, never retried, lost reply = uncertain until acknowledged. Fake helper
link and synthetic state only: no helper, printer, relay or Keychain access."""
import hashlib
import io
import json
import os
from pathlib import Path
import secrets
import sqlite3
import ssl
import stat
import subprocess
import tempfile
import threading
import time
import unittest
from unittest import mock
import uuid
import http.client

import test_controller
from controller.server import lan_print as lp
from controller.server.http_server import ControllerHTTPServer
from controller.server.lan_print import LanPrintError, LanPrintJobs, validate_request
from controller.server.service import ControllerService, KINDS, utc
from controller.server import supervised_server
from controller.server.supervisor import SupervisorError

CONTROLLER = "11111111-1111-4111-8111-111111111111"
SESSION = "22222222-2222-4222-8222-222222222222"
ARTIFACT = "33333333-3333-4333-8333-333333333333"
JOB = "44444444-4444-4444-8444-444444444444"
OTHER = "55555555-5555-4555-8555-555555555555"
SHA = "a" * 64
TOKEN = "go-" + "t" * 40
# A hotend query body the helper accepts (allow-listed keys, as the iPad sends).
QUERY = {"version": 1, "group_info": [{"id": 0, "ext": 1, "dia": 0.4, "vol": "Standard"}]}


def request(job_id=JOB, **changes):
    value = {"job_id": job_id, "controller_id": CONTROLLER, "session_id": SESSION, "artifact_id": ARTIFACT,
             "artifact_sha256": SHA, "artifact_byte_count": 815313, "plate_index": 1, "task_name": "Benchy",
             "options": {"bed_leveling": 2, "flow_calibration": 0, "nozzle_offset_calibration": 0,
                         "timelapse": False, "use_ams": True},
             "mapping": {"ams_mapping": [0, -1], "ams_mapping2": [{"ams_id": 0, "slot_id": 0},
                                                                   {"ams_id": 255, "slot_id": 255}]}}
    value.update(changes)
    return value


class FakeLink:
    """Stands in for printer_link.PrinterLink: records lines, never runs a process."""
    def __init__(self):
        self.sent = []
        self.state = "ready"
        self.generation = 1
        self.accept = True
        self.on_send = None

    def helper_state(self):
        return self.state

    def ready_generation(self):
        return self.generation if self.state == "ready" else None

    def send(self, command, *, generation=None):
        self.sent.append((json.loads(json.dumps(command)), generation))
        if self.on_send is not None:
            self.on_send(command)
        return self.accept

    def commands(self, name):
        return [c for c, _ in self.sent if c["cmd"] == name]


class Clock:
    def __init__(self):
        self.now = 1000.0
        self.wall = 1_800_000_000.0


class LedgerFixture:
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.root.chmod(0o700)
        self.path = self.root / "lan-prints.sqlite3"
        self.link = FakeLink()
        self.clock = Clock()
        self.fence_code = None
        self.fence_calls = 0
        self.artifact = {"sha256": SHA, "byte_count": 815313, "plates": [1, 2], "path": self.root / "a.3mf"}
        self.jobs = self.make()

    def make(self, **options):
        values = dict(enabled=True, artifact_lookup=lambda a: self.artifact if a == ARTIFACT else None,
                      controller_id=CONTROLLER, session_id=SESSION, fence=self.fence,
                      wall=lambda: self.clock.wall, clock=lambda: self.clock.now)
        values.update(options)
        jobs = LanPrintJobs(self.path, values.pop("link", self.link), **values)
        self.addCleanup(jobs.close)
        return jobs

    def fence(self):
        self.fence_calls += 1
        return self.fence_code

    def reopen(self, **options):
        self.jobs.close()
        self.jobs = self.make(**options)
        return self.jobs

    def ready(self, job_id=JOB, token=TOKEN, age=1200, generation=1, **extra):
        self.jobs.handle_event({"event": "ready", "job_id": job_id, "token": token, "printer_file": "studio-a1.3mf",
                                "report_age_ms": age, **extra}, generation)

    def raw_row(self, job_id=JOB):
        db = sqlite3.connect(self.path)
        db.row_factory = sqlite3.Row
        try:
            return db.execute("SELECT * FROM lan_print_jobs WHERE job_id=?", (job_id,)).fetchone()
        finally:
            db.close()

    def assertCode(self, code, call, status=409):
        with self.assertRaises(LanPrintError) as raised:
            call()
        self.assertEqual((raised.exception.code, raised.exception.status), (code, status))


class RequestShapeTests(unittest.TestCase):
    def test_exact_keys_types_and_ranges(self):
        validate_request(request())
        validate_request(request(mapping={**request()["mapping"], "nozzle_mapping": [0, 1]}))
        validate_request(request(mapping={**request()["mapping"], "nozzle_mapping": None}))
        base = request()
        bad = [{**base, "extra": 1}, {k: v for k, v in base.items() if k != "task_name"},
               request(job_id="ABCDEF12-4444-4444-8444-444444444444"), request(artifact_sha256="A" * 64), request(artifact_sha256="a" * 63),
               request(artifact_byte_count=0), request(artifact_byte_count=True), request(artifact_byte_count=1.5),
               request(plate_index=0), request(plate_index=65), request(plate_index="1"),
               request(task_name=""), request(task_name="x" * 101), request(task_name="bad\nname"),
               request(task_name="del\x7f"), request(options={**base["options"], "bed_leveling": 3}),
               request(options={**base["options"], "bed_leveling": True}),
               request(options={**base["options"], "timelapse": 0}),
               request(options={**base["options"], "vibration_cali": False}),
               request(mapping={**base["mapping"], "ams_mapping": [0]}),
               request(mapping={**base["mapping"], "ams_mapping": []}),
               request(mapping={**base["mapping"], "ams_mapping": "[0,-1]"}),
               request(mapping={**base["mapping"], "ams_mapping2": [{"ams_id": 0, "slot_id": 0, "x": 1},
                                                                    {"ams_id": 255, "slot_id": 255}]}),
               request(mapping={**base["mapping"], "ams_mapping2": [{"ams_id": 256, "slot_id": 0},
                                                                    {"ams_id": 255, "slot_id": 255}]}),
               request(mapping={**base["mapping"], "nozzle_mapping": "[0]"}),
               request(mapping={**base["mapping"], "nozzle_mapping": [True]}),
               request(mapping={**base["mapping"], "ams_mapping_info": []}),
               request(controller_id="not-a-uuid"), [], None]
        for value in bad:
            with self.subTest(value=value), self.assertRaises(LanPrintError) as raised:
                validate_request(value)
            self.assertEqual((raised.exception.code, raised.exception.status), ("invalid_request", 400))


class LedgerTests(LedgerFixture, unittest.TestCase):
    def reviewed_request(self):
        return request(feed_review=dict(schema_version=1, printer_serial_sha256=SHA,
            printer_type="N1", subscription_id=SESSION, artifact_sha256=SHA, plate_index=1,
            feeds=[dict(index=0, ams_id=0, slot_id=0, physical=0, material="PLA", color="#FF0000FF")],
            tools=[dict(id=0, diameter_um=400)], nozzle_mapping=[]))

    def test_review_bound_to_plate_helper_and_live_monitor_through_go(self):
        version, identity = lp.RACK_REVIEW_HELPER_VERSION, (SESSION, "N1")
        self.link.snapshot = lambda: {"version": version}
        self.jobs = self.make(printer_serial_sha256=SHA, feed_identity=lambda: identity)
        body = self.reviewed_request()
        self.assertNotIn("feed_review", self.jobs.status())
        self.assertCode("feed_review_changed", lambda: self.jobs.submit(body))
        version = lp.FEED_REVIEW_HELPER_VERSION
        self.assertEqual(self.jobs.status()["feed_review"], 1)
        for field, value in (("schema_version", True), ("artifact_sha256", "c"*64), ("plate_index", 2),
                             ("tools", []), ("nozzle_mapping", [1])):
            wrong = self.reviewed_request()
            wrong["feed_review"][field] = value
            self.assertCode("invalid_request", lambda: self.jobs.submit(wrong), status=400)
        wrong = self.reviewed_request()
        wrong["mapping"]["ams_mapping2"][0]["slot_id"] = 3
        self.assertCode("invalid_request", lambda: self.jobs.submit(wrong), status=400)
        self.assertEqual(self.link.commands("start"), [])
        self.assertTrue(self.jobs.submit(body)[1])
        self.assertEqual(self.link.commands("start")[0]["project"]["feed_review"], body["feed_review"])
        identity = (CONTROLLER, "N1")
        self.ready()
        self.assertFalse(self.jobs.submit(body)[1])
        self.assertEqual(self.link.commands("send"), [])

    def test_product_only_review_cannot_downgrade_or_survive_monitor_replacement(self):
        version = lp.FEED_REVIEW_HELPER_VERSION
        identity = lp.H2CProductIdentity(SESSION, True)
        self.link.snapshot = lambda: {"version": version}
        self.jobs = self.make(printer_serial_sha256=SHA, feed_identity=lambda: identity)
        body = self.reviewed_request()
        review = body["feed_review"]
        del review["printer_type"]
        review.update(schema_version=2, product_name=lp.H2C_PRODUCT, nozzle_mapping=[0])
        review["tools"][0].update(nozzle_type="HS01", actual_id=0)
        body["mapping"]["nozzle_mapping"] = [0]
        self.assertCode("feed_review_changed", lambda: self.jobs.submit(body))
        version = "studio-printer-link-1.0.6-h2c-product"
        self.assertCode("feed_review_changed", lambda: self.jobs.submit(body))
        self.assertEqual(self.jobs.status()["feed_review"], 1)
        version = lp.H2C_PRODUCT_HELPER_VERSION
        for invalid in ({"schema_version": 1}, {"printer_type": None}, {"printer_type": "O1C2"},
                        {"product_name": "Bambu Lab H2D"}, {"tools": [dict(id=1, diameter_um=400)]}):
            self.assertCode("invalid_request", lambda: self.jobs.submit(dict(body, feed_review={**review, **invalid})), status=400)
        self.assertCode("feed_review_changed", lambda: self.jobs.submit(request()))
        self.assertCode("feed_review_changed", lambda: self.jobs.submit(self.reviewed_request()))
        identity = lp.H2CProductIdentity(SESSION, False)
        self.assertCode("feed_review_changed", lambda: self.jobs.submit(body))
        self.assertEqual(self.link.commands("start"), [])
        identity = lp.H2CProductIdentity(SESSION, True)
        self.assertTrue(self.jobs.submit(body)[1])
        identity = lp.H2CProductIdentity(CONTROLLER, True)
        self.ready()
        self.assertEqual(self.link.commands("send"), [])

    def rack_request(self, *, model="Bambu Lab H3C"):
        ams, slot, tray = (32, 6, 34) if model.endswith("H3C") else (33, 4, 41)
        return request(
            mapping={"ams_mapping": [tray, -1], "ams_mapping2": [
                {"ams_id": ams, "slot_id": slot}, {"ams_id": 255, "slot_id": 255}]},
            rack_review={"printer_model": model, "printer_serial_sha256": SHA, "feeds": [
                {"ams_id": ams, "slot_id": slot, "material": "PLA", "color": "#BB3D43FF",
                 "filament_id": "GFA00", "preset_id": "", "nozzle_diameter_um": 400, "nozzle_flow": 0}]})

    def test_rack_review_is_versioned_and_passes_once_with_matching_proof(self):
        self.link.snapshot = lambda: {"version": lp.RACK_REVIEW_HELPER_VERSION}
        self.jobs = self.make(printer_serial_sha256=SHA, rack_printer_model=lambda: "Bambu Lab P3C",
                              rack_fence=lambda: None, mutation_fence=lambda: "printer_identity_unavailable")
        body = self.rack_request(model="Bambu Lab P3C")
        capabilities = self.jobs.status()
        self.assertEqual(capabilities["rack_print_review"], 1)
        self.assertEqual(capabilities["rack_printer_model"], body["rack_review"]["printer_model"])
        job, created = self.jobs.submit(body)
        self.assertTrue(created)
        self.assertEqual(job["state"], "uploading")
        self.assertEqual(self.link.commands("start")[0]["project"]["rack_review"], body["rack_review"])
        self.ready()
        self.ready()
        self.assertEqual(len(self.link.commands("send")), 1)
        self.assertFalse(self.jobs.submit(body)[1])
        body["rack_review"]["feeds"][0]["material"] = "PETG"
        self.assertCode("job_id_conflict", lambda: self.jobs.submit(body))

    def test_rack_review_rejects_wrong_serial_missing_proof_and_legacy_helper(self):
        version = lp.LARGE_TRANSFER_HELPER_VERSION
        self.link.snapshot = lambda: {"version": version}
        self.jobs = self.make(printer_serial_sha256=SHA, rack_printer_model=lambda: "Bambu Lab P3C",
                              rack_fence=lambda: None)
        self.assertNotIn("rack_print_review", self.jobs.status())
        self.assertCode("rack_review_unavailable", lambda: self.jobs.submit(self.rack_request()))
        version = lp.RACK_REVIEW_HELPER_VERSION
        self.assertCode("rack_review_unavailable", lambda: self.jobs.submit(self.rack_request()))
        body = self.rack_request(model="Bambu Lab P3C")
        body["rack_review"]["printer_serial_sha256"] = "b" * 64
        self.assertCode("rack_review_unavailable", lambda: self.jobs.submit(body))
        self.assertEqual(self.link.sent, [])

    def test_rack_review_refuses_new_model_or_physical_fence_before_go(self):
        observed, fenced = "Bambu Lab H3C", None
        self.link.snapshot = lambda: {"version": lp.RACK_REVIEW_HELPER_VERSION}
        self.jobs = self.make(printer_serial_sha256=SHA, rack_printer_model=lambda: observed, rack_fence=lambda: fenced)
        self.jobs.submit(self.rack_request())
        observed = None
        self.ready()
        self.assertEqual(self.jobs.get(JOB)["error"], "printer_identity_unavailable")
        observed = "Bambu Lab H3C"
        body = self.rack_request()
        body["job_id"] = OTHER
        self.jobs.submit(body)
        fenced = "printer_action_unresolved"
        self.ready(job_id=OTHER)
        self.assertEqual(self.jobs.get(OTHER)["error"], "printer_action_unresolved")
        self.assertEqual(self.link.commands("send"), [])

    def test_rack_review_rejects_dynamic_duplicate_and_mixed_diameter_inputs(self):
        variants = (
            lambda b: b["mapping"].update(nozzle_mapping=[20]),
            lambda b: b["mapping"]["ams_mapping"].__setitem__(0, 3),
            lambda b: b["rack_review"]["feeds"].append(dict(b["rack_review"]["feeds"][0])),
            lambda b: b["rack_review"]["feeds"].append(dict(b["rack_review"]["feeds"][0], slot_id=5, nozzle_diameter_um=600)),
        )
        for edit in variants:
            body = self.rack_request()
            edit(body)
            self.assertCode("invalid_request", lambda: validate_request(body), status=400)

    def test_a1_version_only_identity_reaches_only_worker_and_must_remain_current(self):
        model = "N1"
        self.jobs = self.make(printer_serial_sha256=SHA, a1_version_printer_type=lambda: model)
        self.assertCode("invalid_request", lambda: self.jobs.submit(request(a1_version_printer_type="N1")), status=400)
        self.jobs.submit(request())
        self.assertEqual(self.link.commands("start")[0]["project"]["a1_version_printer_type"], "N1")
        model = "N2S"
        self.ready()
        self.assertEqual(self.jobs.get(JOB)["error"], "printer_identity_unavailable")
        body = request(OTHER)
        self.jobs.submit(body)
        self.ready(job_id=OTHER)
        self.ready(job_id=OTHER)
        self.assertEqual(len(self.link.commands("send")), 1)

    def test_durable_uploading_before_start_and_sending_before_send(self):
        seen = []

        def on_send(command):
            row = self.raw_row()   # another connection: only committed, durable data
            seen.append((command["cmd"], row["state"], row["go_issued"]))
        self.link.on_send = on_send
        job, created = self.jobs.submit(request())
        self.assertTrue(created)
        self.assertEqual(job["state"], "uploading")
        self.ready()
        self.assertEqual(seen, [("start", "uploading", 0), ("send", "sending", 1)])
        self.assertEqual(self.link.commands("send"), [{"cmd": "send", "job_id": JOB, "token": TOKEN}])
        self.jobs.handle_event({"event": "result", "job_id": JOB, "outcome": "sent", "err_code": 0, "reason": ""}, 1)
        self.assertEqual(self.jobs.get(JOB)["state"], "sent")
        self.jobs.handle_event({"event": "watch", "job_id": JOB, "state": "preparing"}, 1)
        self.assertEqual((self.jobs.get(JOB)["state"], self.jobs.get(JOB)["stage"]), ("sent", "preparing"))
        self.jobs.handle_event({"event": "watch", "job_id": JOB, "state": "printing"}, 1)
        self.assertEqual(self.jobs.get(JOB)["state"], "printing")
        self.assertIsNone(self.jobs.blocking_job())

    def test_legacy_client_can_settle_completed_after_restart_without_replaying(self):
        self.link.snapshot = lambda: {"version": lp.FEED_REVIEW_HELPER_VERSION}
        self.jobs.submit(request())
        self.ready()
        self.jobs.handle_event({"event": "result", "job_id": JOB, "outcome": "sent", "err_code": 0}, 1)
        self.jobs.handle_event({"event": "watch", "job_id": JOB, "state": "completed"}, 1)
        self.reopen()
        self.assertEqual(self.jobs.get(JOB)["state"], "completed")
        self.assertIsNone(self.jobs.blocking_job())
        self.assertTrue(self.jobs.acknowledge(JOB, {"checked": True})["acknowledged"])
        self.assertFalse(self.jobs.submit(request())[1])
        self.assertEqual(len(self.link.commands("send")), 1)

    def test_start_line_matches_the_protocol(self):
        self.jobs.submit(request(mapping={**request()["mapping"], "nozzle_mapping": None}))
        (start, generation), = self.link.sent
        self.assertEqual(generation, 1)
        self.assertEqual(start, {"cmd": "start", "job_id": JOB, "artifact_path": str(self.root / "a.3mf"),
                                 "artifact_sha256": SHA, "artifact_byte_count": 815313, "plate_index": 1,
                                 "project": {"task_name": "Benchy", "options": request()["options"],
                                             "mapping": request()["mapping"]}})
        self.assertEqual(self.raw_row()["total_bytes"], 815313)

    def test_job_shape_matches_the_contract(self):
        job, _ = self.jobs.submit(request())
        self.assertEqual(set(job), {"job_id", "state", "stage", "upload_bytes", "total_bytes", "printer_file", "error",
                                    "acknowledged", "created_at", "updated_at", "events"})
        self.assertEqual((job["upload_bytes"], job["total_bytes"], job["acknowledged"]), (0, 815313, False))
        for confirmed in (1000, 500, 900000):
            self.clock.now += 1
            self.jobs.handle_event({"event": "upload_progress", "job_id": JOB, "confirmed_bytes": confirmed}, 1)
        job = self.jobs.get(JOB)
        self.assertEqual((job["upload_bytes"], job["stage"]), (815313, "upload"))   # monotonic, capped
        self.ready()
        self.assertEqual(self.jobs.get(JOB)["printer_file"], "studio-a1.3mf")

    def test_model_revocation_before_start_blocks_helper_upload(self):
        self.jobs.mutation_fence = lambda: "printer_identity_unavailable"
        result, created = self.jobs.submit(request())
        self.assertEqual(len(self.link.commands("start")), 0, "unsafe helper starts")
        self.assertTrue(created)
        self.assertEqual(result["state"], "failed")

    def test_model_revocation_before_go_blocks_print_command(self):
        self.jobs.mutation_fence = lambda: None
        self.jobs.submit(request())
        self.jobs.mutation_fence = lambda: "printer_identity_unavailable"
        self.ready()
        self.assertEqual(len(self.link.commands("send")), 0, "unsafe helper GO")
        self.assertEqual(self.jobs.get(JOB)["state"], "failed")

    def test_one_go_per_job_and_never_after_restart(self):
        self.jobs.submit(request())
        self.ready()
        self.ready()
        self.ready(token="another-token-0123456789")
        self.assertEqual(len(self.link.commands("send")), 1)
        # The compare-and-set itself refuses a second token for the job.
        db = sqlite3.connect(self.path)
        try:
            changed = db.execute("UPDATE lan_print_jobs SET state='sending', go_issued=1 WHERE job_id=? AND "
                                 "state='uploading' AND go_issued=0", (JOB,)).rowcount
        finally:
            db.close()
        self.assertEqual(changed, 0)
        self.reopen()
        self.assertEqual(self.jobs.get(JOB)["state"], "uncertain")
        self.ready()
        self.assertEqual(len(self.link.commands("send")), 1)

    def test_go_only_for_the_helper_process_that_got_the_start(self):
        self.jobs.submit(request())
        self.ready(generation=2)
        self.ready(generation=None)
        self.assertEqual(self.link.commands("send"), [])
        self.assertEqual(self.jobs.get(JOB)["state"], "uploading")
        self.ready(generation=1)
        self.assertEqual(self.link.sent[-1][1], 1)   # the go names the same process

    def test_ready_that_is_stale_or_malformed_fails_without_a_go(self):
        for job_id, kwargs, error in ((JOB, {"age": 5000}, "printer_status_stale"),
                                      (OTHER, {"token": "short"}, "helper_protocol_error")):
            with self.subTest(error=error):
                self.jobs.submit(request(job_id=job_id))
                self.ready(job_id=job_id, **kwargs)
                job = self.jobs.get(job_id)
                self.assertEqual((job["state"], job["error"]), ("failed", error))
        self.assertEqual(self.link.commands("send"), [])

    def test_fence_at_go_time_fails_the_job_without_a_go(self):
        self.jobs.submit(request())
        self.fence_code = "printer_action_unresolved"
        self.ready()
        self.assertEqual(self.link.commands("send"), [])
        self.assertEqual((self.jobs.get(JOB)["state"], self.jobs.get(JOB)["error"]), ("failed", "printer_action_unresolved"))

    def test_lost_go_write_is_uncertain(self):
        self.jobs.submit(request())
        self.link.accept = False
        self.ready()
        job = self.jobs.get(JOB)
        self.assertEqual((job["state"], job["error"]), ("uncertain", "helper_write_failed"))
        self.assertEqual(self.raw_row()["go_issued"], 1)

    def test_undelivered_start_fails_without_upload(self):
        self.link.accept = False
        job, created = self.jobs.submit(request())
        self.assertTrue(created)
        self.assertEqual((job["state"], job["error"]), ("failed", "printer_link_unavailable"))
        self.ready()
        self.assertEqual(self.link.commands("send"), [])

    def set_state(self, job_id, state, go_issued=0):
        self.jobs.db.execute("UPDATE lan_print_jobs SET state=?, go_issued=? WHERE job_id=?", (state, go_issued, job_id))

    def make_rows(self):
        ids = {}
        for state in ("uploading", "sending", "sent", "printing", "attention", "unconfirmed", "failed", "uncertain"):
            job_id = str(uuid.uuid4())
            self.jobs.submit(request(job_id=job_id))
            self.set_state(job_id, "printing")   # parked so the next submit is not blocked
            ids[state] = job_id
        for state, job_id in ids.items():
            self.set_state(job_id, state, 0 if state in ("uploading", "failed") else 1)
        self.jobs.void(OTHER)
        return ids

    def test_restart_mapping_for_every_state(self):
        ids = self.make_rows()
        self.reopen()
        expected = {"uploading": "failed", "sending": "uncertain", "sent": "unconfirmed", "printing": "printing",
                    "attention": "attention", "unconfirmed": "unconfirmed", "failed": "failed", "uncertain": "uncertain"}
        for state, job_id in ids.items():
            with self.subTest(state=state):
                job = self.jobs.get(job_id)
                self.assertEqual(job["state"], expected[state])
                if state in ("uploading", "sending", "sent"):
                    self.assertEqual(job["error"], "controller_restarted")
        self.assertEqual(self.jobs.void(OTHER), {"voided": True})
        self.assertEqual(self.link.commands("send"), [])

    def test_a_go_is_never_settled_as_not_sent(self):
        # Defensive: an "uploading" row that holds a go is treated as sending.
        for settle in (lambda: self.reopen(), lambda: self.jobs.helper_stopped(1)):
            job_id = str(uuid.uuid4())
            self.jobs.db.execute("UPDATE lan_print_jobs SET acknowledged=1")
            self.jobs.submit(request(job_id=job_id))
            self.set_state(job_id, "uploading", 1)
            settle()
            self.assertEqual(self.jobs.get(job_id)["state"], "uncertain")

    def test_helper_exit_in_each_state(self):
        ids = self.make_rows()
        self.jobs.helper_stopped(1)
        expected = {"uploading": "failed", "sending": "uncertain", "sent": "unconfirmed", "printing": "printing",
                    "attention": "attention", "unconfirmed": "unconfirmed", "failed": "failed", "uncertain": "uncertain"}
        for state, job_id in ids.items():
            with self.subTest(state=state):
                job = self.jobs.get(job_id)
                self.assertEqual(job["state"], expected[state])
                if state in ("uploading", "sending", "sent"):
                    self.assertEqual(job["error"], "helper_stopped")
        # A late ready from the stopped process gets no go.
        self.ready(job_id=ids["uploading"])
        self.assertEqual(self.link.commands("send"), [])

    def test_idempotent_post_and_conflict(self):
        job, created = self.jobs.submit(request())
        again, created_again = self.jobs.submit(request())
        self.assertEqual((created, created_again, again["job_id"]), (True, False, JOB))
        self.assertEqual(len(self.link.commands("start")), 1)
        self.assertCode("job_id_conflict", lambda: self.jobs.submit(request(task_name="Other")))
        # A repeat is answered even after the helper went away; still one start.
        self.link.state = "unavailable"
        self.assertFalse(self.jobs.submit(request())[1])
        self.assertEqual(len(self.link.commands("start")), 1)

    def test_void_before_and_after_post(self):
        self.assertEqual(self.jobs.void(OTHER), {"voided": True})
        self.assertEqual(self.jobs.void(OTHER), {"voided": True})
        self.assertCode("job_voided", lambda: self.jobs.submit(request(job_id=OTHER)))
        self.assertCode("not_found", lambda: self.jobs.get(OTHER), 404)
        self.assertEqual(self.link.sent, [])
        self.assertIsNone(self.jobs.blocking_job())
        job, _ = self.jobs.submit(request())
        self.assertEqual(self.jobs.void(JOB)["job"]["job_id"], JOB)
        self.assertEqual(self.jobs.get(JOB)["state"], "uploading")
        self.assertCode("invalid_request", lambda: self.jobs.void("nope"), 400)

    def test_blocking_and_acknowledge_rules(self):
        self.jobs.submit(request())
        self.assertCode("print_job_in_progress", lambda: self.jobs.submit(request(job_id=OTHER)))
        self.assertCode("job_still_sending", lambda: self.jobs.acknowledge(JOB, {"checked": True}))
        self.ready()
        self.assertCode("job_still_sending", lambda: self.jobs.acknowledge(JOB, {"checked": True}))
        self.jobs.handle_event({"event": "result", "job_id": JOB, "outcome": "unknown", "err_code": None}, 1)
        self.assertEqual(self.jobs.blocking_job()["state"], "uncertain")
        self.assertCode("print_job_in_progress", lambda: self.jobs.submit(request(job_id=OTHER)))
        for body in ({}, {"checked": False}, {"checked": True, "x": 1}, None):
            self.assertCode("invalid_request", lambda: self.jobs.acknowledge(JOB, body), 400)
        job = self.jobs.acknowledge(JOB, {"checked": True})
        self.assertTrue(job["acknowledged"])
        self.assertEqual(job["state"], "uncertain")   # a flag only; nothing is replayed
        self.assertEqual(len(self.link.commands("send")), 1)
        self.assertIsNone(self.jobs.blocking_job())
        job, created = self.jobs.submit(request(job_id=OTHER))
        self.assertTrue(created)
        self.assertCode("not_found", lambda: self.jobs.acknowledge(str(uuid.uuid4()), {"checked": True}), 404)

    def test_attention_and_unconfirmed_block_until_acknowledged_printing_does_not(self):
        for value in ("attention", "unconfirmed", "printing"):
            with self.subTest(value=value):
                job_id = str(uuid.uuid4())
                self.jobs.submit(request(job_id=job_id))
                self.ready(job_id=job_id)
                self.jobs.handle_event({"event": "result", "job_id": job_id, "outcome": "sent", "err_code": 0}, 1)
                self.jobs.handle_event({"event": "watch", "job_id": job_id, "state": value}, 1)
                self.assertEqual(self.jobs.get(job_id)["state"], value)
                if value == "printing":
                    self.assertIsNone(self.jobs.blocking_job())
                    self.assertCode("job_still_sending", lambda: self.jobs.acknowledge(job_id, {"checked": True}))
                else:
                    self.assertEqual(self.jobs.blocking_job()["job_id"], job_id)
                    self.jobs.acknowledge(job_id, {"checked": True})
                    self.assertIsNone(self.jobs.blocking_job())

    def test_not_sent_result_and_protocol_mapping(self):
        cases = [
            ("uploading", {"event": "not_sent", "stage": "upload", "code": "remote_rejected"}, "failed", "remote_rejected"),
            ("uploading", {"event": "not_sent", "stage": "command", "code": "go_timeout"}, "failed", "go_timeout"),
            ("uploading", {"event": "result", "outcome": "sent", "err_code": 0}, "uncertain", "helper_protocol_error"),
            ("sending", {"event": "not_sent", "stage": "command", "code": "printer_busy"}, "failed", "printer_busy"),
            ("sending", {"event": "not_sent", "stage": "preflight", "code": "x"}, "uncertain", "helper_protocol_error"),
            ("sending", {"event": "result", "outcome": "refused", "err_code": 7, "reason": "busy\x00"}, "failed", "printer_refused"),
            ("sending", {"event": "result", "outcome": "unknown"}, "uncertain", "printer_reply_unknown"),
            ("sending", {"event": "result", "outcome": "sent", "err_code": 5}, "uncertain", "printer_reply_unknown"),
            ("sending", {"event": "result", "outcome": "maybe"}, "uncertain", "printer_reply_unknown"),
        ]
        for start, event, state, error in cases:
            with self.subTest(start=start, event=event):
                job_id = str(uuid.uuid4())
                self.jobs.db.execute("UPDATE lan_print_jobs SET acknowledged=1")
                self.jobs.db.execute("UPDATE lan_print_jobs SET state='failed' WHERE state IN ('uploading','sending','sent')")
                self.jobs.submit(request(job_id=job_id))
                if start == "sending":
                    self.ready(job_id=job_id)
                self.jobs.handle_event({**event, "job_id": job_id}, 1)
                job = self.jobs.get(job_id)
                self.assertEqual((job["state"], job["error"]), (state, error))
                for item in job["events"]:
                    self.assertTrue(all(k in ("event", "at", "stage", "state", "code", "outcome", "err_code", "reason",
                                              "confirmed_bytes") for k in item))

    def test_controller_watchdogs_only_move_to_safer_states(self):
        self.jobs.submit(request())
        self.clock.now += lp.UPLOAD_DEADLINE_SECONDS
        self.assertEqual((self.jobs.get(JOB)["state"], self.jobs.get(JOB)["error"]), ("failed", "upload_timeout"))
        self.ready()
        self.assertEqual(self.link.commands("send"), [])
        self.jobs.submit(request(job_id=OTHER))
        self.ready(job_id=OTHER)
        self.clock.now += lp.RESULT_DEADLINE_SECONDS
        self.assertEqual((self.jobs.get(OTHER)["state"], self.jobs.get(OTHER)["error"]), ("uncertain", "result_timeout"))
        self.jobs.acknowledge(OTHER, {"checked": True})
        third = str(uuid.uuid4())
        self.jobs.submit(request(job_id=third))
        self.ready(job_id=third)
        self.jobs.handle_event({"event": "result", "job_id": third, "outcome": "sent", "err_code": 0}, 1)
        self.clock.now += lp.WATCH_DEADLINE_SECONDS
        self.assertEqual(self.jobs.status()["active"]["state"], "unconfirmed")
        self.assertEqual(self.jobs.get(third)["error"], "watch_timeout")

    def test_preflight_refusals(self):
        self.fence_code = "printer_action_unresolved"
        self.assertCode("printer_action_unresolved", lambda: self.jobs.submit(request()))
        self.fence_code = "print_job_in_progress"
        self.assertCode("print_job_in_progress", lambda: self.jobs.submit(request()))
        self.fence_code = None
        self.assertCode("controller_changed", lambda: self.jobs.submit(request(session_id=OTHER)))
        for state, code in (("credential_unavailable", "credential_unavailable"), ("starting", "printer_link_unavailable"),
                            ("unavailable", "printer_link_unavailable")):
            self.link.state = state
            self.assertCode(code, lambda: self.jobs.submit(request()))
        self.link.state = "ready"
        self.assertCode("artifact_missing", lambda: self.jobs.submit(request(artifact_id=OTHER)))
        self.assertCode("artifact_missing", lambda: self.jobs.submit(request(artifact_sha256="b" * 64)))
        self.assertCode("artifact_missing", lambda: self.jobs.submit(request(artifact_byte_count=815314)))
        self.assertCode("plate_not_in_artifact", lambda: self.jobs.submit(request(plate_index=3)))
        self.artifact["byte_count"] = lp.LEGACY_PACKAGE_BYTES + 1
        self.assertCode("package_too_large", lambda: self.jobs.submit(request(artifact_byte_count=lp.LEGACY_PACKAGE_BYTES + 1)))
        self.assertEqual(self.link.sent, [])
        self.assertIsNone(self.raw_row())   # nothing recorded for a refused request

    def test_disabled_keeps_ledger_but_refuses_prints(self):
        self.jobs.submit(request())
        jobs = self.reopen(enabled=False, link=None)
        self.assertCode("lan_print_disabled", lambda: jobs.submit(request(job_id=OTHER)))
        self.assertCode("lan_print_disabled", lambda: jobs.nozzle_mapping({"request_id": OTHER, "body": QUERY}))
        self.assertEqual(jobs.get(JOB)["state"], "failed")
        self.assertEqual(jobs.void(OTHER), {"voided": True})
        status = jobs.status()
        self.assertEqual((status["enabled"], status["helper"]), (False, "unavailable"))

    def test_database_is_private_wal_full(self):
        self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o600)
        self.jobs.submit(request())
        for suffix in ("-wal", "-shm"):
            extra = Path(str(self.path) + suffix)
            if extra.exists():
                self.assertEqual(stat.S_IMODE(extra.stat().st_mode) & 0o077, 0)
        self.assertEqual(self.jobs.db.execute("PRAGMA journal_mode").fetchone()[0], "wal")
        self.assertEqual(self.jobs.db.execute("PRAGMA synchronous").fetchone()[0], 2)
        loose = self.root / "loose.sqlite3"
        loose.write_bytes(b"")
        loose.chmod(0o644)
        self.assertCode("private_database_required", lambda: LanPrintJobs(
            loose, self.link, enabled=True, artifact_lookup=lambda a: None, controller_id=CONTROLLER,
            session_id=SESSION), 500)

    def test_no_token_or_secret_in_job_status_or_ledger(self):
        self.jobs.submit(request())
        self.jobs.handle_event({"event": "ready", "job_id": JOB, "token": TOKEN, "printer_file": "studio-a1.3mf",
                                "report_age_ms": 10, "access_code": "12345678", "password": "x"}, 1)
        self.jobs.handle_event({"event": "result", "job_id": JOB, "outcome": "sent", "err_code": 0,
                                "access_code": "12345678"}, 1)
        dumped = json.dumps([self.jobs.get(JOB), self.jobs.status()])
        raw = self.path.read_bytes() + (Path(str(self.path) + "-wal").read_bytes()
                                        if Path(str(self.path) + "-wal").exists() else b"")
        for secret in (TOKEN, "12345678", "password"):
            self.assertNotIn(secret, dumped)
            self.assertNotIn(secret.encode(), raw)

    def test_status_shape(self):
        status = self.jobs.status()
        self.assertEqual(status, {"enabled": True, "helper": "ready", "max_package_bytes": lp.LEGACY_PACKAGE_BYTES, "blocking_job_id": None, "blocking_state": None,
                                  "active": None})
        self.jobs.submit(request())
        status = self.jobs.status()
        self.assertEqual((status["blocking_job_id"], status["blocking_state"]), (JOB, "uploading"))
        self.assertNotIn("events", status["active"])
        self.assertEqual(status["active"]["job_id"], JOB)
        self.jobs.handle_event({"event": "not_sent", "job_id": JOB, "stage": "upload", "code": "remote_rejected"}, 1)
        status = self.jobs.status()
        self.assertIsNone(status["blocking_job_id"])
        self.assertEqual(status["active"]["state"], "failed")   # the iPad still sees its last job

    def test_status_names_the_printer_only_as_a_digest_when_known(self):
        digest = hashlib.sha256(b"SYNTHETIC12345").hexdigest()
        jobs = self.reopen(printer_serial_sha256=digest)
        status = jobs.status()
        self.assertEqual(status["printer_serial_sha256"], digest)
        self.assertEqual(set(status), {"enabled", "helper", "max_package_bytes", "blocking_job_id", "blocking_state", "active",
                                       "printer_serial_sha256"})
        self.assertNotIn("SYNTHETIC12345", json.dumps(status))
        for bad in (None, digest.upper(), digest[:-1], "SYNTHETIC12345", 5, b"x"):
            with self.subTest(bad=bad):
                self.assertNotIn("printer_serial_sha256", self.reopen(printer_serial_sha256=bad).status())
        # With LAN printing off no printer is driven, so none is named.
        self.assertNotIn("printer_serial_sha256",
                         self.reopen(printer_serial_sha256=digest, enabled=False, link=None).status())

    def test_nozzle_mapping_query_is_read_only_and_bounded(self):
        def reply(command):
            self.jobs.handle_event({"event": "nozzle_mapping", "request_id": command["request_id"],
                                    "reply": {"result": "success", "mapping": [0, 1]}}, 1)
        self.link.on_send = reply
        result = self.jobs.nozzle_mapping({"request_id": OTHER, "body": QUERY})
        self.assertEqual(result, {"request_id": OTHER, "reply": {"result": "success", "mapping": [0, 1]}})
        self.assertEqual(self.link.sent[-1][0], {"cmd": "nozzle_mapping", "request_id": OTHER, "body": QUERY})
        self.assertCode("mapping_rate_limited", lambda: self.jobs.nozzle_mapping({"request_id": JOB, "body": QUERY}), 429)
        self.clock.now += 5
        self.link.on_send = None
        self.assertCode("mapping_timeout", lambda: self.jobs.nozzle_mapping({"request_id": JOB, "body": QUERY}, timeout=0.05), 504)
        for bad in ({"request_id": JOB}, {"request_id": JOB, "body": {"command": "project_file"}},
                    {"request_id": JOB, "body": {"sequence_id": "1"}}, {"request_id": "x", "body": QUERY}):
            self.assertCode("invalid_request", lambda: self.jobs.nozzle_mapping(bad), 400)
        self.clock.now += 5
        self.link.state = "starting"
        self.assertCode("printer_link_unavailable", lambda: self.jobs.nozzle_mapping({"request_id": JOB, "body": QUERY}))

    def test_mapping_body_is_refused_unless_the_helper_would_accept_it(self):
        # The helper's LinkCommand.parse: non-empty, allow-listed keys only, at
        # most 32 KiB as Foundation encodes it, inside a 64 KiB command line.
        limit = lp.MAPPING_BODY_BYTES - lp.MAPPING_BODY_MARGIN
        overhead = len('{"fila_info":[""]}')
        deep = []
        for _ in range(100_000):
            deep = [deep]
        bad_bodies = [{}, [], None, "x", {"command": "get_auto_nozzle_mapping"},
                      {"command": "get_auto_nozzle_mapping", "version": 1}, {"version": 1, "sequence_id": "1"},
                      {"fila_id": [1]}, {"version": 1, "extra": True}, {"version": float("nan")},
                      {"fila_info": ["x" * (limit - overhead + 1)]},
                      {"fila_info": ["/" * ((limit - overhead) // 2 + 1)]},   # "/" is written as "\/"
                      {"fila_info": ["\U0001F600" * 7000]},   # 28 KB body, but an 84 KB escaped command line
                      {"fila_info": deep}]
        for index, body in enumerate(bad_bodies):
            with self.subTest(case=index):
                self.assertCode("invalid_request", lambda: self.jobs.nozzle_mapping({"request_id": JOB, "body": body}), 400)
        self.assertEqual(self.link.sent, [])                 # nothing reached the helper
        self.assertIsNone(self.jobs.last_mapping_query)     # and no rate-limit slot was spent
        self.link.on_send = lambda command: self.jobs.handle_event(
            {"event": "nozzle_mapping", "request_id": command["request_id"], "reply": {"mapping": [1]}}, 1)
        for key in sorted(lp.MAPPING_BODY_KEYS):
            self.clock.now += 5
            self.assertEqual(self.jobs.nozzle_mapping({"request_id": JOB, "body": {key: 0}})["reply"], {"mapping": [1]})
        self.clock.now += 5
        largest = {"fila_info": ["x" * (limit - overhead)]}
        self.assertEqual(self.jobs.nozzle_mapping({"request_id": JOB, "body": largest})["reply"], {"mapping": [1]})
        self.assertEqual(self.link.sent[-1][0]["body"], largest)

    def test_helper_error_ends_the_hotend_query_at_once(self):
        cases = [("mapping_busy", "mapping_busy", 409), ("print_job_in_progress", "print_job_in_progress", 409),
                 ("credential_unavailable", "credential_unavailable", 409), ("mapping_timeout", "mapping_timeout", 504),
                 ("invalid_mapping_query", "invalid_request", 400), ("printer_unreachable", "printer_unreachable", 502),
                 ("connection_lost", "connection_lost", 502), ("mapping_send_failed", "mapping_send_failed", 502),
                 ("event_unencodable", "event_unencodable", 502), ("Not A Code!", "mapping_failed", 502),
                 (None, "mapping_failed", 502), (["x"], "mapping_failed", 502)]
        for helper_code, code, status in cases:
            with self.subTest(helper_code=helper_code):
                self.clock.now += 5
                request_id = str(uuid.uuid4())

                def fail(command, helper_code=helper_code):
                    event = {"event": "error", "request_id": command["request_id"]}
                    if helper_code is not None:
                        event["code"] = helper_code
                    self.jobs.handle_event(event, 1)
                self.link.on_send = fail
                started = time.monotonic()
                self.assertCode(code, lambda: self.jobs.nozzle_mapping({"request_id": request_id, "body": QUERY},
                                                                      timeout=10), status)
                self.assertLess(time.monotonic() - started, 2, "answered at once, not after the timeout")
        self.assertEqual(self.jobs.mapping_waiters, {})

    def test_helper_error_events_never_touch_a_job(self):
        self.jobs.submit(request())
        self.ready()
        before = tuple(self.raw_row())
        for event in ({"event": "error", "code": "connection_lost"}, {"event": "error", "code": "x", "job_id": JOB},
                      {"event": "error", "code": "x", "request_id": JOB}, {"event": "error", "request_id": 5},
                      {"event": "error", "code": "not_sent", "job_id": JOB, "stage": "command"}):
            self.jobs.handle_event(event, 1)
        self.assertEqual(tuple(self.raw_row()), before)
        self.assertEqual(self.jobs.get(JOB)["state"], "sending")


class ServiceIntegrationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.clock = Clock()
        self.service = ControllerService(self.root / "state", CONTROLLER, clock=lambda: self.clock.now,
                                         wall=lambda: self.clock.wall)
        self.addCleanup(self.service.close)
        data = test_controller.package()
        self.sha = hashlib.sha256(data).hexdigest()
        self.service.upload(ARTIFACT, self.sha, len(data), io.BytesIO(data))
        self.size = len(data)
        self.link = FakeLink()
        self.serial_sha = hashlib.sha256(b"SYNTHETIC12345").hexdigest()
        self.jobs = LanPrintJobs(self.service.root / "lan-prints.sqlite3", self.link, enabled=True,
                                 artifact_lookup=self.service.lan_print_artifact,
                                 fence=lambda: self.service.lan_print_fence(self.serial_sha),
                                 controller_id=CONTROLLER, session_id=self.service.session_id)
        self.addCleanup(self.jobs.close)

    def body(self, **changes):
        return request(session_id=self.service.session_id, artifact_sha256=self.sha, artifact_byte_count=self.size,
                       **changes)

    def insert_job(self, kind, state, printer="synthetic-printer"):
        job_id = str(uuid.uuid4())
        self.service.db.execute("INSERT INTO jobs(id,body_sha,kind,printer,parameters,artifact,state,created,expires,updated) "
                                "VALUES(?,?,?,?,?,?,?,?,?,?)", (job_id, "0" * 64, kind, printer, "{}", None, state,
                                                                self.clock.wall, self.clock.wall + 300, self.clock.wall))
        return job_id

    def snapshot(self):
        return [tuple(r) for r in self.service.db.execute("SELECT * FROM jobs ORDER BY id").fetchall()]

    def test_stored_artifact_plate_list_is_checked(self):
        record = self.service.lan_print_artifact(ARTIFACT)
        self.assertEqual((record["sha256"], record["byte_count"], record["plates"]), (self.sha, self.size, [1]))
        self.assertIsNone(self.service.lan_print_artifact(OTHER))
        with self.assertRaises(LanPrintError) as raised:
            self.jobs.submit(self.body(plate_index=2))
        self.assertEqual(raised.exception.code, "plate_not_in_artifact")
        job, created = self.jobs.submit(self.body())
        self.assertTrue(created)
        self.assertEqual(self.link.sent[0][0]["artifact_path"], str(record["path"]))

    def test_physical_fence_passthrough_is_read_only(self):
        self.insert_job("prepare_print", "uncertain")   # Connect staging only: not fenced (D4)
        self.assertIsNone(self.service.lan_print_fence(self.serial_sha))
        home = self.insert_job("home", "uncertain", printer="another-label")
        before = self.snapshot()
        changes = self.service.db.total_changes
        self.assertEqual(self.service.lan_print_fence(self.serial_sha), "printer_action_unresolved")
        with self.assertRaises(LanPrintError) as raised:
            self.jobs.submit(self.body())
        self.assertEqual(raised.exception.code, "printer_action_unresolved")
        self.assertEqual((self.snapshot(), self.service.db.total_changes), (before, changes))
        self.service.db.execute("UPDATE jobs SET state='failed' WHERE id=?", (home,))
        running = self.insert_job("print", "running")
        self.assertEqual(self.service.lan_print_fence(self.serial_sha), "print_job_in_progress")
        self.service.db.execute("UPDATE jobs SET state='failed' WHERE id=?", (running,))
        self.assertIsNone(self.service.lan_print_fence(self.serial_sha))
        self.assertTrue(self.jobs.submit(self.body())[1])

    def test_status_key_is_beside_bridge_print_and_not_a_capability(self):
        before = self.service.status()
        self.assertNotIn("lan_print", before)
        self.service.lan_print = self.jobs
        status = self.service.status()
        self.assertEqual(set(status["capabilities"]), set(before["capabilities"]))
        self.assertEqual(status["capabilities"], before["capabilities"])
        self.assertEqual(set(status["lan_print"]), {"enabled", "helper", "max_package_bytes", "blocking_job_id", "blocking_state", "active", "admission_blocker"})
        self.assertEqual(status["lan_print"]["max_package_bytes"], 30 * 1048576)
        self.assertFalse(any(k.startswith("lan") for k in status["capabilities"]))

    def test_artifact_lookup_never_runs_under_the_ledger_lock(self):
        """Regression (lock order): submit's artifact lookup takes the service
        lock, so it must not run while the ledger lock is held, or a thread
        holding the service lock and calling status() (which takes the ledger
        lock) deadlocks with it. Bounded waits: the old order fails here
        instead of hanging the suite."""
        self.service.lan_print = self.jobs
        in_lookup, status_done = threading.Event(), threading.Event()
        results = {}

        def lookup(artifact_id):
            in_lookup.set()
            results["status_during_lookup"] = status_done.wait(5)
            if not results["status_during_lookup"]:
                return None   # the old order: give up so that nothing hangs
            return self.service.lan_print_artifact(artifact_id)

        def supervisor():
            in_lookup.wait(5)
            with self.service.lock:   # what supervisor._prepare_existing_print_review used to do
                results["status"] = self.service.status()
            status_done.set()

        def submit():
            try:
                results["submit"] = self.jobs.submit(self.body())
            except LanPrintError as error:
                results["submit"] = error.code

        self.jobs.artifact_lookup = lookup
        threads = [threading.Thread(target=supervisor, daemon=True), threading.Thread(target=submit, daemon=True)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(15)
        self.assertFalse(any(thread.is_alive() for thread in threads), "deadlock")
        self.assertTrue(results["status_during_lookup"], "status() was blocked while the artifact was looked up")
        self.assertIsNone(results["status"]["lan_print"]["blocking_job_id"])
        job, created = results["submit"]
        self.assertTrue(created)
        self.assertEqual(job["state"], "uploading")

    def test_precomputed_artifact_record_keeps_the_check_order(self):
        # The record is read before the lock now; the refusals keep their order.
        self.link.state = "starting"
        with self.assertRaises(LanPrintError) as raised:
            self.jobs.submit(self.body(artifact_id=OTHER))
        self.assertEqual(raised.exception.code, "printer_link_unavailable")
        self.link.state = "ready"
        for value in (None, [], "x", {"sha256": "0" * 64}):
            self.jobs.artifact_lookup = lambda artifact_id, value=value: value
            with self.assertRaises(LanPrintError) as raised:
                self.jobs.submit(self.body())
            self.assertEqual(raised.exception.code, "artifact_missing")
        self.assertEqual(self.link.sent, [])


class ReverseFenceTests(test_controller.ControllerFixture, unittest.TestCase):
    """The controller's other print paths honour the LAN ledger, read-only:
    jobs-ledger physical starts (print, home, jog, ams_dry_start) and bridge prints."""

    def setUp(self):
        super().setUp()
        self.link = FakeLink()
        self.artifact = {"sha256": SHA, "byte_count": 815313, "plates": [1], "path": self.root / "a.3mf"}
        self.jobs = LanPrintJobs(self.service.root / "lan-prints.sqlite3", self.link, enabled=True,
                                 artifact_lookup=lambda a: self.artifact if a == ARTIFACT else None,
                                 controller_id=CONTROLLER, session_id=SESSION,
                                 wall=lambda: self.clock.wall_time, clock=lambda: self.clock.monotonic)
        self.addCleanup(self.jobs.close)
        self.service.lan_print = self.jobs
        self.jobs.submit(request())
        self.lock_held = []
        fence_code = self.jobs.fence_code

        def spy():
            self.lock_held.append(self.service.lock._is_owned())
            return fence_code()
        self.jobs.fence_code = spy

    def lan(self, state, acknowledged=0):
        self.jobs.db.execute("UPDATE lan_print_jobs SET state=?, acknowledged=? WHERE job_id=?", (state, acknowledged, JOB))

    def lan_rows(self):
        return [tuple(r) for r in self.jobs.db.execute("SELECT * FROM lan_print_jobs ORDER BY job_id").fetchall()]

    def test_lan_states_block_jobs_ledger_physical_starts(self):
        self.ready()
        cases = [("uploading", 0, "print_job_in_progress"), ("sending", 0, "print_job_in_progress"),
                 ("sent", 0, "print_job_in_progress"), ("uncertain", 0, "printer_action_unresolved"),
                 ("attention", 0, "printer_action_unresolved"), ("unconfirmed", 0, "printer_action_unresolved")]
        for state, acknowledged, code in cases:
            self.lan(state, acknowledged)
            before = self.lan_rows()
            for kind in ("jog", "home"):
                with self.subTest(state=state, kind=kind):
                    self.assertCode(code, lambda: self.service.submit(self.body(kind)))
            # ams_dry_start and print are refused by the same check, before any readiness.
            self.assertCode(code, lambda: self.service.submit(self.body(
                "ams_dry_start", parameters={"ams_id": "0", "temperature_c": 55, "duration_minutes": 60})))
            # Non-physical requests are not fenced.
            self.assertEqual(self.service.submit(self.body("refresh_status"))[0]["kind"], "refresh_status")
            self.assertEqual(self.lan_rows(), before, "the fence never changes a LAN row")
            self.service.db.execute("UPDATE jobs SET state='failed' WHERE state IN ('accepted','awaiting_execution')")
        for state, acknowledged in (("uncertain", 1), ("attention", 1), ("unconfirmed", 1), ("failed", 0),
                                    ("printing", 0)):
            with self.subTest(state=state, acknowledged=acknowledged):
                self.lan(state, acknowledged)
                job, created = self.service.submit(self.body("jog"))
                self.assertTrue(created)
                self.service.db.execute("UPDATE jobs SET state='failed' WHERE id=?", (job["id"],))
        self.assertTrue(self.lock_held)
        self.assertFalse(any(self.lock_held), "read without the service lock held")

    def test_repeat_of_an_admitted_request_still_answers_while_fenced(self):
        self.ready()
        self.lan("failed")
        raw = self.body("jog")
        first, created = self.service.submit(raw)
        self.lan("sending")
        again, repeated = self.service.submit(raw)
        self.assertEqual((again, created, repeated), (first, True, False))

    def test_queued_physical_start_waits_and_dispatch_rechecks(self):
        self.ready()
        self.lan("failed")
        job, _ = self.service.submit(self.body("jog"))
        self.lan("uploading")
        self.assertIsNone(self.service.claim_next("synthetic-worker"))
        self.assertEqual(self.service.get_job(job["id"])["state"], "accepted")
        self.lan("failed")
        claim = self.service.claim_next("synthetic-worker")
        self.assertEqual(claim["job"]["id"], job["id"])
        self.lan("sending")
        self.assertCode("print_job_in_progress", lambda: self.service.mark_running(job["id"], claim["claim_token"]))
        self.assertEqual(self.service.get_job(job["id"])["state"], "awaiting_execution")
        self.lan("uncertain")
        self.assertCode("printer_action_unresolved", lambda: self.service.mark_running(job["id"], claim["claim_token"]))
        self.lan("uncertain", 1)
        self.service.mark_running(job["id"], claim["claim_token"])
        self.assertEqual(self.service.get_job(job["id"])["state"], "running")
        self.assertFalse(any(self.lock_held))

    def test_unreadable_ledger_fails_closed_and_absent_ledger_is_open(self):
        self.ready()
        def broken():
            raise sqlite3.ProgrammingError("closed")
        self.jobs.fence_code = broken
        self.assertEqual(self.service.lan_print_block(), "printer_action_unresolved")
        self.assertCode("printer_action_unresolved", lambda: self.service.submit(self.body("jog")))
        self.service.lan_print = None
        self.assertIsNone(self.service.lan_print_block())
        self.assertTrue(self.service.submit(self.body("jog"))[1])

    def test_bridge_prints_honour_the_lan_ledger(self):
        import test_bridge_print as bridge_fixture
        from controller.server.bridge_print import BridgePrintError, BridgePrintJobs
        artifact = self.root / (bridge_fixture.SHA + "-" + bridge_fixture.ARTIFACT + ".3mf")
        artifact.write_bytes(b"3mf")
        bridge = bridge_fixture.FakeBridge()
        prints = BridgePrintJobs(self.root / "bridge-prints.sqlite3", bridge,
                                 lambda a, s: artifact if (a, s) == (bridge_fixture.ARTIFACT, bridge_fixture.SHA) else None,
                                 controller_id=bridge_fixture.CONTROLLER, session_id=bridge_fixture.SESSION,
                                 refresh_wait=0.1, fence=self.service.lan_print_block)
        self.addCleanup(prints.db.close)
        for state, code in (("uploading", "print_job_in_progress"), ("sent", "print_job_in_progress"),
                            ("uncertain", "printer_action_unresolved")):
            self.lan(state)
            with self.assertRaises(BridgePrintError) as raised:
                prints.submit(bridge_fixture.request())
            self.assertEqual(raised.exception.code, code)
        self.assertEqual(bridge.commands, [])
        self.lan("uncertain", 1)
        job, created = prints.submit(bridge_fixture.request())
        self.assertTrue(created)
        self.assertEqual(len(bridge.commands), 1)
        self.assertFalse(any(self.lock_held))


class HTTPRouteTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.cert_dir = tempfile.TemporaryDirectory()
        root = Path(cls.cert_dir.name)
        config = root / "openssl.cnf"
        config.write_text("[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n[dn]\nCN=localhost\n[ext]\n"
                          "subjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=critical,CA:TRUE\n")
        cls.cert, cls.key = root / "cert.pem", root / "key.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-config", str(config),
                        "-keyout", str(cls.key), "-out", str(cls.cert)], stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, check=True)

    @classmethod
    def tearDownClass(cls):
        cls.cert_dir.cleanup()

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.service = ControllerService(self.root / "state", CONTROLLER)
        self.addCleanup(self.service.close)
        data = test_controller.package()
        self.sha, self.size = hashlib.sha256(data).hexdigest(), len(data)
        self.service.upload(ARTIFACT, self.sha, self.size, io.BytesIO(data))
        self.link = FakeLink()
        self.token = secrets.token_urlsafe(32)
        self.server = ControllerHTTPServer(("127.0.0.1", 0), self.service, self.token, self.cert, self.key)
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        self.thread.start()
        self.addCleanup(self.stop)
        self.context = ssl.create_default_context(cafile=str(self.cert))

    def enable(self, enabled=True):
        self.jobs = LanPrintJobs(self.service.root / "lan-prints.sqlite3", self.link if enabled else None,
                                 enabled=enabled, artifact_lookup=self.service.lan_print_artifact,
                                 fence=lambda: self.service.lan_print_fence(None), controller_id=CONTROLLER,
                                 session_id=self.service.session_id)
        self.addCleanup(self.jobs.close)
        self.service.lan_print = self.jobs

    def stop(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)

    def call(self, method, path, body=None, *, token=True, content_type="application/json", content_length=None):
        connection = http.client.HTTPSConnection("127.0.0.1", self.server.server_port, context=self.context, timeout=5)
        headers = {"Authorization": "Bearer " + self.token} if token else {}
        raw = None
        if body is not None:
            raw = body if isinstance(body, bytes) else json.dumps(body).encode()
            headers["Content-Type"] = content_type
        if content_length is not None:
            headers["Content-Length"] = str(content_length)
        connection.request(method, path, body=raw, headers=headers)
        response = connection.getresponse()
        result = (response.status, json.loads(response.read()))
        connection.close()
        return result

    def body(self, **changes):
        return request(session_id=self.service.session_id, artifact_sha256=self.sha, artifact_byte_count=self.size,
                       **changes)

    def test_unconfigured_controller_refuses_every_route(self):
        self.assertNotIn("lan_print", self.call("GET", "/v1/status")[1])
        for method, path, body in (("POST", "/v1/lan-prints", self.body()), ("GET", "/v1/lan-prints/" + JOB, None),
                                   ("POST", "/v1/lan-prints/" + JOB + "/void", None),
                                   ("POST", "/v1/lan-prints/" + JOB + "/acknowledge", {"checked": True}),
                                   ("POST", "/v1/lan-prints/nozzle-mapping", {"request_id": JOB, "body": {}})):
            code, reply = self.call(method, path, body)
            self.assertEqual((code, reply["error"]["code"]), (409, "lan_print_disabled"))

    def test_post_returns_202_without_waiting_and_routes_follow_the_job(self):
        self.enable()
        self.assertEqual(self.call("POST", "/v1/lan-prints", self.body(), token=False)[0], 401)
        started = time.monotonic()
        code, reply = self.call("POST", "/v1/lan-prints", self.body())
        self.assertLess(time.monotonic() - started, 3)
        self.assertEqual((code, reply["created"], reply["job"]["state"]), (202, True, "uploading"))
        code, reply = self.call("POST", "/v1/lan-prints", self.body())
        self.assertEqual((code, reply["created"]), (200, False))
        self.assertEqual(len(self.link.commands("start")), 1)
        code, reply = self.call("POST", "/v1/lan-prints", self.body(task_name="Other"))
        self.assertEqual((code, reply["error"]["code"]), (409, "job_id_conflict"))
        code, reply = self.call("POST", "/v1/lan-prints", self.body(job_id=OTHER))
        self.assertEqual((code, reply["error"]["code"]), (409, "print_job_in_progress"))
        self.assertEqual(self.call("GET", "/v1/lan-prints/" + JOB)[1]["job"]["job_id"], JOB)
        self.assertEqual(self.call("GET", "/v1/lan-prints/" + str(uuid.uuid4()))[0], 404)
        status = self.call("GET", "/v1/status")[1]
        self.assertEqual(status["lan_print"]["blocking_job_id"], JOB)
        self.assertNotIn("lan_print", status["capabilities"])
        code, reply = self.call("POST", "/v1/lan-prints/" + JOB + "/acknowledge", {"checked": True})
        self.assertEqual((code, reply["error"]["code"]), (409, "job_still_sending"))
        self.jobs.handle_event({"event": "ready", "job_id": JOB, "token": TOKEN, "report_age_ms": 5}, 1)
        self.jobs.handle_event({"event": "result", "job_id": JOB, "outcome": "unknown"}, 1)
        code, reply = self.call("POST", "/v1/lan-prints/" + JOB + "/acknowledge", {"checked": True})
        self.assertEqual((code, reply["job"]["state"], reply["job"]["acknowledged"]), (200, "uncertain", True))
        self.assertEqual(self.call("POST", "/v1/lan-prints/" + JOB + "/void")[1]["job"]["job_id"], JOB)

    def test_void_tombstone_and_lost_reply_recovery(self):
        self.enable()
        self.assertEqual(self.call("GET", "/v1/lan-prints/" + OTHER)[0], 404)
        self.assertEqual(self.call("POST", "/v1/lan-prints/" + OTHER + "/void"), (200, {"voided": True}))
        self.assertEqual(self.call("POST", "/v1/lan-prints/" + OTHER + "/void", {}), (200, {"voided": True}))
        code, reply = self.call("POST", "/v1/lan-prints", self.body(job_id=OTHER))
        self.assertEqual((code, reply["error"]["code"]), (409, "job_voided"))
        self.assertEqual(self.call("POST", "/v1/lan-prints/" + OTHER + "/void", {"x": 1})[0], 400)
        self.assertEqual(self.link.sent, [])

    def test_limits_content_type_and_schema_errors(self):
        self.enable()
        code, reply = self.call("POST", "/v1/lan-prints", self.body(), content_type="text/plain")
        self.assertEqual(code, 415)
        # Rejection is based on the declared length, before reading any body.
        # Sending the oversized body races the server's intentional TLS close.
        code, reply = self.call("POST", "/v1/lan-prints", b"", content_length=70 << 10)
        self.assertEqual(code, 413)
        code, reply = self.call("POST", "/v1/lan-prints", {**self.body(), "url": "ftp:///x"})
        self.assertEqual((code, reply["error"]["code"]), (400, "invalid_request"))
        code, reply = self.call("POST", "/v1/lan-prints", self.body(plate_index=2))
        self.assertEqual((code, reply["error"]["code"]), (409, "plate_not_in_artifact"))
        code, reply = self.call("POST", "/v1/lan-prints", self.body(controller_id=OTHER))
        self.assertEqual((code, reply["error"]["code"]), (409, "controller_changed"))
        self.link.state = "credential_unavailable"
        code, reply = self.call("POST", "/v1/lan-prints", self.body())
        self.assertEqual((code, reply["error"]["code"]), (409, "credential_unavailable"))
        self.assertEqual(self.link.sent, [])

    def test_disabled_flag_answers_lan_print_disabled_and_status_says_so(self):
        self.enable(enabled=False)
        code, reply = self.call("POST", "/v1/lan-prints", self.body())
        self.assertEqual((code, reply["error"]["code"]), (409, "lan_print_disabled"))
        status = self.call("GET", "/v1/status")[1]
        self.assertEqual(status["lan_print"]["enabled"], False)
        self.assertEqual(status["lan_print"]["helper"], "unavailable")

    def test_nozzle_mapping_route(self):
        self.enable()
        self.link.on_send = lambda command: self.jobs.handle_event(
            {"event": "nozzle_mapping", "request_id": command["request_id"], "reply": {"mapping": [1]}}, 1)
        code, reply = self.call("POST", "/v1/lan-prints/nozzle-mapping", {"request_id": JOB, "body": QUERY})
        self.assertEqual((code, reply), (200, {"mapping": {"request_id": JOB, "reply": {"mapping": [1]}}}))
        self.link.on_send = lambda command: self.jobs.handle_event(
            {"event": "error", "request_id": command["request_id"], "code": "mapping_busy"}, 1)
        self.jobs.last_mapping_query = None   # past the 3 s interval, without sleeping
        code, reply = self.call("POST", "/v1/lan-prints/nozzle-mapping", {"request_id": OTHER, "body": QUERY})
        self.assertEqual((code, reply["error"]["code"]), (409, "mapping_busy"))
        code, reply = self.call("POST", "/v1/lan-prints/nozzle-mapping", {"request_id": OTHER, "body": {}})
        self.assertEqual((code, reply["error"]["code"]), (400, "invalid_request"))


class WorkerConfigTests(unittest.TestCase):
    """supervised_server.load_worker_config validates the optional lan_print section."""
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.lan = {"enabled": True, "executable": "/Apps/printer-link/StudioPrinterLink.app/Contents/MacOS/StudioPrinterLink",
                    "executable_sha256": "c" * 64, "root": "/Apps/printer-link"}

    def write(self, **changes):
        value = {"executable": "/Apps/worker", "application": "/Apps/Connect.app", "executable_sha256": "d" * 64,
                 "printer_id": "synthetic-printer", "printer_label": "Synthetic", "adapter": "connect",
                 "expectedPrinterSerial": "SYNTHETIC12345",
                 "reports": {"enabled": True, "executable": "/Apps/reader", "executable_sha256": "e" * 64,
                             "host": "192.168.1.9", "request_initial_status": False}}
        value.update(changes)
        value = {k: v for k, v in value.items() if v is not None}
        path = self.root / "worker.json"
        if path.exists():
            path.unlink()
        path.write_text(json.dumps(value))
        path.chmod(0o600)
        return path

    def test_absent_disabled_and_enabled_sections(self):
        self.assertNotIn("lan_print", supervised_server.load_worker_config(self.write()))
        loaded = supervised_server.load_worker_config(self.write(lan_print={**self.lan, "enabled": False}))
        self.assertFalse(loaded["lan_print"]["enabled"])
        self.assertTrue(supervised_server.load_worker_config(self.write(lan_print=self.lan))["lan_print"]["enabled"])
        bad = [{**self.lan, "extra": 1}, {k: v for k, v in self.lan.items() if k != "root"},
               {**self.lan, "enabled": "yes"}, {**self.lan, "executable": "relative/exe"},
               {**self.lan, "executable": "/elsewhere/StudioPrinterLink"}, {**self.lan, "executable_sha256": "C" * 64},
               {**self.lan, "root": "/Apps/printer-link/../x"}, "on"]
        for value in bad:
            with self.subTest(value=value), self.assertRaises(SupervisorError):
                supervised_server.load_worker_config(self.write(lan_print=value))
        for changes in ({"reports": None}, {"reports": {"enabled": False}},
                        {"reports": {"enabled": True, "executable": "/Apps/reader", "executable_sha256": "e" * 64,
                                     "host": "169.254.1.9", "request_initial_status": False}}):
            with self.subTest(changes=changes), self.assertRaises(SupervisorError):
                supervised_server.load_worker_config(self.write(lan_print=self.lan, **changes))

    def test_disabled_wiring_launches_nothing_and_keeps_capabilities(self):
        service = ControllerService(self.root / "state", CONTROLLER)
        self.addCleanup(service.close)
        before = service.status()["capabilities"]
        worker = supervised_server.load_worker_config(self.write(lan_print={**self.lan, "enabled": False}))
        jobs, link = supervised_server.start_lan_print(service, worker)
        self.addCleanup(jobs.close)
        self.assertIsNone(link)
        status = service.status()
        self.assertEqual(status["capabilities"], before)
        self.assertEqual(status["lan_print"], {"enabled": False, "helper": "unavailable", "max_package_bytes": 30 * 1048576, "blocking_job_id": None,
                                               "blocking_state": None, "active": None, "admission_blocker": None})
        self.assertEqual(stat.S_IMODE((service.root / "lan-prints.sqlite3").stat().st_mode), 0o600)
        with self.assertRaises(LanPrintError) as raised:
            jobs.submit(request(session_id=service.session_id))
        self.assertEqual(raised.exception.code, "lan_print_disabled")

    def test_enabled_wiring_names_the_printer_digest_never_the_serial(self):
        service = ControllerService(self.root / "state", CONTROLLER)
        self.addCleanup(service.close)
        worker = supervised_server.load_worker_config(self.write(lan_print=self.lan))
        launched = []

        class Link:   # stands in for PrinterLink: no helper process is started
            def __init__(self, config, *, printer_host, serial, artifacts_root):
                self.listener = None

            def start(self):
                launched.append(True)

            def helper_state(self):
                return "ready"

            def ready_generation(self):
                return 1
        with mock.patch.object(supervised_server, "PrinterLink", Link):
            jobs, link = supervised_server.start_lan_print(service, worker)
        self.addCleanup(jobs.close)
        self.assertEqual(launched, [True])
        status = service.status()
        self.assertEqual(status["lan_print"]["printer_serial_sha256"], hashlib.sha256(b"SYNTHETIC12345").hexdigest())
        self.assertNotIn("SYNTHETIC12345", json.dumps(status))

    def test_startup_diagnostic_knows_the_stage(self):
        self.assertEqual(supervised_server.startup_diagnostic("lan_print", ValueError())["stage"], "lan_print")


try:
    from controller.tests import test_lifecycle as _lifecycle
    from controller import lifecycle as life
except ImportError:   # pragma: no cover - the guard suite lives beside the server package
    _lifecycle = None

if _lifecycle is not None:
    class LifecycleLanPrintTests(_lifecycle.LifecycleTests):
        """lifecycle.Policy validates the optional worker_config.lan_print pin."""
        def lan_policy(self, enabled=True, seal=True):
            policy = self.paired_motion_policy()
            self.helper_root = self.root / "printer-link"
            self.helper_root.mkdir(mode=0o700, exist_ok=True)
            self.helper_exe = self.helper_root / "StudioPrinterLink"
            self.helper_exe.write_bytes(b"synthetic printer link; never executed")
            self.helper_exe.chmod(0o600)
            self.lan = {"enabled": enabled, "executable": str(self.helper_exe),
                        "executable_sha256": life.digest(self.helper_exe.read_bytes()), "root": str(self.helper_root)}
            if seal:
                self.data["files"][str(self.helper_exe)] = self.seal(self.helper_exe, True)
            self.update_worker(lan_print=self.lan)
            return policy

        def test_lan_print_absent_or_disabled_behaves_as_before(self):
            self.paired_motion_policy()
            self.policy().configuration()
            self.lan_policy(enabled=False, seal=False)
            self.policy().configuration()
            self.update_worker(lan_print={**self.lan, "executable": "/nonexistent/root/exe", "root": "/nonexistent/root"})
            self.policy().configuration()
            self.assertEqual(self.ops.launches, [])

        def test_lan_print_enabled_requires_sealed_pinned_helper(self):
            self.lan_policy()
            self.policy().configuration()
            for change, code in (({"executable_sha256": "f" * 64}, "unsealed_lan_print_helper"),
                                 ({"extra": True}, "unqualified_lan_print"),
                                 ({"enabled": 1}, "unqualified_lan_print"),
                                 ({"root": "/"}, None),
                                 ({"executable": str(self.root / "elsewhere")}, "unqualified_lan_print")):
                with self.subTest(change=change):
                    self.update_worker(lan_print={**self.lan, **change})
                    if code is None:
                        with self.assertRaises(life.LifecycleError):
                            self.policy().configuration()
                    else:
                        self.assertBlocked(code, lambda: self.policy().configuration())
            self.update_worker(lan_print=self.lan)
            del self.data["files"][str(self.helper_exe)]
            self.assertBlocked("unsealed_lan_print_helper", lambda: self.policy().configuration())

        def test_lan_print_enabled_requires_private_root_and_private_printer(self):
            self.lan_policy()
            self.helper_root.chmod(0o755)
            self.assertBlocked("unsafe_private_directory", lambda: self.policy().configuration())
            self.helper_root.chmod(0o700)
            worker = json.loads(self.worker.read_bytes())
            for host in ("169.254.1.9", "8.8.8.8"):
                self.update_worker(reports={**worker["reports"], "host": host})
                with self.assertRaises(life.LifecycleError):
                    self.policy().configuration()

    LAN_LIFECYCLE_TESTS = ("test_lan_print_absent_or_disabled_behaves_as_before",
                           "test_lan_print_enabled_requires_sealed_pinned_helper",
                           "test_lan_print_enabled_requires_private_root_and_private_printer")


def load_tests(loader, tests, pattern):
    """Run only this module's tests (not the inherited lifecycle suite again)."""
    suite = unittest.TestSuite()
    for case in (RequestShapeTests, LedgerTests, ServiceIntegrationTests, HTTPRouteTests, WorkerConfigTests):
        suite.addTests(loader.loadTestsFromTestCase(case))
    if _lifecycle is not None:
        suite.addTests(LifecycleLanPrintTests(name) for name in LAN_LIFECYCLE_TESTS)
    return suite


if __name__ == "__main__":
    unittest.main()
