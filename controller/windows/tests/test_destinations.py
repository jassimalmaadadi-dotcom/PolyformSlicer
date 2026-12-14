"""Windows tests for private additional-printer destinations."""
import hashlib
import threading
from pathlib import Path
from unittest.mock import patch
import unittest

from controller.windows import host
from controller.windows.destinations import FurtherPrinterStore, RECORD
from controller.windows.selftest import PRINTER


class MemoryVault:
    def __init__(self, **records):
        self.records = records

    def read(self, name):
        return self.records.get(name)

    def write(self, name, value):
        self.records[name] = value


class DestinationsTests(unittest.TestCase):
    def test_limits_invalid_addresses_and_state_roundtrip(self):
        vault = MemoryVault()
        store = FurtherPrinterStore(vault, "a" * 64, threading.RLock(), active=lambda: True)
        selected = [f"192.168.1.{i}" for i in range(1, 8)]
        self.assertEqual(store.read(), [])
        self.assertEqual(store.write(selected), selected)
        self.assertEqual(store.read(), selected)
        self.assertEqual(set(vault.read(RECORD)), {"schema_version", "hosts", "scope"})
        self.assertEqual(len(store.targets()), 14)

        for invalid in (selected + ["192.168.1.8"], ["192.168.1.1"] * 2, ["localhost"], ["8.8.8.8"],
                        ["127.0.0.1"], ["192.168.01.1"], ["192.168.1.1:8883"], [{"host": "192.168.1.1"}]):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                store.write(invalid)
        self.assertEqual(store.read(), selected)
        self.assertEqual(store.write([]), [])
        self.assertEqual(store.targets(), set())

    def test_sign_out_retires_previous_destinations_and_credentials(self):
        previous = dict(host.new_identity(), printer=PRINTER)
        vault = MemoryVault(installation=previous)
        companion = host.Host(vault, None, lambda *_: None)
        old_store = companion.further_printers(previous)
        old_store.write(["10.2.3.4"])

        companion.revoke_devices()
        next_state = vault.read("installation")
        new_store = companion.further_printers(next_state)
        self.assertNotEqual(next_state["gateway_secret"], previous["gateway_secret"])
        self.assertNotEqual(next_state["token"], previous["token"])
        self.assertEqual(next_state["printer"], previous["printer"])
        self.assertEqual(next_state["certificate_pin"], previous["certificate_pin"])
        self.assertEqual(old_store.targets(), set())
        self.assertEqual(new_store.read(), [])
        with self.assertRaises(OSError):
            old_store.write(["10.2.3.5"])
        new_store.write(["10.2.3.6"])
        self.assertEqual(new_store.targets(), {("10.2.3.6", 8883), ("10.2.3.6", 322)})

    def test_enable_print_files_separate_enrollment_and_revocation(self):
        previous = dict(host.new_identity(), printer=PRINTER)
        vault = MemoryVault(installation=previous)
        companion = host.Host(vault, None, lambda *_: None)
        store = companion.further_printers(previous)
        extra = dict(PRINTER, host="192.168.43.23", serial="SYNTHETIC789")
        key = hashlib.sha256(extra["serial"].encode()).hexdigest()
        row = dict(id=key, host=extra["host"], name=extra["name"])
        primary = host.further_printers.primary_member(PRINTER["serial"], PRINTER["host"])
        store.write_document(dict(schema_version=3, primary=primary, legacy_hosts=[], paired_devices=["ipad"],
                                  owners=[dict(owner="a" * 64, printers=[row])]))
        cancel = threading.Event()
        with patch.object(host.printer, "probe") as verify, patch.object(companion, "restart") as restart:
            for bad in (PRINTER, dict(extra, host="192.168.43.24"), dict(extra, serial="WRONGPRINTER")):
                with self.assertRaises(host.PairingError):
                    companion.enable_print_files(bad, lambda _: None, cancel)
            verify.assert_not_called()
            verify.side_effect = host.printer.PrinterRefused()
            with self.assertRaises(host.PairingError):
                companion.enable_print_files(extra, lambda _: None, cancel)
            self.assertIsNone(vault.read("print-printers"))
            verify.side_effect = None
            cancel.set()
            with self.assertRaises(host.PairingError):
                companion.enable_print_files(extra, lambda _: None, cancel)
            self.assertIsNone(vault.read("print-printers"))
            cancel.clear()
            progress = []
            companion.enable_print_files(extra, progress.append, cancel)
            self.assertEqual(progress, ["checking", "saving"])
            self.assertIs(vault.read("installation"), previous)
            self.assertEqual(companion.print_file_members(), [row])
            first = companion._print_printers(previous, store)[key]["credential_revision"]
            companion.enable_print_files(extra, progress.append, cancel)
            self.assertNotEqual(companion._print_printers(previous, store)[key]["credential_revision"], first)
            companion.disable_print_files(key, extra["host"])
            self.assertEqual(companion.print_file_members(), [])
            companion.enable_print_files(extra, progress.append, cancel)
            self.assertNotIn("access_code", str(vault.read(RECORD)))
            self.assertEqual(store.targets(), {(extra["host"], 8883), (extra["host"], 322)})
            restart.assert_not_called()
            companion.revoke_devices()
            state = vault.read("installation")
            self.assertEqual(companion._print_printers(state, companion.further_printers(state)), {})

    def test_promotion_refused_before_probe_and_after_interleaved_new_hold(self):
        previous = dict(host.new_identity(), printer=PRINTER, activation={"fixture": True})
        vault = MemoryVault(installation=previous)
        vault.root = Path("unused-test-directory")
        instance = host.Host(vault, None, lambda *_: None)
        extra = dict(PRINTER, host="192.168.43.23", serial="SYNTHETIC789")
        for checks in ([True], [False, True]):
            with patch.object(host, "promotion_blocked", side_effect=checks), patch.object(host.printer, "probe") as probe:
                with self.assertRaisesRegex(host.PairingError, "printer_recovery_required"):
                    instance.configure(extra, True, lambda _: None, threading.Event())
                self.assertEqual(probe.call_count, len(checks) - 1)
                self.assertIs(vault.read("installation"), previous)
        self.assertFalse(instance.print_file_recoveries())
        with self.assertRaisesRegex(host.PairingError, "printer_recovery_required"):
            instance.resolve_print_file_operation({})

    def test_corrupt_persisted_data_cannot_add_a_target(self):
        vault = MemoryVault()
        store = FurtherPrinterStore(vault, "a" * 64, threading.RLock(), active=lambda: True)
        store.write(["10.2.3.4"])
        vault.records[RECORD]["hosts"] = ["127.0.0.1"]
        self.assertEqual(store.targets(), set())
        with self.assertRaises(ValueError):
            store.read()


if __name__ == "__main__":
    unittest.main()
