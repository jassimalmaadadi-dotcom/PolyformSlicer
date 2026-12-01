import contextlib
import io
import json
import unittest
from unittest import mock

from controller.server.supervisor import _record_preparation_failure, SupervisorError


class PreparationDiagnosticTests(unittest.TestCase):
    def capture(self, *args, **kwargs):
        stream = io.StringIO()
        with contextlib.redirect_stderr(stream):
            _record_preparation_failure(*args, **kwargs)
        return stream.getvalue()

    def test_original_navigation_and_import_continuation_failure_remain_distinct(self):
        navigation = json.loads(self.capture("stagePackage", {"ok": False, "error": "dialogNotRecognized"}))
        self.assertEqual(navigation["failureCode"], "dialogNotRecognized")
        continuation = json.loads(self.capture("stagePackage", {"ok": False, "result": {
            "failureCode": "openedApplicationMismatch", "importInvoked": True,
            "fileImportConfirmationClaimRecorded": False}}))
        self.assertNotIn("failureCode", continuation)
        self.assertEqual(continuation["continuationFailureCode"], "openedApplicationMismatch")
        self.assertTrue(continuation["importInvoked"])
        self.assertFalse(continuation["fileImportConfirmationClaimRecorded"])

    def test_unknown_strings_and_non_boolean_values_do_not_leak(self):
        secret = "SYNTHETIC_PRIVATE_PATH_TOKEN_SERIAL"
        output = self.capture("inspectStage", {"error": secret, "result": {
            "failureCode": secret, "importInvoked": 1, "fileImportConfirmationClaimRecorded": secret,
            "rawAX": secret, "artifactPath": secret}}, error=SupervisorError(secret))
        self.assertEqual(json.loads(output), {"event": "connect_preparation_failed", "command": "inspectStage"})
        self.assertNotIn(secret, output)
        self.assertEqual(self.capture(secret, error=SupervisorError(secret)), "")

    def test_transport_category_is_bounded_and_logging_cannot_change_outcome(self):
        result = json.loads(self.capture("restoreConnectStage", error=SupervisorError("worker_timeout")))
        self.assertEqual(result["transportFailureCode"], "worker_timeout")
        with mock.patch("builtins.print", side_effect=OSError("synthetic log closed")):
            _record_preparation_failure("stagePackage", {"error": "dialogNotRecognized"})


if __name__ == "__main__":
    unittest.main()
