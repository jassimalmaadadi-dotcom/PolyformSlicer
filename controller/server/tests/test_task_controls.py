"""Synthetic active-task transitions, identity changes, lost replies and crashes."""
import copy
import hashlib
import json
import threading
import unittest
import uuid
import test_controller
from controller.server.task_controls import TaskControls, IDENTITY
from controller.server.service import ControllerService, utc


class TaskControlTests(test_controller.ControllerFixture,unittest.TestCase):
    def setUp(self):
        super().setUp()
        self.ready()  # Actual decoder-backed, authenticated supported-model proof.
        self.client=str(uuid.uuid4());self.adapter_session=str(uuid.uuid4());self.calls=[]
        self.observation={"schema_version":1,"printer_id":"synthetic-printer","serial_sha256":self.identity_monitor.serial,
            "adapter_session_id":self.adapter_session,"job_id":"9223372036854775807","task_id":"opaque-task-A",
            "filename":"stage-synthetic.gcode.3mf","observation_id":str(uuid.uuid4()),"state":"RUNNING","observed_at":utc(self.clock.wall_time)}
        self.controls=TaskControls(self.service,client_id=self.client,printer_id="synthetic-printer",
            serial_sha256=self.observation["serial_sha256"],adapter_session_id=self.adapter_session,adapter=self.adapter)
        self.service.task_controls=self.controls;self.controls.publish(self.observation)

    def adapter(self,request):
        self.calls.append(request)
        self.clock.tick(.25)
        value=copy.deepcopy(self.observation);value.update(state={"pause":"PAUSE","resume":"RUNNING","stop":"FAILED"}[request["action"]],
            observation_id=str(uuid.uuid4()),observed_at=utc(self.clock.wall_time))
        return value

    def raw(self,action="pause",**changes):
        return json.dumps({"schema_version":1,"id":str(uuid.uuid4()),"controller_id":self.controller_id,
            "session_id":self.service.session_id,"client_instance_id":self.client,"action":action,
            "task":{k:self.observation[k] for k in IDENTITY},"confirmed_at":utc(self.clock.wall_time),
            "stop_confirmed":action=="stop",**changes}).encode()

    def test_pause_resume_stop_reported_transitions_are_tied_to_same_exact_task(self):
        for index,action in enumerate(("pause","resume","stop")):
            raw=self.raw(action);submitted,created=self.controls.submit(raw)
            self.assertTrue(created);self.assertEqual(submitted["state"],"accepted")
            self.assertEqual(len(self.calls),index)
            done=self.controls.execute_next();self.assertEqual(done["state"],"succeeded")
            same,created=self.controls.submit(raw);self.assertFalse(created);self.assertEqual(done,same)
        self.assertEqual([c["action"] for c in self.calls],["pause","resume","stop"])
        self.assertIsNone(self.controls.execute_next())

    def _pause_observation(self):
        self.clock.tick(.1)
        self.observation.update(state="PAUSE", observation_id=str(uuid.uuid4()), observed_at=utc(self.clock.wall_time))
        self.controls.publish(self.observation)

    def _unqualify(self):
        self.identity_monitor.event({"print":{"command":"push_status","msg":1,"printer_type":"N10","gcode_state":"IDLE"}})
        self.assertIsNotNone(self.service.model_write_block(self.observation["serial_sha256"]))

    def test_unknown_model_resume_never_admits_or_calls_adapter(self):
        self._pause_observation(); self._unqualify()
        self.assertFalse(self.controls.status()["capabilities"]["resume"])
        self.assertCode("printer_identity_unavailable", lambda: self.controls.submit(self.raw("resume")))
        self.assertEqual(self.calls, [])

    def test_resume_revocation_after_acceptance_stops_before_adapter(self):
        self._pause_observation()
        self.assertIsNone(self.service.model_write_block(self.observation["serial_sha256"]))
        self.controls.submit(self.raw("resume")); self._unqualify()
        self.assertEqual(self.controls.execute_next()["state"], "failed")
        self.assertEqual(self.calls, [])

    def test_unqualified_model_keeps_pause_and_stop_available(self):
        self._unqualify()
        self.assertTrue(self.controls.status()["capabilities"]["pause"])
        self.assertTrue(self.controls.status()["capabilities"]["stop"])
        self.controls.submit(self.raw("pause")); self.controls.execute_next()
        self.observation = copy.deepcopy(self.controls.current["value"])
        self.controls.submit(self.raw("stop")); self.controls.execute_next()
        self.assertEqual([c["action"] for c in self.calls], ["pause", "stop"])

    def test_device_recovery_blocks_new_admission_but_preserves_same_request_lookup(self):
        raw=self.raw(); first,_=self.controls.submit(raw)
        self.service.device_recovery_in_progress=True
        self.assertEqual(self.controls.submit(raw),(first,False))
        self.assertCode("task_control_busy",lambda:self.controls.submit(self.raw()))
        self.assertEqual(self.calls,[])

    def test_lost_reply_and_duplicate_id_never_repeat_input(self):
        raw=self.raw();first,_=self.controls.submit(raw)
        self.assertEqual(self.controls.submit(raw),(first,False));self.assertEqual(self.calls,[])
        self.controls.execute_next();self.assertEqual(len(self.calls),1)
        self.controls.submit(raw);self.assertIsNone(self.controls.execute_next());self.assertEqual(len(self.calls),1)
        changed=json.loads(raw);changed["action"]="stop";changed["stop_confirmed"]=True
        self.assertCode("task_control_changed",lambda:self.controls.submit(json.dumps(changed).encode()))

    def test_changed_task_same_filename_rejects_before_any_input(self):
        self.controls.submit(self.raw())
        changed={**self.observation,"job_id":"77","observation_id":str(uuid.uuid4())};self.controls.publish(changed)
        result=self.controls.execute_next()
        self.assertEqual(result["state"],"failed");self.assertEqual(result["error"],"task_changed");self.assertEqual(self.calls,[])

    def test_changed_state_stale_duplicate_observation_and_rollback_refuse(self):
        raw=self.raw();self.controls.submit(raw)
        self.clock.tick(11)
        self.controls.publish(self.observation)
        self.assertEqual(self.controls.execute_next()["state"],"failed");self.assertEqual(self.calls,[])
        self.clock.tick(5)
        self.assertIsNone(self.controls.status())
        self.clock.wall_time-=20
        self.assertIsNone(self.controls.status())

    def test_stop_requires_named_task_confirmation_and_pause_resume_have_exact_states(self):
        self.assertCode("invalid_task_control",lambda:self.controls.submit(self.raw("stop",stop_confirmed=False)))
        self.assertCode("task_state_changed",lambda:self.controls.submit(self.raw("resume")))
        self.assertCode("task_control_context_changed",lambda:self.controls.submit(self.raw(client_instance_id=str(uuid.uuid4()))))
        self.assertCode("task_control_context_changed",lambda:self.controls.submit(self.raw(session_id=str(uuid.uuid4()))))

    def test_no_delivery_or_camera_claim_can_replace_post_input_task_observation(self):
        self.controls.adapter=lambda _: {"button_delivered":True,"camera_accessible":True}
        self.controls.submit(self.raw());result=self.controls.execute_next()
        self.assertEqual(result["state"],"uncertain");self.assertIsNotNone(result["input_started_at"])
        self.assertCode("task_control_unresolved",lambda:self.controls.submit(self.raw("stop")))
        self.assertIsNone(self.controls.execute_next())

    def test_transport_exception_after_durable_mark_is_uncertain_never_replayed(self):
        def lost(request): self.calls.append(request);raise TimeoutError()
        self.controls.adapter=lost
        raw=self.raw();self.controls.submit(raw);self.controls.execute_next()
        self.controls.submit(raw);self.assertIsNone(self.controls.execute_next());self.assertEqual(len(self.calls),1)

    def test_restart_before_input_is_not_sent_and_after_mark_is_uncertain(self):
        raw=self.raw();self.controls.submit(raw)
        self.controls=TaskControls(self.service,client_id=self.client,printer_id="synthetic-printer",serial_sha256=self.observation["serial_sha256"],
            adapter_session_id=self.adapter_session,adapter=self.adapter)
        self.assertEqual(self.controls.get(json.loads(raw)["id"])["state"],"failed");self.assertIsNone(self.controls.execute_next())
        self.controls.publish(self.observation);second=self.raw();self.controls.submit(second)
        self.service.db.execute("UPDATE task_control_requests SET state='running',input_started=? WHERE id=?",(self.clock.wall_time,json.loads(second)["id"]))
        reopened=TaskControls(self.service,client_id=self.client,printer_id="synthetic-printer",serial_sha256=self.observation["serial_sha256"],
            adapter_session_id=self.adapter_session,adapter=self.adapter)
        self.assertEqual(reopened.get(json.loads(second)["id"])["state"],"uncertain");self.assertIsNone(reopened.execute_next());self.assertEqual(self.calls,[])

    def test_sentinels_and_partial_or_other_printer_observations_retire_controls(self):
        for change in ({"job_id":"0"},{"job_id":"-1"},{"job_id":"9223372036854775808"},{"task_id":"NaN"},
                       {"task_id":"-2"},{"printer_id":"other"},{"adapter_session_id":str(uuid.uuid4())}):
            with self.subTest(change=change):
                self.assertCode("task_identity_unqualified",lambda:self.controls.publish({**self.observation,**change}))
                self.assertIsNone(self.controls.status())

    def test_pre_input_expiry_never_calls_adapter_and_post_input_old_or_changed_task_is_unknown(self):
        self.controls.submit(self.raw());self.clock.tick(10)
        self.assertEqual(self.controls.execute_next()["error"],"task_control_expired");self.assertEqual(self.calls,[])
        self.observation.update(observed_at=utc(self.clock.wall_time),observation_id=str(uuid.uuid4()));self.controls.publish(self.observation)
        self.controls.adapter=lambda _: {**self.observation,"state":"PAUSE"}
        self.controls.submit(self.raw());self.assertEqual(self.controls.execute_next()["state"],"uncertain")

    def test_parallel_claim_and_duplicate_request_cannot_repeat_inflight_input(self):
        entered=threading.Event();release=threading.Event();results=[]
        def blocked(request):
            entered.set();self.assertTrue(release.wait(2));return self.adapter(request)
        self.controls.adapter=blocked
        raw=self.raw();self.controls.submit(raw)
        thread=threading.Thread(target=lambda:results.append(self.controls.execute_next()))
        thread.start()
        try:
            self.assertTrue(entered.wait(2))
            self.assertIsNone(self.controls.execute_next())
            current,created=self.controls.submit(raw);self.assertFalse(created);self.assertEqual(current["state"],"running")
        finally:
            release.set();thread.join(3)
        self.assertFalse(thread.is_alive());self.assertEqual(len(self.calls),1);self.assertEqual(results[0]["state"],"succeeded")

    def test_later_exact_requested_state_settles_unknown_without_repeating_input(self):
        def lost(request): self.calls.append(request);raise TimeoutError()
        self.controls.adapter=lost
        raw=self.raw();request_id=json.loads(raw)["id"]
        self.controls.submit(raw);self.assertEqual(self.controls.execute_next()["state"],"uncertain")
        self.clock.tick(.5)
        reported={**self.observation,"state":"PAUSE","observation_id":str(uuid.uuid4()),"observed_at":utc(self.clock.wall_time)}
        self.controls.publish(reported)
        settled=self.controls.get(request_id)
        self.assertEqual(settled["state"],"succeeded");self.assertEqual(settled["result"],reported)
        self.assertEqual(self.controls.submit(raw),(settled,False));self.assertIsNone(self.controls.execute_next())
        self.assertEqual(len(self.calls),1)
        history=self.service.db.execute("SELECT previous_error,result FROM task_control_reconciliations WHERE request_id=?",(request_id,)).fetchall()
        self.assertEqual(len(history),1);self.assertEqual(history[0]["previous_error"],"task_control_outcome_unknown")
        self.assertEqual(json.loads(history[0]["result"]),reported)
        self.controls.publish(reported)
        self.assertEqual(self.service.db.execute("SELECT COUNT(*) FROM task_control_reconciliations").fetchone()[0],1)

    def test_later_other_task_or_wrong_state_cannot_clear_unknown_control(self):
        self.controls.adapter=lambda _: {"button_delivered":True}
        raw=self.raw();request_id=json.loads(raw)["id"]
        self.controls.submit(raw);self.controls.execute_next()
        for changes in ({"job_id":"77","state":"PAUSE"},{"filename":"other.gcode.3mf","state":"PAUSE"},{"state":"RUNNING"}):
            self.clock.tick(.5)
            self.controls.publish({**self.observation,**changes,"observation_id":str(uuid.uuid4()),"observed_at":utc(self.clock.wall_time)})
            self.assertEqual(self.controls.get(request_id)["state"],"uncertain")
        self.assertEqual(self.service.db.execute("SELECT COUNT(*) FROM task_control_reconciliations").fetchone()[0],0)

    def test_pre_input_or_stale_source_cannot_settle_unknown(self):
        self.controls.adapter=lambda _: {"button_delivered":True}
        raw=self.raw();request_id=json.loads(raw)["id"]
        self.controls.submit(raw);self.controls.execute_next()
        before={**self.observation,"state":"PAUSE","observation_id":str(uuid.uuid4())}
        self.controls.publish(before)
        self.assertEqual(self.controls.get(request_id)["state"],"uncertain")
        self.clock.tick(16)
        self.assertCode("task_identity_unqualified",lambda:self.controls.publish({**before,"observation_id":str(uuid.uuid4())}))
        self.assertEqual(self.controls.get(request_id)["state"],"uncertain")

    def test_readonly_get_expires_accepted_control_without_worker_or_input(self):
        raw=self.raw();request_id=json.loads(raw)["id"]
        self.controls.submit(raw);self.clock.tick(10)
        result=self.controls.get(request_id)
        self.assertEqual(result["state"],"failed");self.assertEqual(result["error"],"task_control_expired")
        self.assertIsNone(result["input_started_at"]);self.assertIsNone(self.controls.execute_next());self.assertEqual(self.calls,[])
