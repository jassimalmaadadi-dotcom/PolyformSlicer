"""Synthetic owner-local first-print contract; never a live worker or printer."""
import copy
import hashlib
import json
import os
from pathlib import Path
import unittest
import uuid
from unittest import mock

from controller.server import print_dispatch, print_review
from controller.server.service import ControllerService, KINDS, utc
from controller.server.supervisor import SupervisorError, WorkerProcess, WorkerSupervisor
from controller.server.supervised_server import load_worker_config
import test_controller
import test_prepared_review_bridge as prepared_fixture
from test_prepared_review_bridge import BoundReviewWorker
from test_connect_preparation import SYNTHETIC_SERIAL


class SupervisedPrintTests(test_controller.ControllerFixture, unittest.TestCase):
    def setUp(self):
        test_controller.ControllerFixture.setUp(self)
        self.root=self.root.resolve()
        self.service.paired_client_id = None
        self.worker = BoundReviewWorker(self)
        self.supervisor = self.make_supervisor()
        self.supervisor.refresh()
        # This existing worker fixture represents a selected synthetic printer;
        # bind it to an actual synthetic authenticated report-stream epoch.
        selected = dict(self.service.worker["printer"])
        selected.setdefault("identity", {"schema_version": 1, "serial_sha256": self.identity_monitor.serial,
                                         "source": "connect_selected_device_ui"})
        self.identity_monitor.report()
        self.service.worker_update(self.service.worker["id"], self.service.worker["capabilities"], selected)
        self.artifact, _ = self.upload()
        self.preparation_raw = self.body("prepare_print", artifact_id=self.artifact["artifact_id"], parameters={"plate_index": 1,
            "artifact_sha256": self.artifact["sha256"], "artifact_byte_count": self.artifact["byte_count"]})
        self.stage, _ = self.service.submit(self.preparation_raw)
        self.assertEqual(self.supervisor.run_next()["state"], "uncertain")
        self.service.request_reconciliation(self.stage["id"], json.dumps({"controller_id": self.controller_id,
            "session_id": self.service.session_id, "printer_id": "synthetic-printer"}).encode())
        self.assertEqual(self.supervisor.reconcile_next()["state"], "succeeded")
        self.worker.calls.clear()

    make_supervisor = prepared_fixture.PreparedReviewBridgeTests.make_supervisor
    intent = prepared_fixture.PreparedReviewBridgeTests.intent

    def authorize(self, **changes):
        self.review = self.supervisor.prepare_existing_print_review(self.intent())
        self.app_id = str(uuid.uuid4())
        self.auth = {"schema_version":1,"readiness_id":str(uuid.uuid4()),"client_instance_id":self.app_id,
            "controller_id":self.controller_id,"session_id":self.service.session_id,"printer_id":"synthetic-printer",
            "stage_request_id":self.stage["id"],"print_review":{"schema_version":1,"review_id":self.review["review_id"],"review_sha256":self.review["review_sha256"]},
            "authorization_receipt_id":"synthetic-owner-current-readiness-and-cloud-handy-receipt",
            "confirmed_at":utc(self.clock.wall_time),"expires_at":utc(self.clock.wall_time+60),
            "human_readiness_confirmed":True,"cloud_handy_ready_confirmed":True,**changes}
        self.service.configure_supervised_print(self.auth,self.supervisor.worker_id,self.supervisor.connect_process,self.app_id)
        return self.service.status()["supervised_print"]

    def raw(self):
        body=json.loads(self.intent());body.pop("schema_version")
        body.update(id=str(uuid.uuid4()),kind="print",print_review=self.auth["print_review"])
        return json.dumps(body).encode()

    def dispatch(self):
        self.job,_=self.service.submit(self.raw())
        claim=self.service.claim_next(self.supervisor.worker_id)
        self.token=claim["claim_token"]
        self.service.mark_running(self.job["id"],self.token)
        self.service.authorize_print_dispatch(self.job["id"],self.token)
        row=self.service.db.execute("SELECT binding,dispatched FROM job_supervised_print WHERE job=?",(self.job["id"],)).fetchone()
        self.binding=json.loads(row["binding"]);self.dispatched=row["dispatched"]

    def outcome(self, state="uncertain"):
        gate=self.binding["gate"];snapshot=self.binding["review"]
        attempted=state!="failed"
        return {"evidence":"printer_execution_observed" if state=="succeeded" else "print_dispatch_observed","details":{
            "schema_version":1,"job_id":self.job["id"],"readiness_id":gate["readiness_id"],"client_instance_id":self.app_id,
            "controller_id":self.controller_id,"session_id":self.service.session_id,"stage_request_id":self.stage["id"],
            "print_review":gate["print_review"],"artifact":gate["artifact"],"printer_id":"synthetic-printer",
            "serial_sha256":hashlib.sha256(SYNTHETIC_SERIAL.encode()).hexdigest(),
            "adapter":{"id":snapshot["adapter"]["id"],"version":snapshot["adapter"]["version"]},
            "process_id":self.binding["process"][0],"process_started_at":self.binding["process"][1],
            "send_attempted":attempted,"send_attempted_at":utc(self.dispatched) if attempted else None,"observed_at":utc(self.clock.wall_time+0.001 if state=="succeeded" else self.clock.wall_time),
            "outcome":{"kind":{"succeeded":"connect_unique_task_started","uncertain":"send_outcome_unknown","failed":"not_sent"}[state],
                "staged_filename":"stage-"+self.stage["id"]+".gcode.3mf","task_state":"printing" if state=="succeeded" else None,"correlation_id":None}}}

    def test_absent_gate_preserves_unknown_target_no_pairing_and_disabled_print(self):
        review=self.supervisor.prepare_existing_print_review(self.intent())
        status=self.service.status()
        self.assertNotIn("supervised_print",status);self.assertFalse(status["capabilities"]["print"])
        self.assertIsNone(review["paired_client_id"]);self.assertIn("physical_hardware_acceptance_pending",review["blockers"])
        self.assertEqual(status["printer"]["state"],"unknown");self.assertIsNone(status["printer"]["cloud_connected"])

    def test_explicit_actual_app_enrollment_and_both_human_attestations_required(self):
        self.authorize()
        for field,value in (("client_instance_id",str(uuid.uuid4())),("human_readiness_confirmed",False),("cloud_handy_ready_confirmed",False),("schema_version",True),("stage_request_id",str(uuid.uuid4()))):
            with self.subTest(field=field):
                bad={**self.auth,field:value}
                self.assertCode("supervised_print_unqualified",lambda:self.service.configure_supervised_print(bad,self.supervisor.worker_id,self.supervisor.connect_process,self.app_id))
                self.assertFalse(self.service.status()["capabilities"]["print"])

    def test_truthful_earlier_human_confirmation_does_not_renew_machine_ttl(self):
        self.authorize(confirmed_at=utc(self.clock.wall_time-90),expires_at=utc(self.clock.wall_time+25))
        self.assertEqual(self.service.status()["supervised_print"]["expires_at"],utc(self.clock.wall_time+15))
        self.clock.monotonic+=15;self.clock.wall_time-=60
        self.assertFalse(self.service.status()["capabilities"]["print"])
        self.assertCode("supervised_print_expired",lambda:self.service.submit(self.raw()))

    def test_private_file_mode_aliases_unknown_keys_and_duplicate_keys_fail_closed(self):
        self.authorize();path=self.root/"synthetic-owner.json"
        path.write_text(json.dumps(self.auth));path.chmod(0o600)
        self.assertEqual(print_dispatch.read_authorization(path),self.auth)
        path.chmod(0o644)
        with self.assertRaises(print_review.ReviewInvalid): print_dispatch.read_authorization(path)
        path.chmod(0o600);alias=self.root/"alias.json";alias.symlink_to(path)
        with self.assertRaises(print_review.ReviewInvalid): print_dispatch.read_authorization(alias)
        path.write_text(json.dumps(self.auth)[:-1]+',"schema_version":1}')
        with self.assertRaises(print_review.ReviewInvalid): print_dispatch.read_authorization(path)
        path.write_text(json.dumps({**self.auth,"send":True}))
        with self.assertRaises(print_review.ReviewInvalid): print_dispatch.read_authorization(path)

    def test_consumption_is_durable_once_per_readiness_and_review(self):
        self.authorize();raw=self.raw();job,new=self.service.submit(raw)
        self.assertTrue(new);self.assertFalse(self.service.submit(raw)[1])
        self.assertFalse(self.service.status()["capabilities"]["print"])
        self.assertCode("print_review_consumed",lambda:self.service.submit(self.raw()))
        different={**self.auth,"readiness_id":str(uuid.uuid4())}
        self.assertCode("supervised_print_unqualified",lambda:self.service.configure_supervised_print(different,self.supervisor.worker_id,self.supervisor.connect_process,self.app_id))
        self.assertFalse(self.service.status()["capabilities"]["print"])
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM job_supervised_print").fetchone()[0],1)
        self.assertEqual(self.service.get_job(job["id"])["state"],"accepted")

    def test_legacy_supervised_admission_accepts_same_uppercase_uuid_and_rejects_changed_or_malformed_id(self):
        self.authorize();self.worker.calls.clear();body=json.loads(self.raw())
        for value,code in (("not-a-uuid","invalid_id"),(str(uuid.uuid4()),"print_review_binding_mismatch")):
            self.assertCode(code,lambda:self.service.submit(json.dumps({**body,"artifact_id":value}).encode()))
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM job_supervised_print").fetchone()[0],0)
        body["artifact_id"]=body["artifact_id"].upper();raw=json.dumps(body).encode()
        job,created=self.service.submit(raw)
        self.assertTrue(created);self.assertEqual(job["artifact_id"],self.artifact["artifact_id"])
        self.assertEqual(job["print_review"],self.auth["print_review"])
        self.assertEqual(self.service.submit(raw),(job,False))
        body["artifact_id"]=body["artifact_id"].lower()
        self.assertCode("idempotency_conflict",lambda:self.service.submit(json.dumps(body).encode()))
        self.assertEqual(self.worker.calls,[])

    def test_changed_stage_context_worker_or_upload_cannot_claim(self):
        self.authorize();job,_=self.service.submit(self.raw())
        original=copy.deepcopy(self.service.print_review_context)
        for key in ("target","artifact","mapping","options","adapter"):
            with self.subTest(key=key):
                self.service.print_review_context=copy.deepcopy(original)
                self.service.print_review_context["value"][key]={} if key!="mapping" else []
                self.assertIsNone(self.service.claim_next(self.supervisor.worker_id))
        self.service.print_review_context=original
        self.service._preparation_origins.clear();self.assertIsNone(self.service.claim_next(self.supervisor.worker_id))
        self.service._preparation_origins[self.stage["id"]]=(self.controller_id,self.service.session_id)
        path=Path(self.service.db.execute("SELECT path FROM artifacts").fetchone()[0]);saved=path.read_bytes();path.chmod(0o600);path.write_bytes(b"x"*len(saved));path.chmod(0o400)
        self.assertIsNone(self.service.claim_next(self.supervisor.worker_id));self.assertEqual(self.service.get_job(job["id"])["state"],"accepted")

    def test_new_preparation_invalidates_owner_readiness_and_old_review_context(self):
        self.authorize()
        self.service.submit(self.body("prepare_print",artifact_id=self.artifact["artifact_id"],parameters={"plate_index":1,"artifact_sha256":self.artifact["sha256"],"artifact_byte_count":self.artifact["byte_count"]}))
        self.assertIsNone(self.service.supervised_print);self.assertIsNone(self.service.print_review_context)
        self.assertFalse(self.service.status()["capabilities"]["print"])

    def test_pre_dispatch_rechecks_context_and_never_claims_twice(self):
        self.authorize();job,_=self.service.submit(self.raw());claim=self.service.claim_next(self.supervisor.worker_id)
        self.service.mark_running(job["id"],claim["claim_token"])
        context=copy.deepcopy(self.service.print_review_context)
        self.service.print_review_context["value"]["options"]["bed_leveling"]="on"
        self.assertCode("stale_print_review",lambda:self.service.authorize_print_dispatch(job["id"],claim["claim_token"]))
        self.service.print_review_context=context
        self.service.authorize_print_dispatch(job["id"],claim["claim_token"])
        self.assertCode("print_dispatch_consumed",lambda:self.service.authorize_print_dispatch(job["id"],claim["claim_token"]))

    def test_self_asserted_task_start_is_rejected_without_transition_evidence(self):
        self.authorize();self.dispatch();result=self.outcome("succeeded")
        self.assertCode("print_acceptance_unqualified",lambda:self.service.complete(self.job["id"],self.token,"succeeded",result))
        self.assertEqual(self.service.get_job(self.job["id"])["state"],"running")

    def test_process_start_preserves_exact_numeric_equality_without_boolean_coercion(self):
        self.authorize();self.dispatch();result=self.outcome("uncertain")
        self.assertTrue(float(self.binding["process"][1]).is_integer())
        result["details"]["process_started_at"]=int(self.binding["process"][1])
        self.assertEqual(print_dispatch.validate_outcome(result,self.binding,self.job["id"],self.dispatched,self.clock.wall_time),"uncertain")
        for value in (True,float("nan"),float("inf"),int(self.binding["process"][1])+1):
            bad=copy.deepcopy(result);bad["details"]["process_started_at"]=value
            with self.assertRaises(print_review.ReviewInvalid):print_dispatch.validate_outcome(bad,self.binding,self.job["id"],self.dispatched,self.clock.wall_time)

    def test_bare_acceptance_and_execution_enums_remain_invalid(self):
        self.authorize();self.dispatch()
        for evidence in ("printer_acceptance_confirmed","printer_execution_observed"):
            self.assertCode("print_acceptance_unqualified",lambda:self.service.complete(self.job["id"],self.token,"succeeded",{"evidence":evidence}))
        self.assertEqual(self.service.get_job(self.job["id"])["state"],"running")

    def test_outcome_mismatches_and_sending_are_not_acceptance(self):
        self.authorize();self.dispatch();result=self.outcome("succeeded")
        mutations=[(("job_id",),str(uuid.uuid4())),(("readiness_id",),str(uuid.uuid4())),(("client_instance_id",),str(uuid.uuid4())),
            (("serial_sha256",),"a"*64),(("process_id",),True),(("process_started_at",),999.0),(("stage_request_id",),str(uuid.uuid4())),
            (("print_review","review_sha256"),"b"*64),(("artifact","project_revision"),True),(("send_attempted",),1),
            (("observed_at",),utc(self.dispatched-1)),(("send_attempted_at",),utc(self.dispatched-1)),
            (("outcome","staged_filename"),"unrelated.gcode.3mf"),(("outcome","task_state"),"sending"),(("outcome","kind"),"upload_complete")]
        for keys,value in mutations:
            bad=copy.deepcopy(result);node=bad["details"]
            for k in keys[:-1]:node=node[k]
            node[keys[-1]]=value
            with self.subTest(keys=keys): self.assertCode("print_acceptance_unqualified",lambda:self.service.complete(self.job["id"],self.token,"succeeded",bad))

    def test_uncertain_delivery_fences_new_job_and_restart_keeps_fence(self):
        self.authorize();self.dispatch();result=self.outcome()
        self.service.complete(self.job["id"],self.token,"uncertain",result)
        self.assertEqual(self.service.get_job(self.job["id"])["result"],result)
        self.assertCode("print_review_consumed",lambda:self.service.submit(self.raw()))
        self.assertFalse(self.service.status()["capabilities"]["print"])
        self.service.close()
        self.service=ControllerService(self.root/"state",self.controller_id,clock=lambda:self.clock.monotonic,wall=lambda:self.clock.wall_time)
        self.assertIsNone(self.service.supervised_print)
        self.assertEqual(self.service.get_job(self.job["id"])["state"],"uncertain")
        self.service.worker_update("synthetic-new-worker",{k:True for k in KINDS},{"id":"synthetic-printer","name":"Synthetic","state":"idle","observed_at":utc(self.clock.wall_time),"cloud_connected":True})
        self.assertCode("printer_action_unresolved",lambda:self.service.submit(self.body("home")))
        self.assertEqual(self.service.submit(self.body("refresh_status"))[0]["state"],"accepted")
        self.identity_monitor.close()
        self.identity_monitor = test_controller.SyntheticAuthenticatedIdentityMonitor(self.service, self.clock, serial=__import__("hashlib").sha256(b"OTHER_SYNTHETIC").hexdigest())
        self.addCleanup(self.identity_monitor.close)
        self.service._native_model_sink = self.identity_monitor
        self.identity_monitor.report()
        self.service.worker_update("synthetic-new-worker",{k:True for k in KINDS},{"id":"unrelated","name":"Synthetic unrelated","state":"idle","observed_at":utc(self.clock.wall_time),"cloud_connected":True,"identity":{"schema_version":1,"serial_sha256":self.identity_monitor.serial,"source":"connect_selected_device_ui"}})
        self.assertEqual(self.service.submit(self.body("home",printer_id="unrelated"))[0]["printer_id"],"unrelated")

    def test_known_not_sent_is_failed_without_a_physical_fence(self):
        self.authorize();self.dispatch();self.service.complete(self.job["id"],self.token,"failed",self.outcome("failed"))
        self.assertEqual(self.service.get_job(self.job["id"])["state"],"failed")
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM jobs WHERE state='uncertain'").fetchone()[0],0)

    def test_supervisor_sends_exact_once_preserves_uncertain_result_and_refresh_does_not_rearm(self):
        self.authorize();path=self.root/"synthetic-owner.json";path.write_text(json.dumps(self.auth));path.chmod(0o600)
        self.supervisor.supervised_print_authorization_file=path;self.supervisor.enrolled_app_instance_id=self.app_id
        self.supervisor.qualified_commands=frozenset(("refresh_status","prepare_print","print"))
        job,_=self.service.submit(self.raw());self.job=job
        self.assertTrue(self.supervisor._load_supervised_authorization())
        original=self.worker.request;calls=[]
        def request(command,**arguments):
            if command=="capabilities":
                response=original(command,**arguments);response["result"]["supportedCommands"].append("sendConnectReview");return response
            if command!="sendConnectReview":return original(command,**arguments)
            calls.append(arguments)
            row=self.service.db.execute("SELECT binding,dispatched FROM job_supervised_print WHERE job=?",(job["id"],)).fetchone()
            self.binding=json.loads(row["binding"]);self.dispatched=row["dispatched"]
            self.assertEqual(arguments["fields"]["printReview"],self.review)
            self.assertEqual(arguments["fields"]["supervisedReadiness"],self.binding["gate"])
            self.assertEqual(arguments["fields"]["expectedProcess"],{"process_id":self.binding["process"][0],"process_started_at":self.binding["process"][1]})
            return {"version":1,"requestId":job["id"],"ok":False,"state":"uncertain","result":self.outcome()}
        with mock.patch.object(self.worker,"request",side_effect=request):
            completed=self.supervisor.run_next()
            self.assertEqual(completed["state"],"uncertain");self.assertEqual(completed["result"],self.outcome())
            self.assertIsNone(self.supervisor.run_next())
        self.assertEqual(len(calls),1);self.assertFalse(self.supervisor._load_supervised_authorization())

    def test_supervisor_bare_success_becomes_uncertain_once(self):
        self.authorize();self.supervisor.qualified_commands=frozenset(("refresh_status","prepare_print","print"))
        job,_=self.service.submit(self.raw());original=self.worker.request;calls=[]
        def request(command,**arguments):
            if command=="capabilities":
                reply=original(command,**arguments);reply["result"]["supportedCommands"].append("sendConnectReview");return reply
            calls.append(command)
            return {"version":1,"requestId":job["id"],"ok":True,"state":"succeeded","result":{"evidence":"printer_acceptance_confirmed"}}
        with mock.patch.object(self.worker,"request",side_effect=request):
            self.assertEqual(self.supervisor.run_next()["state"],"uncertain");self.assertIsNone(self.supervisor.run_next())
        self.assertEqual(calls,["sendConnectReview"])

    def test_supervisor_transport_loss_after_dispatch_stays_uncertain_without_retry(self):
        self.authorize();self.supervisor.qualified_commands=frozenset(("refresh_status","prepare_print","print"))
        job,_=self.service.submit(self.raw());original=self.worker.request;calls=[]
        def request(command,**arguments):
            if command=="capabilities":
                reply=original(command,**arguments);reply["result"]["supportedCommands"].append("sendConnectReview");return reply
            calls.append(command);raise SupervisorError("worker_outcome_unknown")
        with mock.patch.object(self.worker,"request",side_effect=request):
            self.assertEqual(self.supervisor.run_next()["state"],"uncertain");self.assertIsNone(self.supervisor.run_next())
        self.assertEqual(calls,["sendConnectReview"])

    def test_worker_launcher_flag_is_trusted_literal_and_default_blocks_send_before_spawn(self):
        helper=self.root/"synthetic-helper";app=self.root/"Synthetic.app";app.mkdir()
        helper.write_text("#!/usr/bin/python3\nimport json,sys\nr=json.loads(sys.stdin.readline())\nprint(json.dumps(dict(version=1,requestId=r['requestId'],ok=True,state='succeeded',result=dict(argv=sys.argv[1:]))))\n")
        helper.chmod(0o700);digest=hashlib.sha256(helper.read_bytes()).hexdigest()
        artifacts=self.root/"synthetic-artifact-root";stages=self.root/"synthetic-stage-root"
        artifacts.mkdir(mode=0o700);stages.mkdir(mode=0o700)
        kwargs={"artifact_root":artifacts,"stage_root":stages,"adapter":"connect"}
        disabled=WorkerProcess(helper,app,digest,**kwargs)
        with self.assertRaises(SupervisorError):disabled.request("sendConnectReview",fields={"supervised_send":True})
        enabled=WorkerProcess(helper,app,digest,supervised_send=True,**kwargs)
        argv=enabled.request("capabilities")["result"]["argv"]
        self.assertEqual(argv[2:6],["--adapter","connect","--supervised-send","true"])
        for bad in ("true",1):
            with self.assertRaises(SupervisorError):WorkerProcess(helper,app,digest,supervised_send=bad,**kwargs)

    def test_configuration_default_false_and_explicit_root_cli_cannot_be_request_enabled(self):
        path=self.root/"synthetic-worker.json"
        base={"executable":"/synthetic/worker","application":"/synthetic/Connect.app","executable_sha256":"a"*64,"printer_id":"synthetic-printer","printer_label":"Synthetic H2C"}
        def load(changes):
            path.write_text(json.dumps({**base,**changes}));path.chmod(0o600);return load_worker_config(path)
        self.assertNotIn("supervised_print_qualified",load({}))
        for changes in ({"supervised_print_qualified":True},{"supervised_print_qualified":1},{"supervised_print_qualified":False,"enrolled_app_instance_id":str(uuid.uuid4())}):
            with self.assertRaises(SupervisorError):load(changes)
        with self.assertRaises(SupervisorError):WorkerProcess("/synthetic/missing","/synthetic/Connect.app","a"*64,supervised_send=True)
        self.authorize();grant=self.root/"owner.json";grant.write_text(json.dumps(self.auth));grant.chmod(0o600)
        valid={"adapter":"connect","expectedPrinterSerial":SYNTHETIC_SERIAL,"prepare_print_qualified":True,"stage_root":str(self.root/"stages"),"review_observation_qualified":True,"supervised_print_qualified":True,"enrolled_app_instance_id":self.app_id,"supervised_print_authorization_file":str(grant)}
        self.assertTrue(load(valid)["supervised_print_qualified"])
