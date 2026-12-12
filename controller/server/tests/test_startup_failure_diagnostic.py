"""Offline first-failure retention tests; no subprocess, native UI or printer IO."""
import contextlib
import copy
import io
import json
import unittest

from controller.server.supervisor import _record_startup_failure, _startup_trace_facts
import test_connect_startup as startup_fixture


class StartupFailureDiagnosticTests(unittest.TestCase):
    setUp = startup_fixture.ConnectStartupTests.setUp
    unresolved = startup_fixture.ConnectStartupTests.unresolved

    def failure(self):
        return {"ok": False, "error": "connectInspectionUnqualified", "result": {
            "scope": "connectStartupInitialization", "failureStage": "initialKnownScene",
            "failureCode": "unexpectedWindowCount", "startupNavigationClaimRecorded": False}}

    def inject(self, response):
        original = self.worker.request
        def request(command, **arguments):
            original_result = original(command, **arguments)
            if command == "initializeConnectAbout": return copy.deepcopy(response)
            return original_result
        self.worker.request = request

    def test_first_failure_retained_once_with_no_ready_capability_or_retry(self):
        response = self.failure(); response["result"].update({"account": "secret-account", "serial": "secret-serial",
            "url": "https://secret.invalid", "raw": {"token": "secret-token"}, "processID": 1234})
        self.inject(response); output = io.StringIO()
        with contextlib.redirect_stderr(output):
            first = self.supervisor.initialize_connect_session()
            second = self.supervisor.initialize_connect_session()
        expected = {"envelopeFailureCode": "connectInspectionUnqualified", "failureStage": "initialKnownScene",
                    "failureCode": "unexpectedWindowCount", "startupNavigationClaimRecorded": False}
        self.assertEqual(first, {"state": "manual_state_required", "reason": "connect_startup_state_required", "worker_failure": expected})
        self.assertEqual(first, second)
        self.assertEqual(output.getvalue().splitlines(), [json.dumps({"event": "connect_startup_failed", **expected}, sort_keys=True, separators=(",", ":"))])
        self.assertNotIn("secret", output.getvalue())
        self.assertEqual([c for c, _ in self.worker.calls], ["capabilities", "initializeConnectAbout"])
        self.assertIsNone(self.service.status()["printer"])
        self.assertFalse(any(self.service.status()["capabilities"].values()))
        self.assertTrue(self.service.health()["ok"])

    def test_scope_and_value_allowlists_reject_private_or_unknown_values(self):
        response = self.failure(); response["error"] = "secret-account"
        response["result"].update(failureStage="secret_stage", failureCode="secret_code", startupNavigationClaimRecorded=1)
        self.assertEqual(_startup_trace_facts(response), {})
        for scope in (None, False, 0, [], {}, "unknownScope", "connectStartupInitialization\nsecret"):
            with self.subTest(scope=scope):
                response=self.failure();response["result"]["scope"]=scope
                self.assertEqual(_startup_trace_facts(response), {})

    def test_malformed_and_success_envelopes_never_create_diagnostic_evidence(self):
        for response in (None, [], "secret", 0, True, {}, {"ok":0}, {"ok":True,"result":self.failure()["result"]}):
            with self.subTest(response=response): self.assertEqual(_startup_trace_facts(response), {})
        for result in (None, [], "secret", 0, True):
            with self.subTest(result=result):
                self.assertEqual(_startup_trace_facts({"ok":False,"result":result}), {})

    def test_claim_is_only_exact_boolean_and_unknown_tokens_are_omitted(self):
        for claimed in (None, 0, 1, "false", [], {}):
            response=self.failure();response["result"]["startupNavigationClaimRecorded"]=claimed
            self.assertNotIn("startupNavigationClaimRecorded",_startup_trace_facts(response))
        for claimed in (False,True):
            response=self.failure();response["result"]["startupNavigationClaimRecorded"]=claimed
            self.assertIs(_startup_trace_facts(response)["startupNavigationClaimRecorded"],claimed)
        for key in ("failureStage","failureCode"):
            for value in (None,False,[],{},"x"*81,"unexpectedWindowCount\nsecret","secret/path"):
                response=self.failure();response["result"][key]=value
                self.assertNotIn(key,_startup_trace_facts(response))

    def test_unresolved_print_still_prevents_all_helper_calls_and_logs(self):
        job=self.unresolved();output=io.StringIO()
        with contextlib.redirect_stderr(output): result=self.supervisor.initialize_connect_session()
        self.assertEqual(result,{"state":"manual_state_required","reason":"printer_action_unresolved"})
        self.assertEqual(self.worker.calls,[]);self.assertEqual(output.getvalue(),"")
        self.assertEqual(self.service.get_job(job)["state"],"uncertain")

    def test_diagnostic_write_failure_does_not_change_startup_state_or_retry(self):
        class BrokenOutput:
            def write(self, _): raise OSError("synthetic full diagnostic sink")
            def flush(self): pass
        self.inject(self.failure())
        with contextlib.redirect_stderr(BrokenOutput()): result=self.supervisor.initialize_connect_session()
        self.assertEqual(result["state"], "manual_state_required")
        self.assertEqual(result["worker_failure"]["failureCode"], "unexpectedWindowCount")
        self.assertEqual([c for c, _ in self.worker.calls], ["capabilities", "initializeConnectAbout"])
        self.assertFalse(any(self.service.status()["capabilities"].values()))

    def test_success_stays_quiet_and_missing_failure_facts_keep_legacy_shape(self):
        output=io.StringIO()
        with contextlib.redirect_stderr(output): result=self.supervisor.initialize_connect_session()
        self.assertEqual(result["state"],"ready");self.assertNotIn("worker_failure",result);self.assertEqual(output.getvalue(),"")
        output=io.StringIO()
        with contextlib.redirect_stderr(output): self.assertEqual(_record_startup_failure({"ok":False}),{})
        self.assertEqual(output.getvalue(),"")

if __name__ == "__main__": unittest.main()
