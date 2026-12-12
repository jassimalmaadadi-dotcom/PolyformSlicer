"""Internal failed metadata-review tracing with synthetic helpers only."""
from contextlib import redirect_stderr
import copy
import io
import json
import threading
import unittest
import uuid
from unittest import mock

from controller.server.service import ControllerError
from controller.server.supervisor import SupervisorError
import test_controller
import test_supervised_print as fixture


class ReviewDiagnosticTests(test_controller.ControllerFixture, unittest.TestCase):
    setUp = fixture.SupervisedPrintTests.setUp
    make_supervisor = fixture.SupervisedPrintTests.make_supervisor
    intent = fixture.SupervisedPrintTests.intent

    def failed(self, code, action=None):
        previous=copy.deepcopy(self.supervisor.last_diagnostic)
        output=io.StringIO()
        with redirect_stderr(output):
            self.assertCode(code,action or (lambda:self.supervisor.prepare_existing_print_review(self.intent())))
        lines=output.getvalue().splitlines()
        self.assertEqual(len(lines),1)
        diagnostic=json.loads(lines[0])
        self.assertEqual(self.supervisor.last_review_diagnostic,diagnostic)
        self.assertEqual(self.supervisor.last_diagnostic,previous)
        self.assertEqual(diagnostic['event'],'failed_metadata_review')
        self.assertGreaterEqual(diagnostic['elapsed_seconds'],0);self.assertLessEqual(diagnostic['elapsed_seconds'],120)
        self.assertFalse(self.service.status()['capabilities']['print'])
        return diagnostic,output.getvalue()

    def reject_helper(self, facts, error='connectInspectionUnqualified'):
        def reject(command, **arguments):
            self.assertEqual(command,'prepareConnectReview');self.worker.calls.append((command,arguments))
            return {'version':1,'requestId':arguments['request_id'],'ok':False,'state':'failed','error':error,'result':facts}
        self.worker.request=reject

    def test_helper_search_and_press_rejections_retain_only_known_stage_scope_and_timing(self):
        for stage,scope in (('publicAboutMenuItemSearch','aboutMenuStencil'),('publicAboutMenuItemPress','aboutMenuPressReadiness')):
            with self.subTest(stage=stage):
                self.reject_helper({'navigationStage':stage,'failureCode':'reviewNavigationUnqualified','scope':scope,
                    'failedCheck':'actionReadiness','navigationClaimRecorded':True,'physicalCapabilities':False,
                    'sequenceElapsedSeconds':12.34,'observationElapsedSeconds':1.25,'enabled':None,'pressAvailable':False})
                diagnostic,_=self.failed('print_review_observation_unqualified')
                self.assertEqual(diagnostic['layer'],'helper_envelope');self.assertTrue(diagnostic['helper_invoked'])
                self.assertEqual(str(uuid.UUID(diagnostic['invocation_id'])),diagnostic['invocation_id'])
                self.assertEqual(diagnostic['helper_facts']['navigationStage'],stage)
                self.assertEqual(diagnostic['helper_facts']['scope'],scope)
                self.assertEqual(diagnostic['helper_facts']['envelopeFailureCode'],'connectInspectionUnqualified')
                self.assertEqual(diagnostic['helper_facts']['sequenceElapsedSeconds'],12.34)
                self.assertEqual(diagnostic['http_status'],409)
                self.assertEqual(diagnostic['rejection_code'],'connect_review_unqualified')

    def test_context_validation_is_distinct_from_helper_request_or_failed_envelope(self):
        self.worker.changes=[(('optionsObservation','bedLeveling'),'on')]
        diagnostic,_=self.failed('print_review_observation_unqualified')
        self.assertEqual(diagnostic['layer'],'context_decode')
        self.assertEqual(diagnostic['rejection_code'],'connect_review_binding_unqualified')
        self.assertTrue(diagnostic['helper_invoked'])
        self.worker.changes=[]
        with mock.patch.object(self.supervisor,'_request',side_effect=SupervisorError('worker_timeout')):
            diagnostic,_=self.failed('print_review_observation_unqualified')
        self.assertEqual(diagnostic['layer'],'helper_request');self.assertTrue(diagnostic['helper_invoked'])
        self.assertEqual(diagnostic['rejection_code'],'worker_timeout');self.assertEqual(diagnostic['helper_facts'],{})

    def test_lock_busy_cancel_and_admission_are_logged_without_helper_or_invocation(self):
        with mock.patch.object(self.supervisor,'_acquire_review_lock',return_value=False):
            diagnostic,_=self.failed('print_review_worker_busy')
        self.assertEqual(diagnostic['layer'],'lock');self.assertFalse(diagnostic['helper_invoked'])
        self.assertIsNone(diagnostic['invocation_id'])
        self.supervisor.cancel=threading.Event();self.supervisor.cancel.set()
        diagnostic,_=self.failed('print_review_cancelled')
        self.assertEqual(diagnostic['layer'],'lock');self.assertEqual(diagnostic['http_code'],'print_review_cancelled')
        self.supervisor.cancel.clear()
        diagnostic,_=self.failed('invalid_print_review',lambda:self.supervisor.prepare_existing_print_review(b'{}'))
        self.assertEqual(diagnostic['layer'],'admission');self.assertFalse(diagnostic['helper_invoked'])
        self.assertEqual(diagnostic['http_status'],400);self.assertIsNone(diagnostic['invocation_id'])
        self.assertEqual(self.worker.calls,[])

    def test_final_binding_and_publication_rejections_keep_existing_http_categories(self):
        self.worker.before_review_return=lambda:self.service.db.execute("UPDATE jobs SET state='uncertain' WHERE id=?",(self.stage['id'],))
        diagnostic,_=self.failed('prepared_stage_unresolved')
        self.assertEqual(diagnostic['layer'],'final_binding');self.assertEqual(diagnostic['rejection_code'],'prepared_stage_unresolved')
        self.worker.before_review_return=None
        self.service.db.execute("UPDATE jobs SET state='succeeded' WHERE id=?",(self.stage['id'],))
        with mock.patch.object(self.service,'publish_print_review_context',side_effect=ControllerError('invalid_print_review_context')):
            diagnostic,_=self.failed('invalid_print_review_context')
        self.assertEqual(diagnostic['layer'],'publication');self.assertEqual(diagnostic['http_status'],400)
        self.assertEqual(self.service.db.execute('SELECT count(*) FROM print_reviews').fetchone()[0],0)

    def test_sensitive_unknown_and_wrongly_typed_facts_never_enter_trace(self):
        sensitive='SYNTHETIC_PRIVATE_TOKEN_ACCOUNT_SERIAL'
        self.reject_helper({'navigationStage':sensitive,'failureCode':sensitive,'scope':'aboutMenuPressReadiness '+sensitive,
            'failedCheck':'actionReadiness\n'+sensitive,'accountText':sensitive,'serial':sensitive,'label':sensitive,
            'requestBody':self.intent().decode(),'frame':[1,2,3,4],'sequenceElapsedSeconds':True,
            'observationElapsedSeconds':float('inf'),'enabled':sensitive,'childCount':True,
            'navigationClaimRecorded':sensitive,'physicalCapabilities':sensitive},error=sensitive)
        diagnostic,output=self.failed('print_review_observation_unqualified')
        self.assertEqual(diagnostic['helper_facts'],{})
        for forbidden in (sensitive,'Synthetic H2C','SYNTHETIC123456','accountText','requestBody','frame',self.stage['id'],self.artifact['artifact_id']):
            self.assertNotIn(forbidden,output)
        with mock.patch.object(self.supervisor,'_request',side_effect=SupervisorError(sensitive)):
            diagnostic,output=self.failed('print_review_observation_unqualified')
        self.assertNotIn(sensitive,output);self.assertEqual(diagnostic['rejection_code'],'print_review_observation_unqualified')

    def test_out_of_range_nan_and_huge_numeric_facts_do_not_hide_the_rejection(self):
        for value in (-1,121,float('nan'),float('inf'),10**1000,True):
            with self.subTest(type=type(value).__name__):
                self.reject_helper({'navigationStage':'publicAboutMenuItemPress','sequenceElapsedSeconds':value,
                    'observationElapsedSeconds':value,'childCount':value})
                diagnostic,_=self.failed('print_review_observation_unqualified')
                self.assertEqual(diagnostic['helper_facts'],{'navigationStage':'publicAboutMenuItemPress','envelopeFailureCode':'connectInspectionUnqualified'})
        self.reject_helper(None,error='accessibilityPermissionRequired')
        diagnostic,_=self.failed('print_review_observation_unqualified')
        self.assertEqual(diagnostic['helper_facts'],{'envelopeFailureCode':'accessibilityPermissionRequired'})

    def test_success_has_no_failure_trace_and_stderr_failure_never_changes_http_rejection(self):
        output=io.StringIO();previous=copy.deepcopy(self.supervisor.last_diagnostic)
        with redirect_stderr(output):review=self.supervisor.prepare_existing_print_review(self.intent())
        self.assertEqual(output.getvalue(),'');self.assertIsNone(self.supervisor.last_review_diagnostic)
        self.assertEqual(self.supervisor.last_diagnostic,previous)
        self.assertEqual(self.service.get_print_review(review['review_id']),review)
        with mock.patch.object(self.supervisor,'_request',side_effect=SupervisorError('worker_timeout')):
            with mock.patch('controller.server.supervisor.print',side_effect=OSError('synthetic-stderr-closed'),create=True):
                self.assertCode('print_review_observation_unqualified',lambda:self.supervisor.prepare_existing_print_review(self.intent()))
        self.assertEqual(self.supervisor.last_review_diagnostic['rejection_code'],'worker_timeout')


if __name__=='__main__':unittest.main()
