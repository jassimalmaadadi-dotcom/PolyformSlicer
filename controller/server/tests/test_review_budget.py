"""Short synthetic subprocess/lock fixtures for the fixed metadata-only budget."""
import hashlib
import threading
import time
import unittest
from unittest import mock

from controller.server.service import ControllerError
from controller.server.supervisor import SupervisorError, WorkerProcess
import controller.server.supervisor as module
import test_supervisor as process_fixture
import test_supervised_print as review_fixture
import test_controller


class ReviewProcessBudgetTests(unittest.TestCase):
    setUp = process_fixture.ProcessTests.setUp
    process = process_fixture.ProcessTests.process

    def connect(self, body, *, timeout=0.1, supervised=False):
        original=self.process(body,timeout=timeout)
        artifacts=self.root/"artifacts";stages=self.root/"stages"
        if not artifacts.exists():artifacts.mkdir(mode=0o700);stages.mkdir(mode=0o700)
        return WorkerProcess(original.executable,original.application,original.expected_sha,timeout=timeout,
            adapter="connect",artifact_root=artifacts,stage_root=stages,supervised_send=supervised)

    def test_only_exact_metadata_command_survives_default_budget_and_json_has_no_budget(self):
        body="time.sleep(0.3); print(json.dumps(dict(version=1,requestId=r['requestId'],ok=True,state='succeeded',result=dict(received=r))))"
        process=self.connect(body,supervised=True)
        self.assertEqual(module.CONNECT_REVIEW_TIMEOUT,30)
        reply=process.request("prepareConnectReview")
        self.assertEqual(set(reply["result"]["received"]),{"version","requestId","command"})
        for command in ("capabilities","sendConnectReview"):
            with self.subTest(command=command):
                with self.assertRaises(SupervisorError) as caught:
                    process.request(command,fields={"timeout":30,"budget":30})
                self.assertEqual(str(caught.exception),"worker_timeout")
                self.assertTrue(process.lock.acquire(blocking=False));process.lock.release()
        with self.assertRaises(SupervisorError):process.request("arbitraryCommand")
        studio=self.process(body,timeout=0.1)
        with self.assertRaises(SupervisorError):studio.request("prepareConnectReview")
        # Constructor default remains15; metadata policy did not change it.
        default=WorkerProcess(process.executable,process.application,process.expected_sha,adapter="connect")
        self.assertEqual(default.timeout,15)

    def test_metadata_cancellation_terminates_synthetic_process_and_releases_lock(self):
        process=self.connect("time.sleep(10)")
        event=threading.Event();timer=threading.Timer(0.05,event.set)
        processes=[];real_popen=module.subprocess.Popen
        def launch(*args,**kwargs):
            child=real_popen(*args,**kwargs);processes.append(child);return child
        timer.start();self.addCleanup(timer.cancel);start=time.monotonic()
        with mock.patch.object(module.subprocess,"Popen",side_effect=launch):
            with self.assertRaises(SupervisorError) as caught:process.request("prepareConnectReview",cancel=event)
        self.assertEqual(str(caught.exception),"worker_cancelled")
        self.assertLess(time.monotonic()-start,1)
        self.assertTrue(processes);self.assertTrue(all(p.poll() is not None for p in processes))
        self.assertTrue(process.lock.acquire(blocking=False));process.lock.release()


class ReviewOperationLockTests(test_controller.ControllerFixture,unittest.TestCase):
    setUp = review_fixture.SupervisedPrintTests.setUp
    make_supervisor = review_fixture.SupervisedPrintTests.make_supervisor
    intent = review_fixture.SupervisedPrintTests.intent

    def start_review(self):
        done=threading.Event();result=[];errors=[]
        def run():
            try:result.append(self.supervisor.prepare_existing_print_review(self.intent()))
            except BaseException as e:errors.append(e)
            finally:done.set()
        thread=threading.Thread(target=run);thread.start()
        self.addCleanup(lambda:thread.join(1))
        return thread,done,result,errors

    def test_metadata_waits_briefly_for_background_lock_then_runs_exactly_once(self):
        self.assertEqual(module.CONNECT_REVIEW_LOCK_WAIT,5)
        self.supervisor.operation_lock.acquire()
        try:
            thread,done,result,errors=self.start_review()
            self.assertFalse(done.wait(0.06));self.assertEqual(self.worker.calls,[])
        finally:self.supervisor.operation_lock.release()
        self.assertTrue(done.wait(1));thread.join(1)
        self.assertEqual(errors,[]);self.assertEqual(len(result),1)
        self.assertEqual([c[0] for c in self.worker.calls],["prepareConnectReview"])
        self.assertFalse(self.service.status()["capabilities"]["print"])

    def test_metadata_lock_timeout_is_bounded_with_no_worker_input_or_lock_leak(self):
        self.supervisor.operation_lock.acquire()
        start=time.monotonic()
        try:
            with mock.patch.object(module,"CONNECT_REVIEW_LOCK_WAIT",0.08):
                thread,done,result,errors=self.start_review()
                self.assertTrue(done.wait(1));thread.join(1)
        finally:self.supervisor.operation_lock.release()
        self.assertLess(time.monotonic()-start,0.6);self.assertEqual(result,[])
        self.assertEqual(len(errors),1);self.assertIsInstance(errors[0],ControllerError)
        self.assertEqual(errors[0].code,"print_review_worker_busy");self.assertEqual(self.worker.calls,[])
        # A fresh later metadata call succeeds; no hidden worker replay happened.
        self.supervisor.prepare_existing_print_review(self.intent())
        self.assertEqual([c[0] for c in self.worker.calls],["prepareConnectReview"])

    def test_cancelled_lock_wait_aborts_without_worker_input_then_lock_is_reusable(self):
        self.supervisor.cancel=threading.Event();self.supervisor.operation_lock.acquire()
        try:
            thread,done,result,errors=self.start_review();self.assertFalse(done.wait(0.03))
            self.supervisor.cancel.set();self.assertTrue(done.wait(0.5));thread.join(1)
        finally:self.supervisor.operation_lock.release()
        self.assertEqual(result,[]);self.assertEqual(len(errors),1)
        self.assertEqual(errors[0].code,"print_review_cancelled");self.assertEqual(self.worker.calls,[])
        self.supervisor.cancel.clear();self.supervisor.prepare_existing_print_review(self.intent())
        self.assertEqual([c[0] for c in self.worker.calls],["prepareConnectReview"])

    def test_review_preempts_only_optional_background_observation_then_runs_once(self):
        entered = threading.Event(); interrupted = threading.Event(); background_errors = []
        original = self.worker.request
        def request(command, **args):
            if command == "capabilities":
                entered.set()
                limit = time.monotonic() + 2
                while not args["cancel"].is_set() and time.monotonic() < limit:
                    time.sleep(0.005)
                if args["cancel"].is_set():
                    interrupted.set()
                    raise SupervisorError("worker_cancelled")
                raise AssertionError("Review did not interrupt optional observation")
            return original(command, **args)
        self.worker.request = request
        def refresh():
            try: self.supervisor.refresh()
            except BaseException as error: background_errors.append(error)
        thread = threading.Thread(target=refresh); thread.start()
        self.addCleanup(lambda: thread.join(2))
        self.assertTrue(entered.wait(1))
        review_thread, done, result, errors = self.start_review()
        self.assertTrue(done.wait(2)); review_thread.join(1); thread.join(1)
        self.assertTrue(interrupted.is_set()); self.assertEqual(background_errors, [])
        self.assertEqual(errors, []); self.assertEqual(len(result), 1)
        self.assertEqual([c[0] for c in self.worker.calls], ["prepareConnectReview"])
        self.assertFalse(self.supervisor.review_waiting.is_set())
        self.assertFalse(self.service.status()["capabilities"]["print"])

    def test_review_waiting_never_substitutes_cancellation_for_dispatch_or_foreground(self):
        shutdown = threading.Event(); self.supervisor.cancel = shutdown
        captured = []
        self.worker.request = lambda command, **args: captured.append((command, args["cancel"]))
        self.supervisor.review_waiting.set()
        self.supervisor.observation_thread.active = True
        for command in ("stagePackage", "sendConnectReview", "prepareConnectReview", "setChamberLight"):
            self.supervisor._request(command)
        self.supervisor.observation_thread.active = False
        self.supervisor._request("inspectConnectSelectedDevice")
        self.assertEqual(len(captured), 5)
        self.assertTrue(all(event is shutdown and not event.is_set() for _, event in captured))

    def test_review_preempts_navigation_recovery_and_releases_reservation(self):
        entered = threading.Event(); original = self.worker.request
        self.supervisor.device_recovery_qualified = True
        self.supervisor._refresh_primary = lambda: self.supervisor.unavailable("connect_inspection_failed")
        def request(command, **args):
            if command == "recoverConnectSelectedDevice":
                self.assertTrue(self.service.device_recovery_in_progress); entered.set()
                limit = time.monotonic() + 2
                while not args["cancel"].is_set() and time.monotonic() < limit: time.sleep(0.005)
                self.assertTrue(args["cancel"].is_set())
                raise SupervisorError("worker_cancelled")
            self.assertFalse(self.service.device_recovery_in_progress)
            return original(command, **args)
        self.worker.request = request
        background = threading.Thread(target=self.supervisor.refresh); background.start()
        self.addCleanup(lambda: background.join(2)); self.assertTrue(entered.wait(1))
        thread, done, result, errors = self.start_review()
        self.assertTrue(done.wait(2)); thread.join(1); background.join(1)
        self.assertEqual(errors, []); self.assertEqual(len(result), 1)
        self.assertFalse(self.service.device_recovery_in_progress)
        self.assertEqual([c[0] for c in self.worker.calls], ["prepareConnectReview"])

    def test_background_lamp_cancellation_is_immediate_and_control_remains_unchanged(self):
        entered = threading.Event(); cancelled = threading.Event(); shutdown = threading.Event()
        self.supervisor.cancel = shutdown
        def request(command, **args):
            if command == "setChamberLight":
                self.assertIs(args["cancel"], shutdown); return
            entered.set(); limit = time.monotonic() + 2
            while not args["cancel"].is_set() and time.monotonic() < limit: time.sleep(0.005)
            if args["cancel"].is_set(): cancelled.set()
        self.supervisor.lamp_process = mock.Mock(request=request)
        self.supervisor._refresh_primary = lambda: None
        self.supervisor._refresh_chamber_light = lambda **_: self.supervisor._lamp_request(
            "inspectChamberLight", background_observation=True)
        background = threading.Thread(target=self.supervisor.refresh); background.start()
        self.addCleanup(lambda: background.join(2)); self.assertTrue(entered.wait(1))
        thread, done, result, errors = self.start_review()
        self.assertTrue(done.wait(2)); thread.join(1); background.join(1)
        self.assertTrue(cancelled.is_set()); self.assertEqual(errors, []); self.assertEqual(len(result), 1)
        self.supervisor.review_waiting.set()
        self.supervisor._lamp_request("setChamberLight", background_observation=True)

    def test_one_waiter_timing_out_does_not_clear_another_waiter(self):
        results = []; first = threading.Event(); second = threading.Event()
        def acquire(done):
            acquired = self.supervisor._acquire_review_lock(); results.append(acquired)
            if acquired: self.supervisor.operation_lock.release()
            done.set()
        self.supervisor.operation_lock.acquire()
        try:
            with mock.patch.object(module, "CONNECT_REVIEW_LOCK_WAIT", 0.15):
                a = threading.Thread(target=acquire, args=(first,)); a.start()
                self.assertTrue(self.supervisor.review_waiting.wait(1))
                time.sleep(0.08)
                b = threading.Thread(target=acquire, args=(second,)); b.start()
                self.assertTrue(first.wait(1)); self.assertFalse(second.is_set())
                self.assertTrue(self.supervisor.review_waiting.is_set())
        finally: self.supervisor.operation_lock.release()
        self.assertTrue(second.wait(1)); a.join(1); b.join(1)
        self.assertEqual(results, [False, True]); self.assertFalse(self.supervisor.review_waiting.is_set())
