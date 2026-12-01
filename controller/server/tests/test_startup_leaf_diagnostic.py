"""Offline allowlisted inner-startup-error propagation; no worker or printer IO."""
import contextlib
import io
import json
import unittest

from controller.server.supervisor import _record_startup_failure, _startup_trace_facts


class StartupLeafDiagnosticTests(unittest.TestCase):
    def response(self, scope="aboutMenuStencil", check="childPIDOrFrame"):
        return {"ok": False, "error": "connectInspectionUnqualified", "result": {
            "scope": "connectStartupInitialization", "failureStage": "startupAboutMenu",
            "failureCode": "startupStateUnqualified", "startupNavigationClaimRecorded": True,
            "failureDiagnosticScope": scope, "failureDiagnosticCheck": check,
            "account": "secret-account", "raw": {"token": "secret-token"}}}

    def test_known_pairs_retain_exact_leaf_without_raw_payload(self):
        pairs = {"aboutMenuStencil": {"childPIDOrFrame", "unexpectedChildDescendants"},
                 "aboutMenuPressReadiness": {"runtimeOrGeometry", "exactPublicContent", "AXPressResult", "actionReadiness"}}
        for scope, checks in pairs.items():
            for check in checks:
                facts = _startup_trace_facts(self.response(scope, check))
                self.assertEqual(facts["failureDiagnosticScope"], scope)
                self.assertEqual(facts["failureDiagnosticCheck"], check)
                self.assertNotIn("secret", json.dumps(facts))
                self.assertTrue(facts["startupNavigationClaimRecorded"])

    def test_mismatched_malformed_and_unknown_pairs_leave_base_diagnostic_intact(self):
        for scope, check in [("aboutMenuStencil", "AXPressResult"), ("aboutMenuPressReadiness", "childPIDOrFrame"),
                             ("private-scope", "private-check"), ([], {}), (True, 1), (None, None),
                             ("aboutMenuStencil", "childPIDOrFrame\nsecret")]:
            facts = _startup_trace_facts(self.response(scope, check))
            self.assertNotIn("failureDiagnosticScope", facts)
            self.assertNotIn("failureDiagnosticCheck", facts)
            self.assertEqual(facts["failureStage"], "startupAboutMenu")

    def test_success_or_other_outer_scope_cannot_emit_leaf(self):
        response = self.response(); response["ok"] = True
        self.assertEqual(_startup_trace_facts(response), {})
        response = self.response(); response["result"]["scope"] = "unknownScope"
        self.assertEqual(_startup_trace_facts(response), {})

    def test_stderr_contains_only_filtered_known_leaf_and_startup_fields(self):
        output = io.StringIO()
        with contextlib.redirect_stderr(output): facts = _record_startup_failure(self.response())
        self.assertEqual(json.loads(output.getvalue()), {"event": "connect_startup_failed", **facts})
        self.assertEqual(len(output.getvalue().splitlines()), 1)
        self.assertNotIn("secret", output.getvalue())
