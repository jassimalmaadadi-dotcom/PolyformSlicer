"""Synthetic exact-approved metadata refresh; no installed app or printer access."""
import copy
import json
import secrets
import ssl
import subprocess
import threading
import unittest
import uuid
from unittest import mock

from controller.server.http_server import ControllerHTTPServer
from controller.server import print_review
from controller.server.service import ControllerError, ControllerService, KINDS, timestamp, utc
from controller.server.supervisor import WorkerSupervisor, SupervisorError
from controller.server.supervised_server import load_worker_config
import test_controller
import test_supervised_print as fixture
from test_connect_preparation import SYNTHETIC_SERIAL


class ApprovedReviewRefreshTests(test_controller.ControllerFixture, unittest.TestCase):
    setUp = fixture.SupervisedPrintTests.setUp
    make_supervisor = fixture.SupervisedPrintTests.make_supervisor
    intent = fixture.SupervisedPrintTests.intent
    raw = fixture.SupervisedPrintTests.raw
    dispatch = fixture.SupervisedPrintTests.dispatch

    def approve(self, owner=True):
        self.review = self.supervisor.prepare_existing_print_review(self.intent())
        self.app_id = str(uuid.uuid4())
        self.supervisor.enrolled_app_instance_id = self.app_id
        self.auth = {"schema_version":1,"readiness_id":str(uuid.uuid4()),"client_instance_id":self.app_id,
            "controller_id":self.controller_id,"session_id":self.service.session_id,"printer_id":"synthetic-printer",
            "stage_request_id":self.stage["id"],"print_review":{"schema_version":1,"review_id":self.review["review_id"],"review_sha256":self.review["review_sha256"]},
            "authorization_receipt_id":"synthetic-explicit-owner-and-cloud-handy-attestation",
            "confirmed_at":utc(self.clock.wall_time),"expires_at":utc(self.clock.wall_time+120),
            "human_readiness_confirmed":True,"cloud_handy_ready_confirmed":True}
        self.owner_path=self.root/"owner.json"
        if owner:
            self.owner_path.write_text(json.dumps(self.auth));self.owner_path.chmod(0o600)
            self.supervisor.supervised_print_authorization_file=self.owner_path
            self.supervisor.qualified_commands=frozenset(("refresh_status","prepare_print","print"))
        self.worker.calls.clear()

    def refresh_raw(self, **changes):
        return json.dumps({**json.loads(self.intent()),"approved_review":self.auth["print_review"],
                           "client_instance_id":self.app_id,**changes}).encode()

    def heartbeat_unknown(self):
        # Simulates the existing background About-unavailable heartbeat, with
        # no fabricated target freshness and no renewal of the review observation.
        self.supervisor.unavailable("synthetic_about_hidden")

    def test_45_seconds_reading_and_40_second_metadata_work_dispatches_same_120_second_review(self):
        self.approve();original=copy.deepcopy(self.review)
        self.clock.tick(45);self.heartbeat_unknown()
        self.auth["confirmed_at"]=utc(self.clock.wall_time)
        self.auth["expires_at"]=utc(self.clock.wall_time+120)
        self.owner_path.write_text(json.dumps(self.auth));self.owner_path.chmod(0o600)
        request=self.worker.request
        def delayed(command, **arguments):
            if command=="prepareConnectReview":self.clock.tick(30) # disk/setup, before actual observations
            return request(command, **arguments)
        self.worker.before_review_return=lambda:self.clock.tick(10)
        with mock.patch.object(self.worker,"request",side_effect=delayed):
            response=self.supervisor.prepare_existing_print_review(self.refresh_raw())
        gate=response["supervised_print"]
        self.assertEqual(response["review"],original);self.assertIsNone(response["readiness_blocker"])
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM print_reviews").fetchone()[0],1)
        self.assertEqual(timestamp(gate["observed_at"])-timestamp(original["created_at"]),75)
        self.assertEqual(timestamp(gate["expires_at"])-timestamp(original["created_at"]),90)
        self.assertEqual(self.service.supervised_print["deadline"],90)
        self.assertEqual(self.clock.monotonic,85)
        self.identity_monitor.report()
        self.service.worker["printer"]["observed_at"] = utc(self.clock.wall_time)
        self.dispatch();self.assertIsNotNone(self.dispatched)
        self.assertEqual(self.binding["review"],original)
        self.assertEqual(self.binding["gate"]["print_review"],self.auth["print_review"])
        self.assertEqual([name for name,_ in self.worker.calls],["prepareConnectReview"])
        self.assertEqual(self.service.get_print_review(original["review_id"]),original)

    def test_gate_status_is_read_without_the_service_lock_held(self):
        # status() takes the LAN print ledger's lock first; holding the service
        # lock around it would invert the ledger's lock order (deadlock risk).
        self.approve()
        held = []
        status = self.service.status
        def spy():
            held.append(self.service.lock._is_owned())
            return status()
        with mock.patch.object(self.service, "status", side_effect=spy):
            response = self.supervisor.prepare_existing_print_review(self.refresh_raw())
        self.assertIsNotNone(response["supervised_print"])
        self.assertIsNone(response["readiness_blocker"])
        self.assertEqual(held, [False])

    def test_repeated_same_grant_reobservations_before_consumption_keep_owner_expiry_and_old_review(self):
        self.approve()
        first=self.supervisor.prepare_existing_print_review(self.refresh_raw())["supervised_print"]
        owner_deadline=self.service.supervised_deadlines[self.auth["readiness_id"]]
        self.clock.tick(20);self.heartbeat_unknown()
        second=self.supervisor.prepare_existing_print_review(self.refresh_raw())["supervised_print"]
        self.assertIsNotNone(second);self.assertEqual(first["readiness_id"],second["readiness_id"])
        self.assertGreater(timestamp(second["observed_at"]),timestamp(first["observed_at"]))
        self.assertEqual(self.service.supervised_deadlines[self.auth["readiness_id"]],owner_deadline)
        self.assertEqual(self.service.supervised_print["binding"]["authorization"],self.auth)
        self.assertEqual(self.service.get_print_review(self.review["review_id"]),self.review)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM print_reviews").fetchone()[0],1)
        self.service.submit(self.raw());before=len(self.worker.calls)
        self.assertCode("print_review_consumed",lambda:self.supervisor.prepare_existing_print_review(self.refresh_raw()))
        self.assertEqual(len(self.worker.calls),before)
        self.assertFalse(self.service.status()["capabilities"]["print"])
        self.assertCode("supervised_print_unqualified",lambda:self.service.configure_supervised_print(self.auth,self.supervisor.worker_id,self.supervisor.connect_process,self.app_id))

    def test_owner_missing_expired_or_wrong_reference_returns_no_authority_but_same_metadata(self):
        self.approve(owner=False)
        response=self.supervisor.prepare_existing_print_review(self.refresh_raw())
        self.assertEqual(response["review"],self.review);self.assertIsNone(response["supervised_print"])
        self.assertEqual(response["readiness_blocker"],"owner_supervised_readiness_unavailable")
        self.assertFalse(self.service.status()["capabilities"]["print"])
        # A valid private path with an expired actual owner confirmation also
        # cannot borrow the fresh machine observation as a human renewal.
        self.supervisor.qualified_commands=frozenset(("refresh_status","prepare_print","print"))
        self.supervisor.supervised_print_authorization_file=self.owner_path
        self.auth["confirmed_at"]=utc(self.clock.wall_time-120);self.auth["expires_at"]=utc(self.clock.wall_time)
        self.owner_path.write_text(json.dumps(self.auth));self.owner_path.chmod(0o600)
        response=self.supervisor.prepare_existing_print_review(self.refresh_raw())
        self.assertEqual(response["review"],self.review);self.assertIsNone(response["supervised_print"])
        self.assertFalse(self.service.status()["capabilities"]["print"])

    def test_same_grant_refresh_never_extends_owner_expiry_or_accepts_changed_authorization(self):
        self.approve()
        self.auth["expires_at"]=utc(self.clock.wall_time+25)
        self.owner_path.write_text(json.dumps(self.auth));self.owner_path.chmod(0o600)
        first=self.supervisor.prepare_existing_print_review(self.refresh_raw())["supervised_print"]
        self.assertEqual(timestamp(first["expires_at"]),self.clock.wall_time+15)
        self.clock.tick(20);self.heartbeat_unknown()
        second=self.supervisor.prepare_existing_print_review(self.refresh_raw())["supervised_print"]
        self.assertEqual(timestamp(second["expires_at"]),timestamp(self.auth["expires_at"]))
        self.assertEqual(self.service.supervised_deadlines[self.auth["readiness_id"]],25)
        self.owner_path.write_text(json.dumps({**self.auth,"expires_at":utc(timestamp(self.auth["expires_at"])+1)}));self.owner_path.chmod(0o600)
        response=self.supervisor.prepare_existing_print_review(self.refresh_raw())
        self.assertIsNone(response["supervised_print"])
        self.owner_path.write_text(json.dumps(self.auth));self.owner_path.chmod(0o600)
        self.clock.monotonic+=5;self.clock.wall_time-=1
        response=self.supervisor.prepare_existing_print_review(self.refresh_raw())
        self.assertIsNone(response["supervised_print"])
        self.assertEqual(self.service.supervised_deadlines[self.auth["readiness_id"]],25)

    def test_grant_for_another_equal_choice_review_cannot_substitute_the_approved_reference(self):
        self.approve(owner=False)
        another=self.supervisor.prepare_existing_print_review(self.intent())
        self.auth["print_review"]={"schema_version":1,"review_id":another["review_id"],"review_sha256":another["review_sha256"]}
        self.owner_path.write_text(json.dumps(self.auth));self.owner_path.chmod(0o600)
        self.supervisor.supervised_print_authorization_file=self.owner_path
        self.supervisor.qualified_commands=frozenset(("refresh_status","prepare_print","print"))
        original={"schema_version":1,"review_id":self.review["review_id"],"review_sha256":self.review["review_sha256"]}
        result=self.supervisor.prepare_existing_print_review(self.refresh_raw(approved_review=original))
        self.assertEqual(result["review"],self.review);self.assertIsNone(result["supervised_print"])
        self.assertFalse(self.service.status()["capabilities"]["print"])
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM print_reviews").fetchone()[0],2)

    def test_uploaded_bytes_changed_while_waiting_cannot_publish_fresh_readiness(self):
        self.approve()
        path=self.service.artifacts/(self.artifact["sha256"]+"-"+self.artifact["artifact_id"]+".3mf")
        def change():
            data=path.read_bytes();path.chmod(0o600);path.write_bytes(b"x"*len(data));path.chmod(0o400)
        self.worker.before_review_return=change
        self.assertCode("artifact_binding_mismatch",lambda:self.supervisor.prepare_existing_print_review(self.refresh_raw()))
        self.assertIsNone(self.service.print_review_context)
        self.assertFalse(self.service.status()["capabilities"]["print"])

    def test_actual_source_age_deadline_is_not_a_new_15_seconds_at_publication_or_rollback(self):
        self.approve()
        self.worker.before_review_return=lambda:self.clock.tick(11)
        gate=self.supervisor.prepare_existing_print_review(self.refresh_raw())["supervised_print"]
        self.assertIsNotNone(gate)
        self.assertEqual(self.service.supervised_print["deadline"],15)
        self.assertEqual(self.service.print_review_context["observation_deadline"],15)
        self.clock.monotonic+=4;self.clock.wall_time-=20
        self.assertFalse(self.service.status()["capabilities"]["print"])

    def test_changed_choices_or_process_abort_without_substituting_a_new_review(self):
        self.approve(owner=False)
        original=self.supervisor.connect_process
        for path,value in ((('deviceIdentity','firmware'),'changed'),(('selectedMappingObservation','slotID'),'A2'),
                           (('optionsObservation','bedLeveling'),'on'),(('projectBinding','nozzleGroup'),1)):
            with self.subTest(path=path):
                self.worker.changes=[(path,value)]
                with self.assertRaises(ControllerError):self.supervisor.prepare_existing_print_review(self.refresh_raw())
                self.assertIsNone(self.service.print_review_context)
                self.assertEqual(self.service.get_print_review(self.review["review_id"]),self.review)
                self.assertEqual(self.service.db.execute("SELECT count(*) FROM print_reviews").fetchone()[0],1)
        self.worker.changes=[];self.supervisor.connect_process=(original[0]+1,original[1])
        before=len(self.worker.calls)
        self.assertCode("prepared_review_origin_unavailable",lambda:self.supervisor.prepare_existing_print_review(self.refresh_raw()))
        self.assertEqual(len(self.worker.calls),before)

    def test_bad_reference_enrollment_revision_expiry_and_consumption_reject_before_helper(self):
        self.approve(owner=False)
        for change in ({"client_instance_id":str(uuid.uuid4())},{"approved_review":{**self.auth["print_review"],"review_sha256":"0"*64}},
                       {"approved_review":None},{"client_instance_id":None},{"arbitraryAction":"Send"},
                       {"parameters":{**json.loads(self.intent())["parameters"],"project_revision":5}}):
            with self.subTest(change=change):
                before=len(self.worker.calls)
                with self.assertRaises(ControllerError):self.supervisor.prepare_existing_print_review(self.refresh_raw(**change))
                self.assertEqual(len(self.worker.calls),before)
        self.clock.tick(120);self.heartbeat_unknown();before=len(self.worker.calls)
        self.assertCode("print_review_expired",lambda:self.supervisor.prepare_existing_print_review(self.refresh_raw()))
        self.assertEqual(len(self.worker.calls),before)

    def test_old_saved_60_second_record_keeps_body_digest_and_expiry_after_new_policy(self):
        with mock.patch.object(print_review,"REVIEW_TTL",60):self.approve(owner=False)
        original=copy.deepcopy(self.review)
        self.clock.tick(45);self.heartbeat_unknown()
        result=self.supervisor.prepare_existing_print_review(self.refresh_raw())
        self.assertEqual(result["review"],original)
        self.assertEqual(timestamp(result["review"]["expires_at"])-timestamp(original["created_at"]),60)
        self.clock.tick(15);self.heartbeat_unknown()
        self.assertCode("print_review_expired",lambda:self.supervisor.prepare_existing_print_review(self.refresh_raw()))
        self.assertEqual(self.service.get_print_review(original["review_id"]),original)

    def test_original_boot_stage_and_pair_binding_cannot_be_reconstructed_from_saved_rows(self):
        self.approve(owner=False);before=len(self.worker.calls)
        origin=self.service._prepared_review_origins.pop(self.review["review_id"])
        self.assertCode("prepared_review_origin_unavailable",lambda:self.supervisor.prepare_existing_print_review(self.refresh_raw()))
        self.service._prepared_review_origins[self.review["review_id"]]=origin
        self.service.paired_client_id=str(uuid.uuid4())
        self.assertCode("stale_print_review",lambda:self.supervisor.prepare_existing_print_review(self.refresh_raw()))
        self.assertEqual(len(self.worker.calls),before)
        self.service.paired_client_id=None
        self.service.close()
        self.service=ControllerService(self.root/"state",self.controller_id,clock=lambda:self.clock.monotonic,wall=lambda:self.clock.wall_time)
        self.supervisor=self.make_supervisor(service=self.service)
        self.supervisor.enrolled_app_instance_id=self.app_id
        with self.assertRaises(ControllerError):self.supervisor.prepare_existing_print_review(self.refresh_raw())
        self.assertEqual(self.service.get_print_review(self.review["review_id"]),self.review)
        self.assertFalse(self.service.status()["capabilities"]["print"])

    def test_await_session_cancel_context_and_worker_changes_abort_and_release_lock(self):
        self.approve(owner=False)
        worker=copy.deepcopy(self.service.worker);session=self.service.session_id
        for kind in ('session','cancel','context','worker','stage'):
            with self.subTest(kind=kind):
                self.service.worker=copy.deepcopy(worker);self.service.session_id=session
                self.service.db.execute("UPDATE jobs SET state='succeeded' WHERE id=?",(self.stage["id"],))
                self.supervisor.cancel=threading.Event()
                def mutate():
                    if kind=='session':self.service.session_id=str(uuid.uuid4())
                    elif kind=='cancel':self.supervisor.cancel.set()
                    elif kind=='context':self.service.publish_print_review_context(self.supervisor.worker_id,{"schema_version":1,**{k:self.review[k] for k in ('adapter','target','artifact','mapping','options','observation')},"blockers":[]})
                    elif kind=='worker':self.service.worker['id']='different-worker'
                    else:self.service.db.execute("UPDATE jobs SET state='uncertain' WHERE id=?",(self.stage['id'],))
                self.worker.before_review_return=mutate
                with self.assertRaises(ControllerError):self.supervisor.prepare_existing_print_review(self.refresh_raw())
                self.assertIsNone(self.service.print_review_context)
                acquired=[]
                def acquire():
                    got=self.supervisor.operation_lock.acquire(blocking=False);acquired.append(got)
                    if got:self.supervisor.operation_lock.release()
                thread=threading.Thread(target=acquire);thread.start();thread.join(1)
                self.assertEqual(acquired,[True]);self.assertFalse(thread.is_alive())
        self.worker.before_review_return=None

    def test_check_capability_is_owner_configured_feature_only_outside_command_kinds(self):
        self.assertNotIn('supervised_print_check',KINDS)
        self.assertFalse(self.service.status()['capabilities']['supervised_print_check'])
        app=str(uuid.uuid4())
        supervisor=WorkerSupervisor(self.service,self.worker,printer_id='synthetic-printer',printer_label='Synthetic H2C',
            qualified_commands=('refresh_status','prepare_print'),adapter='connect',expected_printer_serial=SYNTHETIC_SERIAL,
            review_observation_qualified=True,enrolled_app_instance_id=app)
        self.assertTrue(self.service.status()['capabilities']['supervised_print_check'])
        self.assertFalse(self.service.status()['capabilities']['print'])
        path=self.root/'worker.json'
        base={'executable':'/synthetic/worker','application':'/synthetic/app','executable_sha256':'0'*64,
              'printer_id':'synthetic-printer','printer_label':'Synthetic H2C','adapter':'connect','expectedPrinterSerial':SYNTHETIC_SERIAL,
              'prepare_print_qualified':True,'stage_root':str(self.root/'stages'),'review_observation_qualified':True,'enrolled_app_instance_id':app}
        path.write_text(json.dumps(base));path.chmod(0o600)
        self.assertEqual(load_worker_config(path)['enrolled_app_instance_id'],app)
        self.assertNotIn('supervised_print_qualified',load_worker_config(path))
        self.assertNotIn('supervised_print_authorization_file',load_worker_config(path))
        self.assertFalse(supervisor.qualified_commands & {'print'})
        for change in ({'review_observation_qualified':False},{'enrolled_app_instance_id':True},{'supervised_print_authorization_file':str(path)}):
            path.write_text(json.dumps({**base,**change}));path.chmod(0o600)
            with self.assertRaises(SupervisorError):load_worker_config(path)


class ApprovedReviewHTTPTests(test_controller.ControllerFixture, unittest.TestCase):
    make_supervisor = fixture.SupervisedPrintTests.make_supervisor
    intent = fixture.SupervisedPrintTests.intent
    approve = ApprovedReviewRefreshTests.approve
    refresh_raw = ApprovedReviewRefreshTests.refresh_raw
    heartbeat_unknown = ApprovedReviewRefreshTests.heartbeat_unknown
    request = test_controller.HTTPTests.request
    stop = test_controller.HTTPTests.stop

    def setUp(self):
        fixture.SupervisedPrintTests.setUp(self)
        self.cert,self.key=self.root/"cert.pem",self.root/"key.pem"
        config=self.root/"openssl.cnf"
        config.write_text("[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n[dn]\nCN=localhost\n[ext]\nsubjectAltName=DNS:localhost,IP:127.0.0.1\nbasicConstraints=critical,CA:TRUE\n")
        subprocess.run(["openssl","req","-x509","-newkey","rsa:2048","-nodes","-days","1","-config",str(config),
            "-keyout",str(self.key),"-out",str(self.cert)],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,check=True)
        self.token=secrets.token_urlsafe(32)
        self.server=ControllerHTTPServer(("127.0.0.1",0),self.service,self.token,self.cert,self.key,
                                        prepare_existing_print_review=self.supervisor.prepare_existing_print_review)
        self.thread=threading.Thread(target=self.server.serve_forever,kwargs={"poll_interval":0.01},daemon=True)
        self.thread.start();self.addCleanup(self.stop)
        self.context=ssl.create_default_context(cafile=str(self.cert))

    def test_loopback_legacy_creation_keeps_single_review_wrapper(self):
        status,body=self.request("POST","/v1/print-reviews",self.intent(),{"Content-Type":"application/json"})
        self.assertEqual(status,201);self.assertEqual(set(body),{"review"})
        self.assertEqual(body["review"]["schema_version"],1)
        self.assertNotIn("review",body["review"])
        self.assertEqual(body["review"],self.service.get_print_review(body["review"]["review_id"]))
        self.assertEqual([name for name,_ in self.worker.calls],["prepareConnectReview"])

    def test_loopback_approved_refresh_without_grant_is_flat_and_authenticated(self):
        self.approve(owner=False)
        status,body=self.request("POST","/v1/print-reviews",self.refresh_raw(),{"Content-Type":"application/json"})
        self.assertEqual(status,201);self.assertEqual(set(body),{"review","supervised_print","readiness_blocker"})
        self.assertEqual(body["review"],self.review);self.assertNotIn("review",body["review"])
        self.assertIsNone(body["supervised_print"])
        self.assertEqual(body["readiness_blocker"],"owner_supervised_readiness_unavailable")
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM print_reviews").fetchone()[0],1)
        self.assertEqual([name for name,_ in self.worker.calls],["prepareConnectReview"])
        before=len(self.worker.calls)
        self.assertEqual(self.request("POST","/v1/print-reviews",self.refresh_raw(),{"Content-Type":"application/json"},token=False)[0],401)
        status,body=self.request("POST","/v1/print-reviews",self.refresh_raw(client_instance_id=str(uuid.uuid4())),{"Content-Type":"application/json"})
        self.assertEqual(status,409);self.assertEqual(body["error"]["code"],"supervised_client_unenrolled")
        self.assertEqual(len(self.worker.calls),before)
        self.assertFalse(self.request("GET","/v1/status")[1]["capabilities"]["print"])

    def test_loopback_approved_refresh_returns_direct_fresh_gate_without_dispatch(self):
        self.approve();self.clock.tick(20);self.heartbeat_unknown()
        status,body=self.request("POST","/v1/print-reviews",self.refresh_raw(),{"Content-Type":"application/json"})
        self.assertEqual(status,201);self.assertEqual(set(body),{"review","supervised_print","readiness_blocker"})
        self.assertEqual(body["review"],self.review);self.assertIsNone(body["readiness_blocker"])
        gate=body["supervised_print"]
        self.assertEqual(gate["print_review"],self.auth["print_review"])
        self.assertEqual(gate["observed_at"],utc(self.clock.wall_time))
        self.assertNotEqual(gate["observed_at"],body["review"]["observation"]["observed_at"])
        self.assertEqual(gate,self.request("GET","/v1/status")[1]["supervised_print"])
        self.assertEqual([name for name,_ in self.worker.calls],["prepareConnectReview"])
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM jobs").fetchone()[0],1)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM print_reviews").fetchone()[0],1)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM job_supervised_print").fetchone()[0],0)


if __name__=='__main__':unittest.main()
