"""Actual loopback HTTPS handlers with synthetic state and no worker operations."""
import hashlib
import json
import unittest
import uuid
import test_controller
from test_guarded_dispatch import GuardedFixture
import test_guarded_dispatch as guarded_http
from controller.server import paired_confirmation
from controller.server.service import utc
from controller.server.task_controls import TaskControls, IDENTITY


class NativeActionHTTPTests(GuardedFixture,test_controller.ControllerFixture,unittest.TestCase):
    request=test_controller.HTTPTests.request
    stop=test_controller.HTTPTests.stop
    setUp=guarded_http.GuardedDispatchHTTPTests.setUp

    def consent(self):
        return {"schema_version":2,"source":paired_confirmation.SOURCE,
            **{k:self.auth[k] for k in ("readiness_id","client_instance_id","controller_id","session_id","printer_id","stage_request_id","print_review")},
            "intended_request_id":str(uuid.uuid4()),"user_confirmed":True,
            "confirmed_at":utc(self.clock.wall_time),"expires_at":utc(self.clock.wall_time+30)}

    def test_https_native_confirmation_is_off_by_default_then_exact_one_use_with_no_grant_file(self):
        self.server.confirm_existing_print_review=self.supervisor.confirm_existing_print_review
        consent=self.consent();raw=self.authorization_raw(confirmation=consent);headers={"Content-Type":"application/json"}
        self.assertEqual(self.request("POST","/v1/print-confirmations",raw,headers)[0],409)
        self.service.paired_print_confirmation=self.supervisor.paired_print_confirmation=True
        self.owner_path.unlink();self.supervisor.supervised_print_authorization_file=None
        self.assertEqual(self.request("POST","/v1/print-confirmations",raw,headers,token=False)[0],401)
        code,body=self.request("POST","/v1/print-confirmations",raw,headers);self.assertEqual(code,201)
        self.authorization=body["dispatch_authorization"]
        self.assertEqual(self.authorization["intended_request_id"],consent["intended_request_id"])
        self.assertEqual(self.request("POST","/v1/print-confirmations",raw,headers),(201,body))
        wrong=self.raw();self.assertEqual(self.request("POST","/v1/jobs",wrong,headers)[0],409)
        expected=self.raw(id=consent["intended_request_id"])
        code,accepted=self.request("POST","/v1/jobs",expected,headers);self.assertEqual(code,201)
        self.assertEqual(self.request("POST","/v1/jobs",expected,headers),(200,accepted))
        self.assertEqual(self.worker.calls,[]);self.assertFalse(self.owner_path.exists())

    def test_https_further_printers_are_registered_by_the_authenticated_owner_only(self):
        import os, tempfile
        from pathlib import Path
        from controller import further_printers
        headers={"Content-Type":"application/json"}
        # Not offered by a companion that has no place for the list.
        self.assertEqual(self.request("GET","/v1/remote/printers")[0],409)
        directory=tempfile.TemporaryDirectory();self.addCleanup(directory.cleanup)
        private=Path(directory.name)/"private";private.mkdir(mode=0o700)
        self.service.further_printers_path=private/further_printers.NAME
        self.assertEqual(self.request("GET","/v1/remote/printers",token=False)[0],401)
        self.assertEqual(self.request("GET","/v1/remote/printers"),(200,{"schema_version":1,"hosts":[]}))
        raw=json.dumps({"schema_version":1,"hosts":["192.168.1.21"]}).encode()
        self.assertEqual(self.request("PUT","/v1/remote/printers",raw,headers,token=False)[0],401)
        self.assertFalse(self.service.further_printers_path.exists())
        self.assertEqual(self.request("PUT","/v1/remote/printers",raw,{"Content-Type":"text/plain"})[0],415)
        self.assertEqual(self.request("PUT","/v1/remote/printers",raw,headers),(200,{"schema_version":1,"hosts":["192.168.1.21"]}))
        self.assertEqual(self.request("PUT","/v1/remote/printers",raw,headers),(200,{"schema_version":1,"hosts":["192.168.1.21"]}))
        self.assertEqual(os.stat(self.service.further_printers_path).st_mode&0o777,0o600)
        self.assertEqual(self.request("GET","/v1/remote/printers"),(200,{"schema_version":1,"hosts":["192.168.1.21"]}))
        for bad in [{"schema_version":1,"hosts":["8.8.8.8"]},{"schema_version":1,"hosts":["127.0.0.1"]},
                    {"schema_version":1,"hosts":["192.168.1.21:22"]},{"schema_version":2,"hosts":[]},
                    {"schema_version":1,"hosts":["192.168.1.21"],"targets":["10.0.0.1:22"]},
                    {"schema_version":1,"hosts":["192.168.1."+str(n) for n in range(2,10)]}]:
            code,body=self.request("PUT","/v1/remote/printers",json.dumps(bad).encode(),headers)
            self.assertEqual((code,body["error"]["code"]),(400,"invalid_printer_list"))
        self.assertEqual(further_printers.read(self.service.further_printers_path),["192.168.1.21"],"A refused list changes nothing")
        self.assertEqual(self.request("PUT","/v1/remote/printers",b'{"schema_version":1,"hosts":[]}',headers),(200,{"schema_version":1,"hosts":[]}))
        self.assertEqual(self.worker.calls,[])

    def test_native_fleet_uses_authenticated_reports_and_never_grants_a_printer_action(self):
        import time
        from controller import further_printers as fleet
        from controller.server.native_server import NativeControllerService, NativeReportSink
        from controller.server.task_observation import TaskStreamReceipt

        mono, wall = [time.monotonic()], [time.time()]
        native = NativeControllerService(self.root/'fleet-state', self.controller_id,
                                         clock=lambda: mono[0], wall=lambda: wall[0])
        self.addCleanup(native.close)
        private = self.root/'fleet-private'
        private.mkdir(mode=0o700)
        native.further_printers_path = private/fleet.NAME
        serial = 'SYNTHETICFLEET01'
        primary = fleet.primary_member(serial, '10.0.0.4', 'Desk printer')
        other = fleet.primary_member('SYNTHETICFLEET02', '10.0.0.5', 'Shelf printer')
        native.configure_fleet(fleet.FileStore(native.further_printers_path), serial, primary['host'], primary['name'])
        self.server.service = native
        self.server.mobile_connections = native.mobile_connections
        before = self.request("GET", "/v1/status")[1]
        self.assertEqual(before['printer_fleet']['printers'], [dict(primary, primary=True, state='unknown')])
        headers = {'Content-Type': 'application/json'}
        url = '/v1/remote/fleet'
        device = str(uuid.uuid4())
        message = {'schema_version': 1, 'controller_session_id': native.session_id, 'session_id': device,
                   'installation_id': str(uuid.uuid4()), 'revision': 1, 'device_class': 'iphone',
                   'printers': [primary, other], 'selected_printer_id': other['id'],
                   'observations': [{'id': other['id'], 'state': 'printing', 'age_seconds': 5}]}
        body = json.dumps(message).encode()
        self.assertEqual(self.request('PUT', url, body, headers, token=False)[0], 401)
        self.assertEqual(self.request('PUT', url, b'{}', headers)[0], 400)
        self.assertEqual(self.request('PUT', url, body, {'Content-Type':'text/plain'})[0], 415)
        self.assertFalse(native.further_printers_path.exists())
        tagged = {"X-Polyform-Device-Class": "ipad", "X-Polyform-Mobile-Session": str(uuid.uuid4())}
        self.assertEqual(self.request("GET","/v1/status", headers=tagged, token=False)[0], 401)
        self.request("GET","/v1/health", headers={**tagged, "X-Polyform-Mobile-Session": "bad"})
        self.assertEqual(native.fleet_snapshot()['paired_devices'], [])
        self.assertFalse(native.further_printers_path.exists())
        self.assertEqual(self.request("GET","/v1/status", headers=tagged)[1]["printer_fleet"]["paired_devices"], ["ipad"])
        self.assertEqual(native.fleet_snapshot()['devices'], [])
        self.assertEqual(self.request('PUT', url, body, headers), (200, {'accepted':True,'schema_version':1}))
        self.assertEqual(self.request('PUT', url, body, headers)[0], 409)
        status = self.request('GET','/v1/status')[1]
        self.assertEqual(status['mobile_connections']['iphone']['state'], 'connected')
        self.assertEqual(status['printer_fleet']['devices'], [
            {'device_class':'iphone','session_id':device,'selected_printer_id':other['id']}])
        self.assertEqual(status['printer_fleet']['printers'][1], dict(other, primary=False, state='printing'))
        self.assertEqual(status['capabilities'], before['capabilities'])
        self.assertEqual(status['printer'], before['printer'])
        self.assertIsNone(native.worker)
        # An unscoped old app cannot remove the updated app's registered route.
        self.assertEqual(self.request('PUT','/v1/remote/printers', b'{"schema_version":1,"hosts":[]}', headers)[0], 200)
        self.assertEqual(self.request('GET','/v1/remote/printers')[1]['hosts'], [other['host']])
        # Only the sealed primary identity and its own fresh full status feed the primary row.
        def receive(printer_id, sequence, sink):
            sink.receive(b'{"print":{"command":"push_status","msg":0,"gcode_state":"PAUSE"}}',
                         TaskStreamReceipt(sink.session, printer_id, sequence, wall[0], mono[0]))
        wrong = NativeReportSink(native, 'OTHER', str(uuid.uuid4()), other['id'])
        receive(other['id'], 1, wrong)
        self.assertEqual(native.fleet_snapshot()['printers'][0]['state'], 'unknown')
        wrong.disconnect()
        own = NativeReportSink(native, serial, str(uuid.uuid4()), primary['id'])
        receive(primary['id'], 1, own)
        self.assertEqual(self.request('GET','/v1/status')[1]['printer_fleet']['printers'][0]['state'], 'paused')
        mono[0] += 30
        wall[0] += 30
        status = self.request('GET','/v1/status')[1]
        self.assertEqual(status['printer_fleet']['devices'], [])
        self.assertEqual(status['printer_fleet']['paired_devices'], ['ipad','iphone'])
        self.assertEqual([p['state'] for p in status['printer_fleet']['printers']], ['unknown','unknown'])
        own.disconnect()
        self.assertEqual(self.worker.calls, [])

    def test_https_controls_require_qualified_adapter_and_recover_exact_id_without_execution(self):
        headers={"Content-Type":"application/json"}
        self.assertIsNone(self.request("GET","/v1/status")[1]["task_control"])
        self.assertEqual(self.request("POST","/v1/task-controls",b"{}",headers)[0],409)
        session=str(uuid.uuid4())
        task={"schema_version":1,"printer_id":"synthetic-printer","serial_sha256":hashlib.sha256(b'SYNTHETIC').hexdigest(),
            "adapter_session_id":session,"job_id":"123456789012345678","task_id":"opaque-task","filename":"fixture.gcode.3mf",
            "observation_id":str(uuid.uuid4()),"state":"RUNNING","observed_at":utc(self.clock.wall_time)}
        controls=TaskControls(self.service,client_id=self.app_id,printer_id="synthetic-printer",serial_sha256=task["serial_sha256"],
            adapter_session_id=session,adapter=lambda _: (_ for _ in ()).throw(AssertionError("HTTP must not execute adapter")))
        self.service.task_controls=controls;controls.publish(task)
        request={"schema_version":1,"id":str(uuid.uuid4()),"controller_id":self.controller_id,"session_id":self.service.session_id,
            "client_instance_id":self.app_id,"action":"pause","task":{key:task[key] for key in IDENTITY},
            "confirmed_at":utc(self.clock.wall_time),"stop_confirmed":False}
        raw=json.dumps(request).encode()
        self.assertEqual(self.request("POST","/v1/task-controls",raw,headers,token=False)[0],401)
        code,accepted=self.request("POST","/v1/task-controls",raw,headers);self.assertEqual(code,201)
        self.assertEqual(self.request("POST","/v1/task-controls",raw,headers),(200,accepted))
        self.assertEqual(self.request("GET","/v1/task-controls/"+request["id"]),(200,accepted))
        self.assertEqual(accepted["control"]["request"],request);self.assertIsNone(accepted["control"]["input_started_at"])
        self.assertEqual(self.worker.calls,[])
