"""The printer's identity from the companion's own link when Bambu Connect
cannot be read (owner's decision, 11 Nov 2026). No real client or printer."""
import hashlib
import unittest
import uuid

from controller.server.service import KINDS, ControllerError, timestamp, utc
from controller.server.supervisor import WorkerSupervisor
import test_controller
from test_connect_preparation import SYNTHETIC_SERIAL
from test_connect_selected_device import SelectedWorker

SHA = hashlib.sha256(SYNTHETIC_SERIAL.encode()).hexdigest()


class DirectLink:
    """The companion's authenticated report stream to the printer, faked."""
    def __init__(self, serial_sha=SHA):
        self.sha, self.session = serial_sha, str(uuid.uuid4())
        self.current, self.age, self.retired, self.product = True, 2.0, 0, "Bambu Lab H2C"
        self.motion = None

    def model_admission_status(self):
        subscription = {"session_id": self.session, "printer_serial_sha256": self.sha,
                        "subscribed_at": "2026-11-11T00:00:00Z", "unqualified_observed": False}
        evidence = {"session_id": self.session, "printer_serial_sha256": self.sha, "printer_type": None,
                    "product_name": self.product, "observed_at": "2026-11-11T00:00:00Z"}
        return subscription, evidence, self.current

    def model_report_age(self): return self.age if self.current else None
    def retire(self): self.retired += 1
    def status(self): return self.motion
    def close(self): pass


class HiddenConnect(SelectedWorker):
    """Bambu Connect with its window hidden, a dialog open, or on another page."""
    def __init__(self, fixture):
        super().__init__(fixture)
        self.hidden = True

    def request(self, command, **arguments):
        if self.hidden and command in ("inspectConnectSelectedDevice", "inspectConnectAbout"):
            self.calls.append((command, arguments))
            return {"version": 1, "requestId": str(uuid.uuid4()), "ok": False, "state": "failed", "error": "dialogNotRecognized"}
        return super().request(command, **arguments)


class DirectLinkIdentityTests(test_controller.ControllerFixture, unittest.TestCase):
    def setUp(self):
        super().setUp()
        # The owner's mode: Bambu Connect adapter plus the report stream; no native sink.
        self.identity_monitor.close(); self.service._native_model_sink = None
        self.link = DirectLink(); self.service.motion_controls = self.link
        self.worker = HiddenConnect(self)
        self.supervisor = WorkerSupervisor(self.service, self.worker, printer_id="synthetic-printer", printer_label="Synthetic H2C",
            qualified_commands=("refresh_status", "prepare_print"), adapter="connect", expected_printer_serial=SYNTHETIC_SERIAL)

    def test_with_bambu_connect_unreadable_the_direct_link_names_the_printer(self):
        self.supervisor.refresh()
        report = self.service.status()
        self.assertEqual(report["printer"]["id"], "synthetic-printer")
        self.assertEqual(report["printer"]["identity"], {"schema_version": 1, "serial_sha256": SHA, "source": "lan_authenticated_mqtt"})
        self.assertEqual(report["printer"]["state"], "unknown")
        self.assertEqual(self.clock.wall_time - timestamp(report["printer"]["observed_at"]), 2.0,
                         "Observed when the link last had a full report, not when it was asked")
        self.assertEqual(report["printer_model_subscription"]["printer_serial_sha256"], SHA)
        self.assertEqual(report["printer_model_evidence"]["product_name"], "Bambu Lab H2C")
        self.assertIsNone(self.service.model_write_block(SHA), "Network printing, files and the print controls are admitted")
        self.assertFalse(report["capabilities"]["prepare_print"], "Preparing a print through Bambu Connect still needs its window")
        self.assertFalse(report["capabilities"]["refresh_status"])
        self.assertFalse(any(report["capabilities"][k] for k in ("print", "ams_dry_start", "ams_dry_stop", "set_chamber_light")))

    def test_a_readable_bambu_connect_is_still_the_first_source(self):
        self.worker.hidden = False
        self.supervisor.refresh()
        report = self.service.status()
        self.assertEqual(report["printer"]["identity"]["source"], "connect_selected_device_ui")
        self.assertTrue(report["capabilities"]["prepare_print"])
        self.worker.hidden = True; self.clock.tick(5)
        self.supervisor.refresh()
        self.assertEqual(self.service.status()["printer"]["identity"]["source"], "lan_authenticated_mqtt")
        self.assertFalse(self.service.status()["capabilities"]["prepare_print"])
        self.assertEqual(self.link.retired, 0, "Losing the window no longer tears the printer link down")
        self.worker.hidden = False; self.clock.tick(5)
        self.supervisor.refresh()
        self.assertEqual(self.service.status()["printer"]["identity"]["source"], "connect_selected_device_ui")
        self.assertEqual(self.link.retired, 0)

    def test_no_current_full_report_names_no_printer(self):
        for change in ({"current": False}, {"age": 31.0}, {"age": -1.0}, {"age": float("nan")}, {"age": None}):
            with self.subTest(change=change):
                link = DirectLink(); self.service.motion_controls = link
                for key, value in change.items(): setattr(link, key, value)
                self.supervisor.refresh()
                self.assertIsNone(self.service.status()["printer"])
                self.assertIsNotNone(self.service.model_write_block(SHA))

    def test_a_link_to_another_printer_names_no_printer(self):
        self.link.sha = "0" * 64
        self.supervisor.refresh()
        self.assertIsNone(self.service.status()["printer"])
        self.assertIsNotNone(self.service.model_write_block(SHA))
        self.assertIsNotNone(self.service.model_write_block("0" * 64))

    def test_without_the_link_nothing_changes(self):
        self.service.motion_controls = None
        result = self.supervisor.refresh()
        self.assertIsNone(self.service.status()["printer"])
        self.assertFalse(result["printer_status_published"])
        self.assertNotIn("direct_link_identity_published", result)

    def test_the_link_coming_up_does_not_retire_itself(self):
        # Nothing known yet: the stream is still connecting.
        self.link.current = False
        self.supervisor.refresh()
        self.assertIsNone(self.service.status()["printer"])
        # Its first full report arrives. Publishing the printer from that very
        # stream must not be treated as a changed printer (which retires it).
        self.link.current = True; self.clock.tick(5)
        self.supervisor.refresh()
        self.assertEqual(self.service.status()["printer"]["identity"]["source"], "lan_authenticated_mqtt")
        self.assertEqual(self.link.retired, 0)
        # A different printer appearing is still a change.
        self.service.worker_update(self.supervisor.worker_id, {k: False for k in KINDS},
            {"id": "another-printer", "name": "Other", "state": "unknown", "observed_at": utc(self.clock.wall_time), "cloud_connected": None,
             "identity": {"schema_version": 1, "serial_sha256": "1" * 64, "source": "lan_authenticated_mqtt"}})
        self.assertEqual(self.link.retired, 1)

    def test_the_record_goes_stale_like_any_other(self):
        self.supervisor.refresh()
        self.clock.tick(31)
        self.assertIsNotNone(self.service.model_write_block(SHA), "No fresh reading, no admission")
        self.assertFalse(any(self.service.status()["capabilities"][k] for k in ("home", "jog")))

    def test_an_unsupported_model_is_refused_on_the_link_too(self):
        self.link.product = "Bambu Lab H3C"
        self.supervisor.refresh()
        self.assertEqual(self.service.model_write_block(SHA), "printer_topology_unsupported")

    def test_identity_sources_stay_a_closed_list(self):
        self.supervisor.refresh()
        printer = self.service.status()["printer"]
        for source in ("name-match", "lan", "LAN_AUTHENTICATED_MQTT", ""):
            with self.subTest(source=source), self.assertRaises(ControllerError):
                self.service.worker_update(self.supervisor.worker_id, {}, {**printer, "identity": {**printer["identity"], "source": source}})


if __name__ == "__main__":
    unittest.main()
