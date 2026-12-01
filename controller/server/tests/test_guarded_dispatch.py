"""Offline owner authorization, durable one-use admission, and no legacy Send fallback."""
import copy
import json
import os
import secrets
import ssl
import subprocess
import threading
import unittest
import uuid
from unittest import mock

from controller.server import dispatch_authorization as dispatch
from controller.server.http_server import ControllerHTTPServer
from controller.server.service import ControllerService, KINDS, utc, timestamp
from controller.server.supervisor import WorkerSupervisor, SupervisorError
from controller.server.supervised_server import load_worker_config
import test_controller
import test_supervised_print as fixture
import test_approved_review_refresh as approved_fixture
from test_connect_preparation import SYNTHETIC_SERIAL


class GuardedFixture:
    make_supervisor = fixture.SupervisedPrintTests.make_supervisor
    intent = fixture.SupervisedPrintTests.intent
    approve = approved_fixture.ApprovedReviewRefreshTests.approve

    def setUp(self):
        fixture.SupervisedPrintTests.setUp(self)
        self.approve(owner=False)
        self.owner_path.write_text(json.dumps(self.auth)); self.owner_path.chmod(0o600)
        self.supervisor.supervised_print_authorization_file = self.owner_path
        self.supervisor.supervised_dispatch_authorize = True
        self.service.supervised_dispatch_authorize = True
        self.service.guarded_dispatch_validator = self.supervisor._validate_guarded_dispatch_context
        self.worker.calls.clear()

    def authorization_raw(self, **changes):
        return json.dumps({**json.loads(self.intent()), "approved_review":self.auth["print_review"],
            "client_instance_id":self.app_id,"mode":"guarded_dispatch",**changes}).encode()

    def issue(self):
        self.response = self.supervisor.authorize_existing_print_review(self.authorization_raw())
        self.authorization = self.response["dispatch_authorization"]
        return self.response

    def raw(self, **changes):
        body = json.loads(self.intent()); body.pop("schema_version")
        body.update(id=str(uuid.uuid4()),kind="print",print_review=self.auth["print_review"],mode="guarded_dispatch",
            dispatch_authorization={"schema_version":1,"authorization_id":self.authorization["authorization_id"]})
        return json.dumps({**body,**changes}).encode()

    def submit(self):
        self.print_raw = self.raw(); self.job,_ = self.service.submit(self.print_raw)
        return self.job

    def heartbeat(self):
        self.service.worker["seen"] = self.clock.monotonic

    def claim(self):
        self.claimed = self.service.claim_next(self.supervisor.worker_id)
        self.token = self.claimed["claim_token"]
        self.service.mark_running(self.job["id"],self.token)

    def record(self):
        row = self.service.db.execute("SELECT binding,dispatched FROM job_supervised_print WHERE job=?",(self.job["id"],)).fetchone()
        return json.loads(row["binding"]),row["dispatched"]

    def dispatch(self):
        self.claim(); self.service.authorize_print_dispatch(self.job["id"],self.token)
        self.binding,self.dispatched = self.record()

    def outcome(self, state="uncertain", sent=None, source=None):
        result = dispatch.not_sent(self.binding,self.job["id"],utc(self.clock.wall_time))
        if state != "failed":
            sent = self.dispatched if sent is None else sent
            result["details"].update(send_attempted=True,send_attempted_at=utc(sent),
                dispatch_observed_at=utc(sent if source is None else source),observed_at=utc(max(self.clock.wall_time,sent)+0.001))
            result["details"]["outcome"].update(kind="connect_unique_task_started" if state=="succeeded" else "send_outcome_unknown",
                task_state="printing" if state=="succeeded" else None)
            if state=="succeeded": result["evidence"]="printer_execution_observed"
        return result


class GuardedDispatchTests(GuardedFixture,test_controller.ControllerFixture,unittest.TestCase):
    def test_feature_is_default_false_separate_from_commands_and_send_capability(self):
        self.assertNotIn("supervised_dispatch_authorize",KINDS)
        base=dict(printer_id="synthetic-printer",printer_label="Synthetic H2C",qualified_commands=("refresh_status","prepare_print"),
            adapter="connect",expected_printer_serial=SYNTHETIC_SERIAL,review_observation_qualified=True,
            enrolled_app_instance_id=self.app_id,supervised_print_authorization_file=self.owner_path)
        normal=WorkerSupervisor(self.service,self.worker,**base)
        self.assertFalse(self.service.status()["capabilities"]["supervised_dispatch_authorize"])
        self.assertCode("capability_unavailable",lambda:normal.authorize_existing_print_review(self.authorization_raw()))
        for changes in ({"supervised_dispatch_authorize":1},{"supervised_dispatch_authorize":True,"enrolled_app_instance_id":None},
                        {"supervised_dispatch_authorize":True,"review_observation_qualified":False}):
            with self.subTest(changes=changes), self.assertRaises(SupervisorError): WorkerSupervisor(self.service,self.worker,**{**base,**changes})
        guarded=WorkerSupervisor(self.service,self.worker,**base,supervised_dispatch_authorize=True)
        self.assertTrue(self.service.status()["capabilities"]["supervised_dispatch_authorize"])
        self.assertFalse(self.service.status()["capabilities"]["print"])
        self.assertNotIn("print",guarded.qualified_commands)

    def test_fast_authorization_preserves_old_record_with_aged_or_absent_metadata_and_no_helper(self):
        old=copy.deepcopy(self.review);self.clock.tick(45);self.heartbeat()
        self.service.worker["printer"]=None;self.service.print_review_context=None
        response=self.issue();auth=response["dispatch_authorization"]
        self.assertEqual(response["review"],old);self.assertEqual(self.service.get_print_review(old["review_id"]),old)
        self.assertEqual(set(auth),dispatch.AUTH_KEYS);self.assertEqual(auth["owner_expires_at"],self.auth["expires_at"])
        self.assertEqual(auth["admission_expires_at"],utc(self.clock.wall_time+15))
        self.assertNotIn("observed_at",auth);self.assertNotIn("qualified",auth);self.assertEqual(self.worker.calls,[])
        self.assertFalse(self.service.status()["capabilities"]["print"]);self.assertIsNone(self.service.status()["printer"])

    def test_absent_expired_wrong_grant_keeps_review_without_authority(self):
        for change in (None,{"expires_at":utc(self.clock.wall_time),"confirmed_at":utc(self.clock.wall_time-120)},
                       {"client_instance_id":str(uuid.uuid4())},{"human_readiness_confirmed":False}):
            with self.subTest(change=change):
                if change is None:self.owner_path.unlink()
                else:self.owner_path.write_text(json.dumps({**self.auth,**change}));self.owner_path.chmod(0o600)
                response=self.issue()
                self.assertEqual(response["review"],self.review);self.assertIsNone(response["dispatch_authorization"])
                self.assertEqual(response["authorization_blocker"],"owner_supervised_readiness_unavailable")
        self.assertEqual(self.worker.calls,[]);self.assertFalse(self.service.status()["capabilities"]["print"])

    def test_strict_route_request_ref_client_context_and_bytes(self):
        for change,code in (({"client_instance_id":str(uuid.uuid4())},"supervised_client_unenrolled"),
                            ({"approved_review":{**self.auth["print_review"],"review_sha256":"0"*64}},"print_review_digest_mismatch"),
                            ({"mode":"print"},"invalid_print_review"),({"arbitrary_action":"Send"},"invalid_print_review")):
            with self.subTest(change=change):self.assertCode(code,lambda:self.supervisor.authorize_existing_print_review(self.authorization_raw(**change)))
        before=copy.deepcopy(self.service.print_review_context)
        self.service.print_review_context["value"]["options"]["bed_leveling"]="on"
        self.assertCode("approved_print_review_changed",lambda:self.issue())
        self.service.print_review_context=before
        path=self.service.artifacts/(self.artifact["sha256"]+"-"+self.artifact["artifact_id"]+".3mf")
        path.chmod(0o600);path.write_bytes(b"changed retained package");path.chmod(0o400)
        self.assertCode("artifact_binding_mismatch",lambda:self.issue());self.assertEqual(self.worker.calls,[])

    def test_mixed_mode_refs_never_use_live_legacy_readiness(self):
        self.issue();gate=fixture.SupervisedPrintTests.authorize(self) # a different actual immutable review is deliberately irrelevant
        for changes,code in (({"mode":"legacy"},"invalid_dispatch_authorization"),
                             ({"dispatch_authorization":None},"invalid_dispatch_authorization"),
                             ({"dispatch_authorization":{"schema_version":True,"authorization_id":self.authorization["authorization_id"]}},"invalid_dispatch_authorization"),
                             ({"kind":"prepare_print"},"invalid_job"),
                             ({"print_review":gate["print_review"]},"print_review_binding_mismatch")):
            with self.subTest(changes=changes):self.assertCode(code,lambda:self.service.submit(self.raw(**changes)))
        for key in ("mode","dispatch_authorization"):
            body=json.loads(self.raw());body.pop(key)
            self.assertCode("invalid_dispatch_authorization",lambda:self.service.submit(json.dumps(body).encode()))

    def test_admission_expiry_and_monotonic_rollback_do_not_extend_owner_review(self):
        self.issue();self.clock.monotonic+=15;self.clock.wall_time-=30;self.heartbeat()
        self.assertCode("dispatch_authorization_expired",lambda:self.submit())
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM job_supervised_print").fetchone()[0],0)

    def test_wall_rollback_during_queue_does_not_extend_internal_execution_owner_deadline(self):
        self.auth["expires_at"]=utc(self.clock.wall_time+20);self.owner_path.write_text(json.dumps(self.auth))
        self.issue();self.submit();self.clock.tick(15);self.clock.wall_time-=10;self.heartbeat();self.dispatch()
        self.assertEqual(self.binding["execution_authorization"]["execution_expires_at"],utc(self.clock.wall_time+5))
        self.assertEqual(self.binding["execution_authorization"]["original_owner_expires_at"],self.auth["expires_at"])

    def test_owner_deadline_cannot_be_renewed_by_reissuing_changed_grant(self):
        self.issue();deadline=self.service.supervised_deadlines[self.auth["readiness_id"]]
        self.clock.tick(5);self.heartbeat();second=self.issue()["dispatch_authorization"]
        self.assertEqual(second["owner_expires_at"],self.auth["expires_at"])
        self.assertEqual(self.service.supervised_deadlines[self.auth["readiness_id"]],deadline)
        self.owner_path.write_text(json.dumps({**self.auth,"expires_at":utc(self.clock.wall_time+120),"confirmed_at":utc(self.clock.wall_time)}))
        self.assertIsNone(self.issue()["dispatch_authorization"])

    def test_queue_delay_does_not_require_expired_admission_but_dispatch_is_bounded_by_original_deadlines(self):
        self.issue();self.submit();self.clock.tick(40);self.heartbeat()
        self.identity_monitor.report()
        self.service.worker["printer"]["observed_at"] = utc(self.clock.wall_time)
        self.dispatch()
        execution=self.binding["execution_authorization"]
        self.assertEqual(set(execution),dispatch.EXECUTION_KEYS)
        self.assertEqual(execution["issued_at"],utc(self.clock.wall_time))
        self.assertEqual(execution["execution_expires_at"],utc(self.clock.wall_time+25))
        self.assertEqual(execution["original_owner_expires_at"],self.auth["expires_at"])
        self.assertCode("print_dispatch_consumed",lambda:self.service.authorize_print_dispatch(self.job["id"],self.token))

    def test_queue_delay_to_original_owner_expiry_cannot_claim(self):
        self.auth["expires_at"]=utc(self.clock.wall_time+20);self.owner_path.write_text(json.dumps(self.auth))
        self.issue();self.submit();self.clock.tick(20);self.heartbeat()
        self.assertIsNone(self.service.claim_next(self.supervisor.worker_id));self.assertEqual(self.worker.calls,[])

    def test_45_second_human_reading_plus_40_second_queue_preserves_120_choice_and_original_owner_limits(self):
        original=copy.deepcopy(self.review);self.clock.tick(45);self.heartbeat()
        self.identity_monitor.report()
        self.service.worker["printer"]["observed_at"] = utc(self.clock.wall_time)
        self.auth["confirmed_at"]=utc(self.clock.wall_time);self.auth["expires_at"]=utc(self.clock.wall_time+120)
        self.owner_path.write_text(json.dumps(self.auth));self.issue();self.submit()
        self.clock.tick(40);self.heartbeat()
        self.identity_monitor.report()
        self.service.worker["printer"]["observed_at"] = utc(self.clock.wall_time)
        self.dispatch()
        self.assertEqual(self.binding["review"],original)
        self.assertEqual(self.binding["execution_authorization"]["execution_expires_at"],utc(1_800_000_110))
        self.assertEqual(self.authorization["review_expires_at"],original["expires_at"])
        self.assertEqual(self.binding["execution_authorization"]["original_owner_expires_at"],self.auth["expires_at"])
        self.assertEqual(self.worker.calls,[])

    def test_duplicate_lost_reply_and_second_uuid_consume_once(self):
        self.issue();self.submit();job,created=self.service.submit(self.print_raw)
        self.assertFalse(created);self.assertEqual(job,self.job)
        self.assertEqual(job["mode"],"guarded_dispatch");self.assertEqual(job["dispatch_authorization"]["authorization_id"],self.authorization["authorization_id"])
        self.assertCode("print_review_consumed",lambda:self.service.submit(self.raw()))
        self.assertCode("print_review_consumed",lambda:self.issue())
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM job_supervised_print").fetchone()[0],1)

    def test_native_uppercase_artifact_uuid_is_same_binding_but_raw_replay_stays_exact(self):
        self.issue()
        body=json.loads(self.raw())
        for value,code in (("not-a-uuid","invalid_id"),(str(uuid.uuid4()),"print_review_binding_mismatch")):
            self.assertCode(code,lambda:self.service.submit(json.dumps({**body,"artifact_id":value}).encode()))
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM job_supervised_print").fetchone()[0],0)
        # Actual Swift Codable encodes these UUID fields in uppercase while
        # retaining the immutable lowercase review/authorization references.
        for key in ("id","controller_id","session_id","artifact_id"):body[key]=body[key].upper()
        raw=json.dumps(body).encode();job,created=self.service.submit(raw)
        self.assertTrue(created);self.assertEqual(job["artifact_id"],self.artifact["artifact_id"])
        self.assertEqual(job["print_review"],self.auth["print_review"])
        self.assertEqual(self.service.submit(raw),(job,False))
        body["artifact_id"]=body["artifact_id"].lower()
        self.assertCode("idempotency_conflict",lambda:self.service.submit(json.dumps(body).encode()))
        self.assertEqual(self.worker.calls,[])

    def test_restart_unused_authorization_is_gone_but_consumed_identical_post_reconciles(self):
        self.issue();unused=self.raw();self.submit();saved=self.print_raw
        self.service.close()
        self.service=ControllerService(self.root/"state",self.controller_id,clock=lambda:self.clock.monotonic,wall=lambda:self.clock.wall_time)
        job,created=self.service.submit(saved)
        self.assertFalse(created);self.assertEqual(job["state"],"failed");self.assertEqual(job["mode"],"guarded_dispatch")
        self.assertEqual(job["dispatch_authorization"],self.job["dispatch_authorization"])
        body=json.loads(unused);body["session_id"]=self.service.session_id
        self.assertCode("dispatch_authorization_unavailable",lambda:self.service.submit(json.dumps(body).encode()))
        self.assertIsNone(self.service.claim_next(self.supervisor.worker_id));self.assertEqual(self.worker.calls,[])

    def test_changed_process_enrollment_target_or_cancel_before_submission_rejects(self):
        self.issue()
        for field,value,code in (("connect_process",(999,self.supervisor.connect_process[1]),"prepared_review_origin_unavailable"),
                                 ("enrolled_app_instance_id",str(uuid.uuid4()),"supervised_client_unenrolled"),
                                 ("expected_printer_serial","CHANGED00000001","stale_printer_selection")):
            original=getattr(self.supervisor,field);setattr(self.supervisor,field,value)
            self.assertCode(code,lambda:self.submit());setattr(self.supervisor,field,original)
        self.supervisor.cancel=threading.Event();self.supervisor.cancel.set()
        self.assertCode("print_review_cancelled",lambda:self.submit());self.supervisor.cancel.clear()
        self.service.worker["printer"]["id"]="changed-target"
        self.assertCode("stale_printer_selection",lambda:self.submit())
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM job_supervised_print").fetchone()[0],0)

    def test_guarded_worker_is_typed_not_sent_without_any_helper_or_legacy_fallback(self):
        self.issue();self.submit()
        self.supervisor.qualified_commands=frozenset(("refresh_status","prepare_print","print"))
        with mock.patch.object(self.supervisor,"_run_supervised_print",side_effect=AssertionError("legacy Send fallback")):
            result=self.supervisor.run_next()
        self.assertEqual(result["state"],"failed");self.assertEqual(result["error"]["code"],"guarded_dispatch_unqualified")
        d=result["result"]["details"]
        self.assertEqual(d["schema_version"],2);self.assertEqual(d["outcome"]["kind"],"not_sent")
        self.assertFalse(d["send_attempted"]);self.assertIsNone(d["execution_authorization"]);self.assertIsNone(d["dispatch_observed_at"])
        self.assertEqual(self.worker.calls,[]);self.assertIsNone(self.supervisor.run_next())
        self.assertCode("print_review_consumed",lambda:self.service.submit(self.raw()))

    def test_typed_attempt_requires_held_execution_fresh_source_and_original_deadlines(self):
        self.issue();self.submit();self.dispatch()
        good=self.outcome("uncertain")
        for key,value in (("schema_version",1),("dispatch_observed_at",None),
                          ("dispatch_observed_at",utc(self.dispatched-15)),
                          ("execution_authorization",{**self.binding["execution_authorization"],"execution_expires_at":utc(self.dispatched+100)}),
                          ("send_attempted_at",self.binding["execution_authorization"]["execution_expires_at"])):
            bad=copy.deepcopy(good);bad["details"][key]=value
            self.assertCode("print_acceptance_unqualified",lambda:self.service.complete(self.job["id"],self.token,"uncertain",bad))
        self.service.complete(self.job["id"],self.token,"uncertain",good)
        self.assertEqual(self.service.get_job(self.job["id"])["result"],good)

    def test_task_observation_after_execution_expiry_can_correlate_only_the_timely_send(self):
        self.auth["expires_at"]=utc(self.clock.wall_time+10);self.owner_path.write_text(json.dumps(self.auth))
        self.issue();self.submit();self.dispatch();sent=self.dispatched+1
        self.clock.tick(20)
        good=self.outcome("uncertain",sent=sent,source=self.dispatched)
        self.service.complete(self.job["id"],self.token,"uncertain",good)
        self.assertEqual(self.service.get_job(self.job["id"])["state"],"uncertain")

    def test_recent_metadata_source_before_claimed_dispatch_is_rejected_then_fresh_dispatch_source_is_accepted(self):
        self.issue();self.submit();self.clock.tick(2);self.heartbeat();self.dispatch()
        before=self.outcome("uncertain",sent=self.dispatched+1,source=self.dispatched-1)
        self.assertCode("print_acceptance_unqualified",lambda:self.service.complete(self.job["id"],self.token,"uncertain",before))
        self.assertEqual(self.service.get_job(self.job["id"])["state"],"running")
        within=self.outcome("uncertain",sent=self.dispatched+1,source=self.dispatched+0.5)
        self.service.complete(self.job["id"],self.token,"uncertain",within)
        self.assertEqual(self.service.get_job(self.job["id"])["result"],within)

    def test_late_send_and_unrelated_old_task_are_rejected_even_with_later_fresh_readonly_observation(self):
        self.auth["expires_at"]=utc(self.clock.wall_time+10);self.owner_path.write_text(json.dumps(self.auth))
        self.issue();self.submit();self.dispatch();self.clock.tick(20)
        late=self.outcome("succeeded",sent=self.dispatched+10,source=self.dispatched+9)
        self.assertCode("print_acceptance_unqualified",lambda:self.service.complete(self.job["id"],self.token,"succeeded",late))
        old=self.outcome("succeeded",sent=self.dispatched+1,source=self.dispatched)
        old["details"]["outcome"]["staged_filename"]="PolyformDaily.gcode.3mf"
        self.assertCode("print_acceptance_unqualified",lambda:self.service.complete(self.job["id"],self.token,"succeeded",old))
        bare={"evidence":"printer_acceptance_confirmed"}
        self.assertCode("print_acceptance_unqualified",lambda:self.service.complete(self.job["id"],self.token,"succeeded",bare))

    def test_unknown_delivery_persists_same_printer_fence_across_restart(self):
        self.issue();self.submit();self.dispatch()
        self.service.complete(self.job["id"],self.token,"uncertain",self.outcome())
        # A newly reviewed same-printer reference still cannot bypass the
        # persisted uncertain start; the already-used old reference also fails.
        self.assertCode("print_review_consumed",lambda:self.issue())
        self.review=self.service.issue_print_review(self.intent())
        self.service.bind_prepared_print_review(self.review,self.supervisor.worker_id,self.supervisor.connect_process,self.stage)
        self.auth["print_review"]={"schema_version":1,"review_id":self.review["review_id"],"review_sha256":self.review["review_sha256"]}
        self.auth["readiness_id"]=str(uuid.uuid4());self.owner_path.write_text(json.dumps(self.auth))
        self.assertCode("printer_action_unresolved",lambda:self.issue())
        self.service.close();self.service=ControllerService(self.root/"state",self.controller_id,clock=lambda:self.clock.monotonic,wall=lambda:self.clock.wall_time)
        self.assertEqual(self.service.get_job(self.job["id"])["state"],"uncertain")
        replay,created=self.service.submit(self.print_raw);self.assertFalse(created);self.assertEqual(replay["state"],"uncertain")

    def test_cancel_or_process_change_during_fast_owner_read_rechecks_before_publication_and_releases_lock(self):
        from controller.server import print_dispatch
        read=print_dispatch.read_authorization
        original=self.supervisor.connect_process
        for action,code in ((lambda:setattr(self.supervisor,"connect_process",(999,original[1])),"prepared_review_origin_unavailable"),
                            (lambda:self.supervisor.cancel.set(),"print_review_cancelled")):
            self.supervisor.cancel=threading.Event()
            def changed(path):
                result=read(path);action();return result
            with mock.patch.object(print_dispatch,"read_authorization",side_effect=changed):self.assertCode(code,lambda:self.issue())
            self.supervisor.connect_process=original;self.supervisor.cancel.clear()
            acquired=[]
            def check():
                got=self.supervisor.operation_lock.acquire(timeout=0.1);acquired.append(got)
                if got:self.supervisor.operation_lock.release()
            thread=threading.Thread(target=check);thread.start();thread.join(1)
            self.assertEqual(acquired,[True]);self.assertEqual(self.service.dispatch_authorizations,{})

    def test_actual_private_configuration_allows_authorization_without_send_cli_qualification(self):
        path=self.root/"worker.json"
        base={"executable":"/synthetic/worker","application":"/synthetic/app","executable_sha256":"0"*64,
            "printer_id":"synthetic-printer","printer_label":"Synthetic H2C","adapter":"connect","expectedPrinterSerial":SYNTHETIC_SERIAL,
            "prepare_print_qualified":True,"stage_root":str(self.root/"stages"),"review_observation_qualified":True,
            "enrolled_app_instance_id":self.app_id,"supervised_print_authorization_file":str(self.owner_path),"supervised_dispatch_authorize":True}
        path.write_text(json.dumps(base));path.chmod(0o600);value=load_worker_config(path)
        self.assertTrue(value["supervised_dispatch_authorize"]);self.assertFalse(value.get("supervised_print_qualified",False))
        for change in ({"supervised_dispatch_authorize":1},{"supervised_dispatch_authorize":False},{"review_observation_qualified":False}):
            path.write_text(json.dumps({**base,**change}))
            with self.assertRaises(SupervisorError):load_worker_config(path)


class GuardedDispatchHTTPTests(GuardedFixture,test_controller.ControllerFixture,unittest.TestCase):
    request=test_controller.HTTPTests.request
    stop=test_controller.HTTPTests.stop

    def setUp(self):
        GuardedFixture.setUp(self)
        self.cert,self.key=self.root/"cert.pem",self.root/"key.pem"
        config=self.root/"openssl.cnf"
        config.write_text("[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n[dn]\nCN=localhost\n[ext]\nsubjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=critical,CA:TRUE\n")
        subprocess.run(["openssl","req","-x509","-newkey","rsa:2048","-nodes","-days","1","-config",str(config),
            "-keyout",str(self.key),"-out",str(self.cert)],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,check=True)
        self.token=secrets.token_urlsafe(32)
        self.server=ControllerHTTPServer(("127.0.0.1",0),self.service,self.token,self.cert,self.key,
            prepare_existing_print_review=self.supervisor.prepare_existing_print_review,
            authorize_existing_print_review=self.supervisor.authorize_existing_print_review)
        self.thread=threading.Thread(target=self.server.serve_forever,kwargs={"poll_interval":0.01},daemon=True)
        self.thread.start();self.addCleanup(self.stop);self.context=ssl.create_default_context(cafile=str(self.cert))

    def test_real_tls_authorization_flat_dto_and_print_echo_duplicate_without_execution(self):
        status,response=self.request("POST","/v1/print-authorizations",self.authorization_raw(),{"Content-Type":"application/json"})
        self.assertEqual(status,201);self.assertEqual(set(response),{"review","dispatch_authorization","authorization_blocker"})
        self.assertEqual(response["review"],self.review);self.authorization=response["dispatch_authorization"]
        self.assertEqual(set(self.authorization),dispatch.AUTH_KEYS);self.print_raw=self.raw()
        status,body=self.request("POST","/v1/jobs",self.print_raw,{"Content-Type":"application/json"})
        self.assertEqual(status,201);job=body["job"]
        self.assertEqual(job["mode"],"guarded_dispatch");self.assertEqual(job["dispatch_authorization"]["authorization_id"],self.authorization["authorization_id"])
        self.assertEqual(self.request("POST","/v1/jobs",self.print_raw,{"Content-Type":"application/json"}), (200,{"job":job}))
        self.assertEqual(self.request("GET","/v1/jobs/"+job["id"]),(200,{"job":job}));self.assertEqual(self.worker.calls,[])
        self.assertFalse(self.request("GET","/v1/status")[1]["capabilities"]["print"])

    def test_real_tls_absent_feature_owner_and_wrong_client_do_not_authorize(self):
        self.assertEqual(self.request("POST","/v1/print-authorizations",self.authorization_raw(),{"Content-Type":"application/json"},token=False)[0],401)
        self.service.supervised_dispatch_authorize=False
        self.assertEqual(self.request("POST","/v1/print-authorizations",self.authorization_raw(),{"Content-Type":"application/json"})[0],409)
        self.service.supervised_dispatch_authorize=True;self.owner_path.unlink()
        status,body=self.request("POST","/v1/print-authorizations",self.authorization_raw(),{"Content-Type":"application/json"})
        self.assertEqual(status,201);self.assertEqual(body["review"],self.review);self.assertIsNone(body["dispatch_authorization"])
        status,body=self.request("POST","/v1/print-authorizations",self.authorization_raw(client_instance_id=str(uuid.uuid4())),{"Content-Type":"application/json"})
        self.assertEqual(status,409);self.assertEqual(body["error"]["code"],"supervised_client_unenrolled");self.assertEqual(self.worker.calls,[])


if __name__ == "__main__": unittest.main()
