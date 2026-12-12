"""Windows tests for private additional-printer destinations."""
import threading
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
