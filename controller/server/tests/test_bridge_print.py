"""Bridge print ledger: send at most once, never retry, uncertain blocks. No printer IO."""
import json
import tempfile
import threading
import unittest
from pathlib import Path

from controller.server.bridge_print import BridgePrintJobs, BridgePrintError, validate_request

CONTROLLER = "11111111-1111-4111-8111-111111111111"
SESSION = "22222222-2222-4222-8222-222222222222"
ARTIFACT = "33333333-3333-4333-8333-333333333333"
SHA = "a" * 64


def summary(state="IDLE"):
    return {"job_state": state, "job_name": "",
            "ams_units": [{"id": "0", "trays": [{"id": "0", "tray_type": "PLA"}, {"id": "1", "tray_type": ""},
                                                {"id": "3", "tray_type": "PETG"}]}],
            "external_spools": [{"id": "254", "tray_type": "PLA"}]}


class FakeBridge:
    def __init__(self):
        self.commands = []
        self.state = {"running": True, "server_connected": True, "print_supported": True,
                      "status_age_seconds": 2.0, "summary": summary()}
        self.reply = None
        self.requests = []
        self.on_refresh = None

    def request(self, name):
        self.requests.append(name)
        if self.on_refresh is not None:
            self.on_refresh()
        return True

    def snapshot(self):
        return dict(self.state)

    def send_command(self, command):
        self.commands.append(command)
        if command["cmd"] == "nozzle_mapping" and self.reply is not None:
            threading.Timer(0.05, self.reply, args=(command,)).start()
        return True


def request(job_id="44444444-4444-4444-8444-444444444444", **changes):
    value = {"schema_version": 1, "controller_id": CONTROLLER, "session_id": SESSION, "job_id": job_id,
             "artifact_id": ARTIFACT, "artifact_sha256": SHA, "plate_index": 1, "task_name": "Benchy",
             "mapping": {"ams_mapping": "[0]", "ams_mapping2": '[{"ams_id":0,"slot_id":0}]',
                         "ams_mapping_info": '[{"ams":0,"filamentType":"PLA"}]', "nozzle_mapping": "",
                         "nozzles_info": "[]"},
             "options": {"use_ams": True, "bed_leveling": True, "flow_cali": False, "timelapse": False,
                         "layer_inspect": True, "ext_change_assist": False, "auto_bed_leveling": 0,
                         "auto_flow_cali": 0, "auto_offset_cali": 0, "extruder_cali_manual_mode": -1}}
    value.update(changes)
    return value


class BridgePrintTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.db = Path(self.dir.name) / "jobs.sqlite3"
        self.file = Path(self.dir.name) / (SHA + "-" + ARTIFACT + ".3mf")
        self.file.write_bytes(b"3mf")
        self.bridge = FakeBridge()
        self.jobs = self.make()

    def tearDown(self):
        self.dir.cleanup()

    def make(self):
        return BridgePrintJobs(self.db, self.bridge, lambda a, s: self.file if (a, s) == (ARTIFACT, SHA) else None,
                               controller_id=CONTROLLER, session_id=SESSION, refresh_wait=0.5)

    def test_request_shape_is_exact(self):
        validate_request(request())
        for bad in (request(task_name="bad\nname"), request(plate_index=0), {**request(), "extra": 1},
                    request(mapping={**request()["mapping"], "ams_mapping": "[0,1]"}),
                    request(options={**request()["options"], "auto_flow_cali": 7})):
            with self.assertRaises(BridgePrintError):
                validate_request(bad)

    def test_lan_print_fence_blocks_new_prints_but_not_repeats(self):
        code = {"value": "print_job_in_progress"}
        held = []

        def fence():
            held.append(jobs.lock._is_owned())
            if code["value"] == "raise":
                raise RuntimeError("ledger closed")
            return code["value"]
        jobs = BridgePrintJobs(self.db, self.bridge, lambda a, s: self.file if (a, s) == (ARTIFACT, SHA) else None,
                               controller_id=CONTROLLER, session_id=SESSION, refresh_wait=0.5, fence=fence)
        for value, expected in (("print_job_in_progress", "print_job_in_progress"),
                                ("printer_action_unresolved", "printer_action_unresolved"),
                                ("something_else", "printer_action_unresolved"), ("raise", "printer_action_unresolved")):
            code["value"] = value
            with self.assertRaises(BridgePrintError) as raised:
                jobs.submit(request())
            self.assertEqual(raised.exception.code, expected)
        self.assertEqual(self.bridge.commands, [])
        self.assertIsNone(jobs.blocking_job())   # nothing was recorded
        code["value"] = None
        job, created = jobs.submit(request())
        self.assertTrue(created)
        code["value"] = "print_job_in_progress"
        again, repeated = jobs.submit(request())   # idempotent repeat still answers
        self.assertEqual((again["job_id"], repeated), (job["job_id"], False))
        self.assertEqual(len(self.bridge.commands), 1)
        self.assertFalse(any(held), "the LAN fence is read outside the bridge ledger's lock")

    def test_sends_once_and_repeat_returns_same_job(self):
        job, created = self.jobs.submit(request())
        self.assertTrue(created)
        self.assertEqual(job["state"], "sending")
        self.assertEqual(len(self.bridge.commands), 1)
        command = self.bridge.commands[0]
        self.assertEqual(command["cmd"], "start_print")
        self.assertEqual(command["file"], str(self.file))
        self.assertEqual(command["ams_mapping"], "[0]")
        self.assertNotIn("dev_id", command)
        again, created = self.jobs.submit(request())
        self.assertFalse(created)
        self.assertEqual(again["job_id"], job["job_id"])
        self.assertEqual(len(self.bridge.commands), 1)
        with self.assertRaises(BridgePrintError) as error:
            self.jobs.submit(request(task_name="Other"))
        self.assertEqual(error.exception.code, "job_id_conflict")

    def test_one_job_in_flight(self):
        self.jobs.submit(request())
        with self.assertRaises(BridgePrintError) as error:
            self.jobs.submit(request(job_id="55555555-5555-4555-8555-555555555555"))
        self.assertEqual(error.exception.code, "print_job_in_progress")

    def test_success_then_printing_observed(self):
        job, _ = self.jobs.submit(request())
        for status in (0, 1, 3, 5, 6):
            self.jobs.handle_event({"event": "print_progress", "job_id": job["job_id"], "status": status, "code": 0,
                                    "stage": "x", "message": ""})
        self.jobs.handle_event({"event": "print_result", "job_id": job["job_id"], "return_code": 0})
        self.assertEqual(self.jobs.get(job["job_id"])["state"], "sent")
        self.jobs.observe({"job_state": "RUNNING", "job_name": "Benchy"})
        self.assertEqual(self.jobs.get(job["job_id"])["state"], "printing")
        self.assertIsNone(self.jobs.blocking_job())

    def test_failure_before_sending_is_failed_after_is_uncertain(self):
        job, _ = self.jobs.submit(request())
        self.jobs.handle_event({"event": "print_progress", "job_id": job["job_id"], "status": 1, "code": 0})
        self.jobs.handle_event({"event": "print_result", "job_id": job["job_id"], "return_code": -20})
        self.assertEqual(self.jobs.get(job["job_id"])["state"], "failed")
        second = "66666666-6666-4666-8666-666666666666"
        job, _ = self.jobs.submit(request(job_id=second))
        self.jobs.handle_event({"event": "print_progress", "job_id": second, "status": 3, "code": 0})
        self.jobs.handle_event({"event": "print_result", "job_id": second, "return_code": -17})
        self.assertEqual(self.jobs.get(second)["state"], "uncertain")
        with self.assertRaises(BridgePrintError):
            self.jobs.submit(request(job_id="77777777-7777-4777-8777-777777777777"))
        self.jobs.acknowledge(second)
        self.jobs.submit(request(job_id="77777777-7777-4777-8777-777777777777"))

    def test_bridge_rejection_is_failed(self):
        job, _ = self.jobs.submit(request())
        self.jobs.handle_event({"event": "error", "job_id": job["job_id"], "code": "file_unavailable"})
        record = self.jobs.get(job["job_id"])
        self.assertEqual((record["state"], record["error"]), ("failed", "file_unavailable"))

    def test_bridge_stop_and_restart_make_sending_uncertain(self):
        job, _ = self.jobs.submit(request())
        self.jobs.bridge_stopped()
        self.assertEqual(self.jobs.get(job["job_id"])["state"], "uncertain")
        second = "88888888-8888-4888-8888-888888888888"
        self.jobs.acknowledge(job["job_id"])
        self.jobs.submit(request(job_id=second))
        restarted = self.make()
        self.assertEqual(restarted.get(second)["state"], "uncertain")
        self.assertEqual(restarted.get(second)["error"], "controller_restarted")
        self.assertEqual(len(self.bridge.commands), 2)

    def test_printer_state_and_mapping_checks(self):
        cases = [({"server_connected": False}, "printer_link_unavailable"),
                 ({"print_supported": False}, "printer_link_unavailable"),
                 ({"status_age_seconds": 120.0}, "printer_status_stale"),
                 ({"summary": summary("RUNNING")}, "printer_busy")]
        for change, code in cases:
            self.bridge.state.update({"running": True, "server_connected": True, "print_supported": True,
                                      "status_age_seconds": 2.0, "summary": summary()})
            self.bridge.state.update(change)
            with self.assertRaises(BridgePrintError) as error:
                self.jobs.submit(request())
            self.assertEqual(error.exception.code, code)
        self.bridge.state.update({"server_connected": True, "print_supported": True, "status_age_seconds": 2.0,
                                  "summary": summary()})
        mapping = request()["mapping"]
        for slot, info, code in (('[{"ams_id":2,"slot_id":0}]', '[{"filamentType":"PLA"}]', "mapped_ams_missing"),
                                 ('[{"ams_id":0,"slot_id":1}]', '[{"filamentType":"PLA"}]', "mapped_slot_empty"),
                                 ('[{"ams_id":0,"slot_id":3}]', '[{"filamentType":"PLA"}]', "mapped_material_mismatch")):
            with self.assertRaises(BridgePrintError) as error:
                self.jobs.submit(request(mapping={**mapping, "ams_mapping2": slot, "ams_mapping_info": info}))
            self.assertEqual(error.exception.code, code)
        with self.assertRaises(BridgePrintError) as error:
            self.jobs.submit(request(mapping={**mapping, "ams_mapping": "[-1]", "ams_mapping2": '[{"ams_id":255,"slot_id":255}]'}))
        self.assertEqual(error.exception.code, "no_mapped_filament")
        self.jobs.submit(request(mapping={**mapping, "ams_mapping": "[-1]", "ams_mapping2": '[{"ams_id":254,"slot_id":0}]'}))
        self.assertEqual(len(self.bridge.commands), 1)

    def test_stale_status_is_refreshed_before_checks(self):
        self.bridge.state["status_age_seconds"] = 90.0
        self.bridge.on_refresh = lambda: self.bridge.state.update(status_age_seconds=0.0)
        job, created = self.jobs.submit(request())
        self.assertTrue(created)
        self.assertEqual(self.bridge.requests, ["refresh"])
        self.assertEqual([c["cmd"] for c in self.bridge.commands], ["start_print"])
        self.jobs.submit(request())  # repeating a known job neither refreshes nor sends
        self.assertEqual(self.bridge.requests, ["refresh"])
        self.assertEqual(len(self.bridge.commands), 1)

    def test_fresh_status_is_not_refreshed(self):
        self.jobs.submit(request())
        self.assertEqual(self.bridge.requests, [])

    def test_missing_artifact_and_wrong_session(self):
        with self.assertRaises(BridgePrintError) as error:
            self.jobs.submit(request(artifact_sha256="b" * 64))
        self.assertEqual(error.exception.code, "artifact_missing")
        with self.assertRaises(BridgePrintError) as error:
            self.jobs.submit(request(session_id="99999999-9999-4999-8999-999999999999"))
        self.assertEqual(error.exception.code, "controller_changed")
        self.assertEqual(self.bridge.commands, [])

    def test_nozzle_mapping_query_round_trip(self):
        self.bridge.reply = lambda command: self.jobs.handle_event(
            {"event": "nozzle_mapping", "request_id": command["request_id"], "reply": {"result": "success", "mapping": [16, 0]}})
        result = self.jobs.nozzle_mapping({"request_id": "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", "body": {"version": 1}}, timeout=2)
        self.assertEqual(result["reply"]["mapping"], [16, 0])
        with self.assertRaises(BridgePrintError) as error:
            self.jobs.nozzle_mapping({"request_id": "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", "body": {"version": 1}}, timeout=2)
        self.assertEqual(error.exception.code, "mapping_rate_limited")

    def test_nozzle_mapping_send_failure_ends_early(self):
        self.bridge.reply = lambda command: self.jobs.handle_event(
            {"event": "nozzle_mapping_sent", "request_id": command["request_id"], "return_code": -2})
        with self.assertRaises(BridgePrintError) as error:
            self.jobs.nozzle_mapping({"request_id": "cccccccc-cccc-4ccc-8ccc-cccccccccccc", "body": {"version": 1}}, timeout=5)
        self.assertEqual(error.exception.code, "mapping_send_failed")


if __name__ == "__main__":
    unittest.main()
