"""Synthetic navigation only; no official app/network/physical commands."""
import copy
import json
import unittest
import uuid
from controller.server.supervisor import WorkerSupervisor, SupervisorError
from controller.server.service import ControllerError
import test_controller
from test_connect_selected_device import SelectedWorker
from test_connect_preparation import SYNTHETIC_SERIAL


class RecoveryWorker(SelectedWorker):
    def __init__(self, fixture):
        super().__init__(fixture)
        self.selection_ok = False
        self.identity_changes = {"targetIdentityVerified": False}
        self.recovery_ok = True
        self.recovery_payload_changes = {}
    def request(self, command, **args):
        if command == "inspectConnectAbout":
            self.calls.append((command,args))
            return {'version':1,'requestId':str(uuid.uuid4()),'ok':False,'state':'failed','error':'dialogNotRecognized'}
        if command != "recoverConnectSelectedDevice":
            return super().request(command, **args)
        self.calls.append((command, args))
        self.fixture.assertEqual(args['fields'], {'expectedPrinterSerial': SYNTHETIC_SERIAL,
                                                'expectedPrinterLabel': 'Synthetic H2C'})
        payload = self.payload(); payload.update(copy.deepcopy(self.recovery_payload_changes))
        return {'version': 1, 'requestId': str(uuid.uuid4()), 'ok': self.recovery_ok,
                'state': 'succeeded' if self.recovery_ok else 'failed',
                'result': payload, **({} if self.recovery_ok else {'error': 'dialogNotRecognized'})}


class RecoveryTests(test_controller.ControllerFixture, unittest.TestCase):
    def setUp(self):
        super().setUp()
        self.worker = RecoveryWorker(self)
        self.supervisor = self.make(True)
    def make(self, qualified):
        return WorkerSupervisor(self.service, self.worker, printer_id='synthetic-printer', printer_label='Synthetic H2C',
            qualified_commands=('refresh_status',), adapter='connect', expected_printer_serial=SYNTHETIC_SERIAL,
            device_recovery_qualified=qualified)
    def recovery_calls(self):
        return [c for c, _ in self.worker.calls if c == 'recoverConnectSelectedDevice']
    def test_opt_in_recovers_selected_identity_with_no_physical_capability(self):
        result = self.supervisor.refresh()
        self.assertEqual(result['category'], 'connect_selected_device_observed')
        self.assertEqual(len(self.recovery_calls()), 1)
        report = self.service.status()
        self.assertIsNone(report['printer']['cloud_connected'])
        self.assertFalse(any(v for k,v in report['capabilities'].items() if k != 'refresh_status'))
    def test_default_disabled_and_healthy_observation_does_not_navigate(self):
        self.make(False).refresh(); self.assertFalse(self.recovery_calls())
        self.worker.selection_ok = True; self.supervisor.refresh()
        self.assertFalse(self.recovery_calls())
    def test_unknown_result_backs_off_and_success_resets(self):
        self.worker.recovery_ok = False
        self.supervisor.refresh(); self.assertEqual(len(self.recovery_calls()), 1)
        self.clock.tick(9); self.supervisor.refresh(); self.assertEqual(len(self.recovery_calls()), 1)
        self.clock.tick(1); self.supervisor.refresh(); self.assertEqual(len(self.recovery_calls()), 2)
        self.clock.tick(19); self.supervisor.refresh(); self.assertEqual(len(self.recovery_calls()), 2)
        self.clock.tick(1); self.worker.recovery_ok=True; self.supervisor.refresh()
        self.assertEqual(len(self.recovery_calls()), 3); self.assertEqual(self.supervisor.recovery_attempts, 0)
    def test_malformed_recovery_cannot_publish_target_or_enable_commands(self):
        for changes in [{'physicalCapabilities': True}, {'printerCommandsExecuted': 1}, {'mutationsEnabled': True},
                        {'selectedDevice': {**self.worker.payload()['selectedDevice'], 'serialSHA256':'0'*64}}]:
            with self.subTest(changes=changes):
                self.clock.tick(121); self.worker.recovery_payload_changes=changes
                self.supervisor.refresh()
                self.assertIsNone(self.service.status()['printer'])
                self.assertFalse(any(self.service.status()['capabilities'].values()))
    def test_queued_work_prevents_recovery_and_unknown_history_is_unchanged(self):
        self.ready(); job,_=self.service.submit(self.body('home'))
        self.supervisor._recover_connect_device(); self.assertFalse(self.recovery_calls())
        self.ready()
        claim=self.service.claim_next('synthetic-worker')
        self.service.mark_running(job['id'],claim['claim_token'])
        self.supervisor._recover_connect_device(); self.assertFalse(self.recovery_calls())
        self.service.complete(job['id'],claim['claim_token'],'uncertain',error='outcome_unknown')
        before=self.service.get_job(job['id'])
        self.supervisor.refresh()
        self.assertEqual(len(self.recovery_calls()),1)
        self.assertEqual(self.service.get_job(job['id']),before)
    def test_review_authority_and_task_adapter_block_navigation(self):
        for name,value in [('print_review_context',{}),('dispatch_authorizations',{'x':{}}),
                           ('supervised_authorizations',{'x':{}}),('reconcile_claim',{}),('reconcile_pending',{})]:
            with self.subTest(name=name):
                previous=getattr(self.service,name); setattr(self.service,name,value)
                self.assertIsNone(self.supervisor._recover_connect_device())
                self.assertFalse(self.recovery_calls()); setattr(self.service,name,previous)
    def test_expired_authorizations_do_not_disable_monitoring_or_change_records(self):
        self.service.dispatch_authorizations={'old-dispatch': {'immutable':'history'}}
        self.service.supervised_authorizations={'old-owner': {'immutable':'history'}}
        self.service.dispatch_deadlines={'old-dispatch': self.clock.monotonic-1}
        self.service.supervised_deadlines={'old-owner': self.clock.monotonic-1}
        before=copy.deepcopy((self.service.dispatch_authorizations,self.service.supervised_authorizations))
        self.supervisor.refresh()
        self.assertEqual(len(self.recovery_calls()),1)
        self.assertEqual(before,(self.service.dispatch_authorizations,self.service.supervised_authorizations))
    def test_navigation_reservation_rejects_unknown_job_and_always_releases(self):
        original=self.worker.request
        def during(command, **args):
            if command == 'recoverConnectSelectedDevice':
                self.assertTrue(self.service.device_recovery_in_progress)
                with self.assertRaises(ControllerError) as caught:
                    self.service.request_reconciliation(str(uuid.uuid4()),json.dumps({
                        'controller_id':self.controller_id,'session_id':self.service.session_id,
                        'printer_id':'synthetic-printer'}).encode())
                self.assertEqual(caught.exception.code,'job_not_found')
                raise SupervisorError('worker_timeout')
            return original(command,**args)
        self.worker.request=during
        self.supervisor.refresh()
        self.assertFalse(self.service.device_recovery_in_progress)
        self.assertIsNone(self.service.reconcile_pending)
    def test_pending_at_refresh_entry_cannot_be_masked_by_failed_observation(self):
        self.ready(); self.service.submit(self.body('home'))
        self.supervisor.refresh()
        self.assertFalse(self.recovery_calls())

    def test_bad_qualification_rejected(self):
        for value in [1, 'true', None]:
            with self.assertRaises(SupervisorError): self.make(value)

if __name__ == '__main__': unittest.main()
