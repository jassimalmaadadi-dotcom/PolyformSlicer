"""Offline once-only guarded worker wiring; all state/processes are synthetic."""
from pathlib import Path
import threading
import time
import unittest
from unittest import mock

from controller.server.service import utc
from controller.server.supervisor import SupervisorError
import controller.server.supervisor as module
import test_controller
import test_guarded_dispatch as fixture
import test_review_budget as budget_fixture


class GuardedWorkerTests(fixture.GuardedFixture,test_controller.ControllerFixture,unittest.TestCase):
    def setUp(self):
        fixture.GuardedFixture.setUp(self)
        self.supervisor.qualified_commands=frozenset(("refresh_status","prepare_print","print"))
        self.worker.supervised_send=True
        self.original_request=self.worker.request
        self.worker.request=self.request
        self.behavior="uncertain"
        self.capability_changes={}
        self.before_capabilities_return=None
        self.send_count=0

    def request(self,command,**arguments):
        if command == "capabilities":
            response=self.original_request(command,**arguments)
            response["result"].update({"supervisedSendConfigured":True,
                "supportedCommands":["sendConnectReview"],**self.capability_changes})
            if self.before_capabilities_return:self.before_capabilities_return()
            return response
        self.assertEqual(command,"sendConnectReview")
        self.worker.calls.append((command,arguments));self.send_count+=1
        self.assertEqual(self.send_count,1)
        self.assertEqual(arguments["request_id"],self.job["id"])
        self.assertEqual(self.service.get_job(self.job["id"])["state"],"running")
        self.binding,self.dispatched=self.record()
        fields=arguments["fields"]
        self.assertEqual(set(fields),{"mode","stageRequestId","expectedPrinterSerial","expectedPrinterLabel",
            "printReview","dispatchAuthorization","executionAuthorization","expectedProcess"})
        self.assertEqual(fields["mode"],"guarded_dispatch")
        self.assertEqual(fields["stageRequestId"],self.stage["id"])
        self.assertEqual(fields["printReview"],self.review)
        self.assertEqual(fields["dispatchAuthorization"],self.authorization)
        self.assertEqual(fields["executionAuthorization"],self.binding["execution_authorization"])
        self.assertEqual(fields["expectedProcess"],{"process_id":self.binding["process"][0],"process_started_at":self.binding["process"][1]})
        self.assertIsNotNone(self.dispatched)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM job_supervised_print").fetchone()[0],1)
        if self.behavior == "lost_reply":raise SupervisorError("worker_timeout")
        self.clock.tick(5)
        state=self.behavior if self.behavior in ("failed","uncertain","succeeded") else "succeeded"
        result=self.outcome(state,sent=self.dispatched+5,source=self.dispatched)
        response={"version":1,"requestId":self.job["id"],"ok":state=="succeeded","state":state,"result":result}
        if state == "failed":response["error"]="guardedDispatchNotSent"
        if self.behavior == "bare":response["result"]={"evidence":"printer_acceptance_confirmed"}
        if self.behavior == "legacy":response["result"]["details"]["schema_version"]=1
        if self.behavior == "wrong_request":response["requestId"]=self.stage["id"]
        if self.behavior == "forged_execution":response["result"]["details"]["execution_authorization"]["execution_expires_at"]=utc(self.dispatched+100)
        return response

    def run_print(self):
        self.issue();self.submit()
        with mock.patch.object(self.supervisor,"_run_supervised_print",side_effect=AssertionError("legacy fallback")):
            return self.supervisor.run_next()

    def test_authorization_flag_without_print_qualification_never_calls_helper(self):
        self.supervisor.qualified_commands=frozenset(("refresh_status","prepare_print"))
        result=self.run_print()
        self.assertEqual(result["state"],"failed");self.assertEqual(result["error"]["code"],"guarded_dispatch_unqualified")
        self.assertEqual(result["result"]["details"]["outcome"]["kind"],"not_sent")
        self.assertIsNone(result["result"]["details"]["execution_authorization"])
        self.assertEqual(self.worker.calls,[])

    def test_owner_cli_gate_missing_or_nonbool_never_calls_helper(self):
        for flag in (False,None,1):
            with self.subTest(flag=flag):
                self.worker.supervised_send=flag
                self.assertFalse(self.supervisor._guarded_send_enabled())
        self.worker.supervised_send=False
        result=self.run_print()
        self.assertEqual(result["state"],"failed");self.assertEqual(self.worker.calls,[])

    def test_capability_flags_must_both_be_exact_true_with_known_send_command(self):
        for changes in ({"mutationsEnabled":False},{"mutationsEnabled":1},{"supervisedSendConfigured":False},
                        {"supervisedSendConfigured":1},{"supportedCommands":["print"]}):
            with self.subTest(changes=changes):
                # Each synthetic owner intent uses a fresh fixture, never retries
                # the consumed grant from a previous refusal.
                case=GuardedWorkerTests(methodName="test_typed_current_task_success_preserves_full_wire_and_one_consumption")
                try:
                    case.setUp();case.capability_changes=changes
                    result=case.run_print()
                    self.assertEqual(result["state"],"failed");self.assertEqual(case.send_count,0)
                    self.assertEqual([c[0] for c in case.worker.calls],["capabilities"])
                finally:case.doCleanups()

    def test_typed_current_task_success_preserves_full_wire_and_one_consumption(self):
        # A self-asserted start is refused, but the one Send remains consumed.
        self.behavior="succeeded";result=self.run_print()
        self.assertEqual(result["state"],"uncertain")
        self.assertIsNone(result["result"])
        self.assertEqual(result["error"]["code"],"print_acceptance_unqualified")
        replay,new=self.service.submit(self.print_raw)
        self.assertFalse(new);self.assertEqual(replay,result)
        self.assertIsNone(self.supervisor.run_next());self.assertEqual(self.send_count,1)

    def test_typed_no_input_failure_does_not_fabricate_observation_or_retry(self):
        self.behavior="failed";result=self.run_print()
        self.assertEqual(result["state"],"failed")
        details=result["result"]["details"]
        self.assertFalse(details["send_attempted"]);self.assertIsNone(details["dispatch_observed_at"])
        self.assertIsNotNone(details["execution_authorization"])
        self.assertIsNone(self.supervisor.run_next());self.assertEqual(self.send_count,1)

    def test_typed_uncertain_delivery_preserves_result_and_same_printer_fence(self):
        result=self.run_print()
        self.assertEqual(result["state"],"uncertain")
        self.assertTrue(result["result"]["details"]["send_attempted"])
        self.assertEqual(result["result"]["details"]["execution_authorization"],self.binding["execution_authorization"])
        self.assertIsNone(self.supervisor.run_next());self.assertEqual(self.send_count,1)
        self.assertCode("print_review_consumed",lambda:self.service.submit(self.raw()))

    def test_lost_reply_has_no_false_not_sent_and_no_reexecution(self):
        self.behavior="lost_reply";result=self.run_print()
        self.assertEqual(result["state"],"uncertain");self.assertIsNone(result["result"])
        self.assertEqual(result["error"]["code"],"worker_outcome_unknown")
        replay,new=self.service.submit(self.print_raw)
        self.assertFalse(new);self.assertEqual(replay,result)
        self.assertIsNone(self.supervisor.run_next());self.assertEqual(self.send_count,1)

    def test_bare_legacy_uncorrelated_or_forged_reply_remains_uncertain(self):
        for behavior in ("bare","legacy","wrong_request","forged_execution"):
            with self.subTest(behavior=behavior):
                case=GuardedWorkerTests(methodName="test_lost_reply_has_no_false_not_sent_and_no_reexecution")
                try:
                    case.setUp();case.behavior=behavior;result=case.run_print()
                    self.assertEqual(result["state"],"uncertain");self.assertIsNone(result["result"])
                    self.assertEqual(result["error"]["code"],"print_acceptance_unqualified")
                    self.assertEqual(case.send_count,1);self.assertIsNone(case.supervisor.run_next())
                finally:case.doCleanups()

    def test_cancel_or_binding_change_during_capability_read_never_invokes_send(self):
        for change in ("cancel","process","bytes","flag"):
            with self.subTest(change=change):
                case=GuardedWorkerTests(methodName="test_lost_reply_has_no_false_not_sent_and_no_reexecution")
                try:
                    case.setUp()
                    def mutate():
                        if change=="cancel":case.supervisor.cancel=threading.Event();case.supervisor.cancel.set()
                        elif change=="process":case.supervisor.connect_process=(999,case.supervisor.connect_process[1])
                        elif change=="flag":case.worker.supervised_send=False
                        else:
                            path=Path(case.service.db.execute("SELECT path FROM artifacts").fetchone()[0])
                            path.chmod(0o600);path.write_bytes(b"x"*path.stat().st_size);path.chmod(0o400)
                    case.before_capabilities_return=mutate;result=case.run_print()
                    self.assertEqual(result["state"],"failed");self.assertFalse(result["result"]["details"]["send_attempted"])
                    self.assertEqual(case.send_count,0)
                    self.assertEqual([c[0] for c in case.worker.calls],["capabilities"])
                finally:case.doCleanups()

    def test_queued_dispatch_after_admission_expiry_uses_original_absolute_deadlines(self):
        self.issue();self.submit();self.clock.tick(40);self.heartbeat();self.behavior="uncertain"
        # A live authenticated status after the time jump keeps the printer
        # current while this test isolates the original authorization deadlines.
        self.identity_monitor.report()
        self.service.worker["printer"]["observed_at"] = utc(self.clock.wall_time)
        result=self.supervisor.run_next()
        self.assertEqual(result["state"],"uncertain")
        execution=result["result"]["details"]["execution_authorization"]
        self.assertGreater(execution["issued_at"],self.authorization["admission_expires_at"])
        self.assertEqual(execution["original_owner_expires_at"],self.auth["expires_at"])
        self.assertEqual(execution["original_review_expires_at"],self.review["expires_at"])
        self.assertEqual(execution["execution_expires_at"],utc(self.dispatched+25))


class GuardedProcessBudgetTests(unittest.TestCase):
    setUp=budget_fixture.ReviewProcessBudgetTests.setUp
    process=budget_fixture.ReviewProcessBudgetTests.process
    connect=budget_fixture.ReviewProcessBudgetTests.connect

    def test_guarded_send_has_fixed_outer_budget_legacy_and_other_commands_unchanged(self):
        self.assertEqual(module.CONNECT_GUARDED_SEND_TIMEOUT,30)
        process=self.connect("time.sleep(0.2); print(json.dumps(dict(version=1,requestId=r['requestId'],ok=True,state='succeeded',result=dict(received=r))))",timeout=0.08,supervised=True)
        # The short child still exceeds the default budget. Leave enough room
        # for host interpreter startup while testing the exact budget selector.
        with mock.patch.object(module,"CONNECT_GUARDED_SEND_TIMEOUT",2.0):
            reply=process.request("sendConnectReview",fields={"mode":"guarded_dispatch"})
            self.assertEqual(reply["result"]["received"],{"version":1,"requestId":reply["requestId"],"command":"sendConnectReview","mode":"guarded_dispatch"})
            for command,fields in (("sendConnectReview",{"timeout":30,"budget":30}),
                                    ("capabilities",{"mode":"guarded_dispatch","timeout":30})):
                with self.subTest(command=command),self.assertRaises(SupervisorError) as error:
                    process.request(command,fields=fields)
                self.assertEqual(str(error.exception),"worker_timeout")
        self.assertTrue(process.lock.acquire(blocking=False));process.lock.release()

    def test_guarded_budget_cancellation_kills_synthetic_process_and_releases_lock(self):
        process=self.connect("time.sleep(10)",supervised=True)
        cancel=threading.Event();timer=threading.Timer(0.05,cancel.set)
        children=[];popen=module.subprocess.Popen
        def launch(*args,**kwargs):
            child=popen(*args,**kwargs);children.append(child);return child
        timer.start();self.addCleanup(timer.cancel);start=time.monotonic()
        with mock.patch.object(module.subprocess,"Popen",side_effect=launch),self.assertRaises(SupervisorError) as error:
            process.request("sendConnectReview",fields={"mode":"guarded_dispatch"},cancel=cancel)
        self.assertEqual(str(error.exception),"worker_cancelled");self.assertLess(time.monotonic()-start,1)
        self.assertTrue(children);self.assertTrue(all(child.poll() is not None for child in children))
        self.assertTrue(process.lock.acquire(blocking=False));process.lock.release()

    def test_actual_guarded_not_sent_envelope_requires_fixed_error_at_transport_boundary(self):
        # A transport-valid failure still requires the supervisor's complete
        # held-binding validation; these small details alone grant no result.
        body="print(json.dumps(dict(version=1,requestId=r['requestId'],ok=False,state='failed',result=dict(evidence='print_dispatch_observed',details=dict(schema_version=2,mode='guarded_dispatch',outcome=dict(kind='not_sent'))))))"
        process=self.connect(body,timeout=2,supervised=True)
        with self.assertRaises(SupervisorError) as error:process.request("sendConnectReview",fields={"mode":"guarded_dispatch"})
        self.assertEqual(str(error.exception),"invalid_worker_response")
        body=body.replace("state='failed',result=","state='failed',error='guardedDispatchNotSent',result=")
        process=self.connect(body,timeout=2,supervised=True)
        response=process.request("sendConnectReview",fields={"mode":"guarded_dispatch"})
        self.assertEqual(response["error"],"guardedDispatchNotSent")
        self.assertFalse(response["ok"]);self.assertEqual(response["state"],"failed")
