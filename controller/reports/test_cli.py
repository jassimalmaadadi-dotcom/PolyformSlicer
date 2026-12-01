"""Actual packaged helper, disabled/invalid synthetic config only: zero networking."""
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import time
import unittest

HERE = Path(__file__).resolve().parent
EXECUTABLE = HERE / "build/StudioReportReader.app/Contents/MacOS/studio-report-reader"


class PackagedReaderTests(unittest.TestCase):
    def invoke(self, **changes):
        config = {"schema_version": 1, "enabled": False, "host": "192.168.1.2",
                  "serial": "TESTH2C123456789", "credential_source": "keychain",
                  "request_initial_status": False, **changes}
        config_read, config_write = os.pipe()
        report_read, report_write = os.pipe()
        try:
            before = time.time()
            host_clock = getattr(time, "CLOCK_UPTIME_RAW", None)
            uptime_before = time.clock_gettime(host_clock) if host_clock is not None else None
            process = subprocess.Popen([str(EXECUTABLE), "--config-fd", str(config_read),
                                        "--report-fd", str(report_write)],
                                       pass_fds=(config_read, report_write),
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            os.close(config_read); config_read = -1
            os.close(report_write); report_write = -1
            os.write(config_write, json.dumps(config).encode())
            os.close(config_write); config_write = -1
            stdout, stderr = process.communicate(timeout=10)
            after = time.time()
            uptime_after = time.clock_gettime(host_clock) if host_clock is not None else None
            data = os.read(report_read, 8192)
            self.assertEqual(process.returncode, 65)
            self.assertEqual(stdout, b"")
            self.assertEqual(stderr, b"")
            self.assertGreater(len(data), 8)
            total, length = struct.unpack(">II", data[:8])
            self.assertEqual(total, len(data) - 4)
            self.assertEqual(len(data), length + 8)  # Lifecycle event, no raw payload.
            header = json.loads(data[8:])
            self.assertEqual(set(header), {"schema_version", "kind", "session_id", "serial_sha256",
                                           "sequence", "received_at", "received_monotonic", "code"})
            self.assertEqual(header["sequence"], 0)
            self.assertLessEqual(before - .25, header["received_at"])
            self.assertLessEqual(header["received_at"], after + .25)
            if uptime_before is not None:
                self.assertLessEqual(uptime_before - .25, header["received_monotonic"])
                self.assertLessEqual(header["received_monotonic"], uptime_after + .25)
            return header
        finally:
            for fd in (config_read, config_write, report_read, report_write):
                if fd >= 0: os.close(fd)

    def test_disabled_binary_emits_bound_error_without_keychain_or_network(self):
        value = self.invoke()
        self.assertEqual(value["code"], "disabled")
        self.assertEqual(value["serial_sha256"], hashlib.sha256(b"TESTH2C123456789").hexdigest())

    def test_disabled_pipe_mode_does_not_request_or_read_a_credential_pipe(self):
        value = self.invoke(credential_source="pipe")
        self.assertEqual(value["code"], "disabled")

    def test_invalid_public_endpoint_has_no_subscription_and_no_identity_claim(self):
        value = self.invoke(host="8.8.8.8")
        self.assertEqual(value["code"], "invalid_configuration")
        self.assertEqual(value["serial_sha256"], "0" * 64)

    def test_separate_processes_never_reuse_a_session(self):
        self.assertNotEqual(self.invoke()["session_id"], self.invoke()["session_id"])


if __name__ == "__main__":
    unittest.main()
