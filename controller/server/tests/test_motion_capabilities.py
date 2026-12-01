"""Static capability prewarm through local synthetic subprocesses only."""
import hashlib
import json
import os
from pathlib import Path
import tempfile
import threading
import unittest
from types import SimpleNamespace
from unittest.mock import Mock

from controller.server.supervisor import WorkerProcess, SupervisorError
from controller.server.tests import test_motion_control as fixture
from controller.server.tests import test_motion_startup as startup_fixture


class StaticCapabilitiesTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        self.root=Path(self.temp.name).resolve()
        self.app=self.root/"Synthetic Studio.app"; self.app.mkdir()
        self.q=self.root/"motion.json"; self.q.write_text('{}'); self.q.chmod(0o600)
        self.state=self.root/"motion-state"; self.state.mkdir(mode=0o700)
        self.helper=self.root/"synthetic-helper"; self.calls=self.root/"calls"

    def worker(self, *, bad=False):
        self.helper.write_text("#!/usr/bin/python3\nimport json,sys\n"
            "r=json.loads(sys.stdin.readline())\n"
            +"with open("+repr(str(self.calls))+",'a') as f:f.write(r['command']+'\\n')\n"
            +"value={'motionControlConfigured':"+repr(not bad)+",'mutationsEnabled':False,'supportedCommands':['home','jog']}\n"
            +"print(json.dumps({'version':1,'requestId':r['requestId'],'ok':True,'state':'succeeded','result':value}))\n")
        self.helper.chmod(0o700)
        return WorkerProcess(self.helper,self.app,hashlib.sha256(self.helper.read_bytes()).hexdigest(),
            motion_control=True,motion_qualification_path=self.q,motion_state_root=self.state,
            motion_qualification_sha256=hashlib.sha256(self.q.read_bytes()).hexdigest(),motion_printer_serial="SYNTHETIC12345")

    def commands(self): return self.calls.read_text().splitlines() if self.calls.exists() else []

    def test_startup_query_once_then_reads_never_spawn_or_mutate_cached_flags(self):
        worker=self.worker()
        with self.assertRaisesRegex(SupervisorError,"motion_capabilities_unavailable"): worker.motion_capabilities()
        self.assertEqual(self.commands(),[])
        self.assertTrue(worker.prewarm_motion_capabilities())
        first=worker.motion_capabilities(); first["supportedCommands"].clear()
        self.assertEqual(worker.motion_capabilities()["supportedCommands"],["home","jog"])
        self.assertEqual(self.commands(),["capabilities"])

    def test_failed_or_cancelled_prewarm_keeps_cache_unavailable(self):
        worker=self.worker(bad=True)
        with self.assertRaisesRegex(SupervisorError,"motion_capabilities_unavailable"): worker.prewarm_motion_capabilities()
        with self.assertRaisesRegex(SupervisorError,"motion_capabilities_unavailable"): worker.motion_capabilities()
        self.assertEqual(self.commands(),["capabilities"])
        worker=self.worker(); stop=threading.Event(); stop.set()
        with self.assertRaises(SupervisorError): worker.prewarm_motion_capabilities(cancel=stop)
        with self.assertRaisesRegex(SupervisorError,"motion_capabilities_unavailable"): worker.motion_capabilities()
        self.assertEqual(self.commands(),["capabilities"])

    def test_exact_configuration_changes_reject_cached_flags_and_motion_before_launch(self):
        changes=[("expected_sha","0"*64),("application",self.root/"Other.app"),("motion_printer_serial","OTHER123456"),
                 ("adapter_arguments",["--motion-control","false"]),("stage_arguments",["--stage-root","/wrong"]),
                 ("motion_qualification_sha256","0"*64),("timeout",4),("motion_control",1)]
        for attribute,value in changes:
            with self.subTest(attribute=attribute):
                worker=self.worker(); worker.prewarm_motion_capabilities(); before=len(self.commands())
                setattr(worker,attribute,value)
                with self.assertRaises(SupervisorError): worker.motion_capabilities()
                with self.assertRaises(SupervisorError): worker.request("home")
                self.assertEqual(len(self.commands()),before)

    def test_same_config_with_changed_binary_or_qualification_invalidates_cache(self):
        for changed in ("binary","qualification","permissions"):
            with self.subTest(changed=changed):
                self.q.write_text('{}'); self.q.chmod(0o600)
                worker=self.worker(); worker.prewarm_motion_capabilities(); before=len(self.commands())
                if changed=="binary": self.helper.write_text(self.helper.read_text()+"# changed\n")
                elif changed=="qualification": self.q.write_text('{"changed":true}')
                else:self.q.chmod(0o644)
                with self.assertRaises(SupervisorError): worker.motion_capabilities()
                with self.assertRaises(SupervisorError): worker.request("home")
                self.assertEqual(len(self.commands()),before)


class CachedAdapterTests(unittest.TestCase):
    def setUp(self):
        self.h=fixture.MotionControlTests(methodName="runTest"); self.h.setUp(); self.addCleanup(self.h.doCleanups)

    def static(self):
        return {"motionControlConfigured":True,"mutationsEnabled":False,"supportedCommands":["home","jog"]}

    def test_adapter_uses_static_cache_and_original_context_without_capabilities_subprocess(self):
        self.h.worker.motion_capabilities=Mock(side_effect=self.static)
        claim,bound=self.h.claim(); original=bound.context_json
        # An actually received newer equal report does not renew original consent.
        self.h.advance(1); self.h.receive({"home_flag":7,"gcode_state":"IDLE","upgrade_state":{"dis_state":0}})
        outcome=self.h.execute(claim,bound)
        self.assertEqual(outcome.state,"delivered")
        self.assertEqual([c[0] for c in self.h.worker.calls],["jog"])
        self.assertEqual(self.h.worker.calls[0][2]["motionContext"],json.loads(original))
        self.assertEqual(bound.context_json,original)

    def test_cache_failure_stale_review_or_changed_context_never_launches_motion(self):
        for scenario in ("failed","expired","busy"):
            with self.subTest(scenario=scenario):
                if scenario!="failed":
                    self.h.doCleanups(); self.h=fixture.MotionControlTests(methodName="runTest")
                    self.h.setUp(); self.addCleanup(self.h.doCleanups)
                if scenario=="failed":
                    self.h.worker.motion_capabilities=Mock(side_effect=SupervisorError("motion_capabilities_unavailable"))
                else:self.h.worker.motion_capabilities=Mock(side_effect=self.static)
                claim,bound=self.h.claim()
                if scenario=="expired":
                    self.h.advance(16); self.h.receive({"home_flag":7,"gcode_state":"IDLE","upgrade_state":{"dis_state":0}})
                elif scenario=="busy":self.h.receive({"gcode_state":"RUNNING"})
                outcome=self.h.execute(claim,bound)
                self.assertEqual(outcome.state,"failed"); self.assertFalse(outcome.input_possible)
                self.assertEqual(self.h.worker.calls,[])


class StartupCapabilityTests(unittest.TestCase):
    def setUp(self):
        self.h=startup_fixture.MotionStartupTests(methodName="runTest"); self.h.setUp(); self.addCleanup(self.h.doCleanups)

    def test_prewarm_precedes_first_authenticated_report_delivery_and_no_get_launch(self):
        events=[]
        worker=SimpleNamespace(adapter="studio",motion_control=True,request=Mock(),
            prewarm_motion_capabilities=lambda **k: events.append("capabilities") or True)
        def run(factory,*,cancel):
            events.append("reports"); cancel.set(); return "report_cancelled"
        subscriber=Mock(); subscriber.run_once.side_effect=run
        manager=self.h.manager(self.h.motion_config(),worker_factory=lambda *a,**k:worker,
            subscriber_factory=lambda *a,**k:subscriber)
        self.assertIsNone(manager.runtime.status()); self.assertEqual(events,[])
        manager.start(); manager.thread.join(1)
        self.assertEqual(events,["capabilities","reports"]); worker.request.assert_not_called()

    def test_failed_prewarm_keeps_readonly_reports_but_never_enables_motion(self):
        worker=SimpleNamespace(adapter="studio",motion_control=True,request=Mock(),
            prewarm_motion_capabilities=Mock(side_effect=SupervisorError("fixed_failure")))
        subscriber=Mock(); subscriber.run_once.return_value="report_authentication_rejected"
        manager=self.h.manager(self.h.motion_config(),worker_factory=lambda *a,**k:worker,
            subscriber_factory=lambda *a,**k:subscriber)
        manager.start(); manager.thread.join(1)
        self.assertFalse(manager.runtime.enabled); self.assertIsNone(manager.runtime.get_adapter())
        self.assertEqual(self.h.diagnostics[0]["code"],"motion_capabilities_unavailable")
        worker.request.assert_not_called(); subscriber.run_once.assert_called_once()
