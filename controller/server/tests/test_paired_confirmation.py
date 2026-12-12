"""Synthetic end-to-end permission/admission tests; no helper or live service."""
import copy
import json
import unittest
import uuid

import test_controller
from test_guarded_dispatch import GuardedFixture
from controller.server import paired_confirmation, print_dispatch
from controller.server.service import ControllerService, utc
from controller.server.supervisor import WorkerSupervisor


class PairedConfirmationTests(GuardedFixture, test_controller.ControllerFixture, unittest.TestCase):
    def setUp(self):
        super().setUp()
        self.supervisor.paired_print_confirmation = True
        self.service.paired_print_confirmation = True
        self.owner_path.unlink()
        self.supervisor.supervised_print_authorization_file = None
        self.request_id = str(uuid.uuid4())
        self.consent = {"schema_version":2,"source":paired_confirmation.SOURCE,
            **{k:self.auth[k] for k in ("readiness_id","client_instance_id","controller_id","session_id","printer_id","stage_request_id","print_review")},
            "intended_request_id":self.request_id,"user_confirmed":True,
            "confirmed_at":utc(self.clock.wall_time),"expires_at":utc(self.clock.wall_time+30)}

    def confirmed_raw(self, **changes):
        return self.authorization_raw(confirmation={**self.consent,**changes})

    def confirm(self, **changes):
        self.response = self.supervisor.confirm_existing_print_review(self.confirmed_raw(**changes))
        self.authorization = self.response["dispatch_authorization"]
        return self.response

    def submit_confirmed(self):
        self.print_raw = self.raw(id=self.request_id)
        self.job,_ = self.service.submit(self.print_raw)
        return self.job

    def test_native_confirmation_needs_no_grant_file_or_helper_and_claims_no_hardware_proof(self):
        response = self.confirm()
        self.assertEqual(response["dispatch_authorization"]["source"],paired_confirmation.DISPATCH_SOURCE)
        self.assertEqual(self.authorization["schema_version"],2)
        self.assertEqual(self.authorization["intended_request_id"],self.request_id)
        self.assertNotIn("observed_at",self.authorization)
        self.assertNotIn("human_readiness_confirmed",self.consent)
        self.assertNotIn("cloud_handy_ready_confirmed",self.consent)
        self.assertEqual(self.worker.calls,[])
        self.assertFalse(self.owner_path.exists())
        self.assertFalse(self.service.status()["capabilities"]["print"])
        self.assertEqual(self.submit_confirmed()["state"],"accepted")

    def test_recreated_legacy_file_cannot_grant_permission_in_paired_only_configuration(self):
        self.owner_path.write_text(json.dumps(self.auth)); self.owner_path.chmod(0o600)
        self.assertFalse(self.supervisor._load_supervised_authorization())
        response = self.supervisor.authorize_existing_print_review(self.authorization_raw())
        self.assertIsNone(response.get("dispatch_authorization"))
        self.assertEqual(self.service.dispatch_authorizations, {})
        self.assertEqual(self.worker.calls, [])
        self.assertFalse(self.service.status()["capabilities"]["print"])
        self.confirm()
        self.assertEqual(self.submit_confirmed()["state"], "accepted")
        self.assertEqual(self.worker.calls, [])

    def test_lost_reply_returns_exact_same_permission_with_original_deadlines(self):
        first = copy.deepcopy(self.confirm())
        self.clock.tick(3);self.heartbeat()
        self.assertEqual(self.confirm(),first)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM paired_print_confirmations").fetchone()[0],1)
        self.clock.tick(13);self.heartbeat()
        self.assertCode("dispatch_authorization_expired",self.confirm)

    def test_different_job_id_cannot_spend_this_permission(self):
        self.confirm()
        self.assertCode("print_confirmation_binding_mismatch",lambda:self.service.submit(self.raw()))
        self.assertEqual(self.submit_confirmed()["id"],self.request_id)
        again,created = self.service.submit(self.print_raw)
        self.assertFalse(created);self.assertEqual(again["id"],self.request_id)

    def test_wrong_or_malformed_context_never_creates_a_permission(self):
        for mutation,code in [({"client_instance_id":str(uuid.uuid4())},"print_confirmation_binding_mismatch"),
                              ({"session_id":str(uuid.uuid4())},"print_confirmation_binding_mismatch"),
                              ({"controller_id":str(uuid.uuid4())},"print_confirmation_binding_mismatch"),
                              ({"stage_request_id":str(uuid.uuid4())},"print_confirmation_binding_mismatch"),
                              ({"printer_id":"other"},"print_confirmation_binding_mismatch"),
                              ({"user_confirmed":False},"invalid_print_confirmation"),
                              ({"schema_version":True},"invalid_print_confirmation"),
                              ({"expires_at":utc(self.clock.wall_time+31)},"invalid_print_confirmation"),
                              ({"confirmed_at":utc(self.clock.wall_time+10)},"print_confirmation_expired"),
                              ({"human_readiness_confirmed":True},"invalid_print_confirmation")]:
            with self.subTest(mutation=mutation): self.assertCode(code,lambda:self.confirm(**mutation))
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM paired_print_confirmations").fetchone()[0],0)
        self.assertEqual(self.worker.calls,[])

    def test_no_different_consent_or_second_permission_for_same_review(self):
        self.confirm()
        self.assertCode("print_confirmation_changed",lambda:self.confirm(intended_request_id=str(uuid.uuid4())))
        self.assertCode("print_confirmation_consumed",lambda:self.confirm(readiness_id=str(uuid.uuid4()),intended_request_id=str(uuid.uuid4())))

    def test_restart_quarantines_accepted_exact_job_without_replay_or_new_permission(self):
        self.confirm();self.submit_confirmed()
        session = self.service.session_id
        self.service.close()
        self.service = ControllerService(self.root/"state",self.controller_id,clock=lambda:self.clock.monotonic,wall=lambda:self.clock.wall_time)
        self.assertNotEqual(self.service.session_id,session)
        recovered = self.service.get_job(self.request_id)
        self.assertEqual(recovered["state"],"failed")
        self.assertEqual(recovered["result"]["evidence"],"server_dispatch_not_started")
        self.assertFalse(self.service.paired_print_confirmation)
        self.assertEqual(self.service.dispatch_authorizations,{})
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM paired_print_confirmations").fetchone()[0],1)

    def test_dispatched_restart_is_uncertain_and_cannot_be_claimed_again(self):
        self.confirm();self.submit_confirmed();self.dispatch()
        self.service.close()
        self.service = ControllerService(self.root/"state",self.controller_id,clock=lambda:self.clock.monotonic,wall=lambda:self.clock.wall_time)
        self.assertEqual(self.service.get_job(self.request_id)["state"],"uncertain")
        self.assertIsNone(self.service.claim_next(self.supervisor.worker_id))

    def test_clock_rollback_revocation_and_expiry_refuse_admission(self):
        self.confirm()
        self.clock.wall_time -= 6
        self.assertCode("dispatch_authorization_expired",self.submit_confirmed)
        self.clock.wall_time += 6
        self.service.paired_print_confirmation = False
        self.assertCode("print_confirmation_binding_mismatch",self.submit_confirmed)

    def test_private_legacy_file_reader_never_accepts_native_confirmation(self):
        self.owner_path.write_text(json.dumps(self.consent));self.owner_path.chmod(0o600)
        with self.assertRaises(ValueError): print_dispatch.read_authorization(self.owner_path)

    def test_configuration_can_enable_scoped_confirmation_without_owner_file(self):
        supervisor = WorkerSupervisor(self.service,self.worker,printer_id="synthetic-printer",printer_label="Synthetic H2C",
            qualified_commands=("refresh_status","prepare_print"),adapter="connect",expected_printer_serial=self.supervisor.expected_printer_serial,
            review_observation_qualified=True,enrolled_app_instance_id=self.app_id,
            supervised_dispatch_authorize=True,paired_print_confirmation=True)
        self.assertTrue(supervisor.paired_print_confirmation)
        self.assertFalse(self.service.status()["capabilities"]["print"])
