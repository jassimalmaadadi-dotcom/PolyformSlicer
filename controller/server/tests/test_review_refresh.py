"""Only synthetic trusted bounded-review refresh suppression; no live UI."""
import copy
import unittest
from unittest import mock

from controller.server.service import KINDS
import test_controller
import test_supervised_print as fixture


class ReviewRefreshTests(test_controller.ControllerFixture, unittest.TestCase):
    setUp = fixture.SupervisedPrintTests.setUp
    make_supervisor = fixture.SupervisedPrintTests.make_supervisor
    intent = fixture.SupervisedPrintTests.intent

    def test_review_only_refresh_retains_original_ttl_without_owner_grant_or_physical_readiness(self):
        self.worker.before_review_return=lambda:self.clock.tick(6)
        review=self.supervisor.prepare_existing_print_review(self.intent())
        context=copy.deepcopy(self.service.print_review_context);worker=copy.deepcopy(self.service.worker)
        held=copy.deepcopy(self.supervisor.connect_review_observation)
        self.clock.tick(2)
        with mock.patch.object(self.supervisor,"_request",side_effect=AssertionError("No About/capability read during the original review window")):
            result=self.supervisor.refresh();self.supervisor.refresh()
        self.assertEqual(result["category"],"connect_review_observation_retained")
        self.assertFalse(result["observation_renewed"]);self.assertFalse(result["physical_readiness_published"])
        self.assertEqual(self.service.print_review_context,context);self.assertEqual(self.service.worker,worker)
        self.assertEqual(self.supervisor.connect_review_observation,held)
        self.assertEqual(self.service.get_print_review(review["review_id"]),review)
        status=self.service.status();self.assertNotIn("supervised_print",status)
        self.assertTrue(status["capabilities"]["refresh_status"])
        self.assertTrue(status["capabilities"]["prepare_print"])
        self.assertFalse(any(status["capabilities"][k] for k in KINDS if k not in ("refresh_status","prepare_print")))
        self.assertEqual(status["printer"]["observed_at"],review["observation"]["observed_at"])
        self.assertEqual(status["printer"]["state"],"unknown");self.assertIsNone(status["printer"]["cloud_connected"])
        self.assertIn("physical_hardware_acceptance_pending",review["blockers"])
        # At original observed+15, even wall rollback cannot renew this hold.
        self.clock.tick(7);self.clock.wall_time-=7
        with mock.patch.object(self.supervisor,"_request",return_value={"ok":False,"result":{}}) as request:
            self.supervisor.refresh()
        request.assert_called_once_with("capabilities")
        self.assertIsNone(self.supervisor.connect_review_observation)

    def test_absent_review_qualification_keeps_original_about_refresh_behavior(self):
        self.supervisor.prepare_existing_print_review(self.intent())
        self.supervisor.review_observation_qualified=False;self.worker.calls.clear()
        self.supervisor.refresh()
        self.assertEqual([name for name,_ in self.worker.calls],["capabilities","inspectConnectAbout"])
        self.assertIsNone(self.supervisor.connect_review_observation)
        self.assertFalse(self.service.status()["capabilities"]["print"])

    def test_expired_changed_context_or_process_never_preserves_an_observation(self):
        review=self.supervisor.prepare_existing_print_review(self.intent())
        context=copy.deepcopy(self.service.print_review_context);worker=copy.deepcopy(self.service.worker)
        held=copy.deepcopy(self.supervisor.connect_review_observation);process=self.supervisor.connect_process
        for case in ("wall_expired","context_changed","process_changed","context_absent","worker_changed"):
            with self.subTest(case=case):
                self.service.print_review_context=copy.deepcopy(context);self.service.worker=copy.deepcopy(worker)
                self.supervisor.connect_review_observation=copy.deepcopy(held);self.supervisor.connect_process=process
                wall=self.clock.wall_time
                if case=="wall_expired":self.clock.wall_time+=15
                elif case=="context_changed":self.service.print_review_context["value"]["options"]["bed_leveling"]="on"
                elif case=="process_changed":self.supervisor.connect_process=(process[0]+1,process[1])
                elif case=="context_absent":self.service.clear_print_review_context()
                else:self.service.worker["id"]="different-synthetic-worker"
                with mock.patch.object(self.supervisor,"_request",return_value={"ok":False,"result":{}}) as request:
                    self.supervisor.refresh()
                request.assert_called_once_with("capabilities")
                self.assertIsNone(self.supervisor.connect_review_observation)
                self.assertFalse(self.service.status()["capabilities"]["print"])
                self.clock.wall_time=wall
        self.assertEqual(self.service.get_print_review(review["review_id"]),review)
