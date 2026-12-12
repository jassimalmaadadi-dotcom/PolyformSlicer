"""Startup categories must explain recovery failures without private values."""
import errno
import unittest

from controller.server.service import ControllerError
from controller.server.supervisor import SupervisorError
from controller.server.supervised_server import startup_diagnostic


class ServerStartupDiagnosticTests(unittest.TestCase):
    def test_address_reuse_and_missing_interface_are_distinguished(self):
        self.assertEqual(startup_diagnostic("https_bind", OSError(errno.EADDRINUSE, "PRIVATE TOKEN")),
                         {"event": "controller_startup_failed", "stage": "https_bind", "code": "address_in_use"})
        self.assertEqual(startup_diagnostic("https_bind", OSError(errno.EADDRNOTAVAIL, "PRIVATE TOKEN"))["code"], "bind_address_unavailable")

    def test_existing_process_lock_has_its_own_safe_category(self):
        self.assertEqual(startup_diagnostic("database", ControllerError("controller_already_running"))["code"], "controller_already_running")

    def test_unknown_exception_text_error_code_and_stage_are_not_logged(self):
        for error in (ValueError("PRIVATE TOKEN"), SupervisorError("PRIVATE TOKEN"), ControllerError("PRIVATE TOKEN"), OSError(12345, "PRIVATE TOKEN")):
            value = startup_diagnostic("PRIVATE TOKEN", error)
            self.assertEqual(value["stage"], "unknown")
            self.assertNotIn("PRIVATE", str(value))


if __name__ == "__main__":
    unittest.main()
