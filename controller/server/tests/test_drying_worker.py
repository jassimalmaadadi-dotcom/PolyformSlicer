"""Fake-executable transport tests; no Studio, credentials, network or UI input."""
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import tempfile
import shlex
import sys
import threading
import time
import unittest
from unittest.mock import patch
import uuid

from controller.server.drying_worker import DryingWorkerConversation
from controller.server.supervisor import SupervisorError, WorkerProcess


class DryingWorkerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.app = self.root / "Synthetic Studio.app"; self.app.mkdir()
        self.helper = self.root / "synthetic worker"
        self.trace = self.root / "trace.jsonl"
        self.qid = str(uuid.uuid4())
        self.qualification = self.root / "drying qualification.json"
        # Plumbing fixture only: the genuine worker independently rejects this
        # incomplete layout. It is not a real qualification or activation file.
        self.qualification.write_text(json.dumps({"schemaVersion": 1, "qualificationID": self.qid,
            "approvedForPreparation": True, "applicationVersion": "02.08.02.61", "printerID": "synthetic-printer",
            "serialSHA256": "a" * 64, "expectedPrinterLabel": "Synthetic Printer", "catalogGeneration": 2}))
        self.qualification.chmod(0o600)
        self.first_id, self.second_id = str(uuid.uuid4()), str(uuid.uuid4())

    def parameters(self):
        return {"review_id": str(uuid.uuid4()), "review_generation": 1, "catalog_generation": 2,
            "observed_at": datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z"),
            "binding": {"printer_id": "synthetic-printer", "serial_sha256": "a" * 64,
                "controller_session_id": str(uuid.uuid4()), "connection_id": str(uuid.uuid4()),
                "selection_generation": 1, "unit_generation": 1, "unit": {"kind": 4, "unit_id": 128},
                "origin": {"bundle_id": "com.bambulab.bambu-studio", "app_version": "02.08.02.61", "process_id": 123,
                    "process_started_at": 1791999000, "window_id": 456, "layout_id": self.qid}},
            "recipe": {"preset_id": "synthetic-petg", "filament_type": "PETG", "temperature_c": 85,
                "duration_hours": 24, "rotate_spools": False}}

    def process(self, mode="success", timeout=2):
        source = r'''
import json,sys,os,time,uuid
from datetime import datetime,timezone
mode=MODE
trace=TRACE
def record(value):
    with open(trace,'a') as f: f.write(json.dumps(value)+'\n')
record(dict(event='spawn',pid=os.getpid(),argv=sys.argv[1:],private_env='STUDIO_PRIVATE_TOKEN' in os.environ))
lease=None
for index,line in enumerate(sys.stdin):
    request=json.loads(line); p=request['parameters']
    record(dict(event='request',pid=os.getpid(),command=request['command'],request=request))
    assert index < 2
    if index==0:
        assert request['command']=='prepareDryingDialog'
        lease=request['requestId']
    else:
        assert request['command']=='inspectPreparedDryingDialog' and p['lease_id']==lease
    if mode=='timeout': time.sleep(10)
    if mode=='second-timeout' and index==1: time.sleep(10)
    if mode=='orphan':
        child=os.fork()
        if child==0:
            time.sleep(3)
            with open(trace+'.orphan','w') as f: f.write('orphan survived')
            time.sleep(10)
        record(dict(event='orphan',pid=os.getpid(),child=child))
        os._exit(0)
    if mode=='stderr-limit': sys.stderr.write('private-marker'*2000);sys.stderr.flush()
    if mode=='stdout-limit': sys.stdout.write('x'*65537);sys.stdout.flush();time.sleep(10)
    if mode=='truncated': sys.stdout.write('{');sys.stdout.flush();break
    if mode=='malformed': print('not-json',flush=True);break
    if mode=='nonzero': sys.exit(5)
    stamp=datetime.now(timezone.utc).isoformat(timespec='seconds').replace('+00:00','Z')
    scene=dict(origin=p['binding']['origin'],dialogWindowID=789,dialogFrame=[[448,441],[700,500]],page='guide',
        recipe=p['recipe'],navigationEnabled=False,finalStartEnabled=True,blockedReasons=[],snapshotID=str(uuid.uuid4()),
        observedAt=stamp,recipeReadback='settings_before_guide',materialLastObservedAt=stamp,guideDigest='b'*64)
    item=dict(leaseID=lease,reviewID=p['review_id'],qualificationID=p['binding']['origin']['layout_id'],scene=scene,
        uiInputAttempts=0 if index else 2,physicalInputAttempted=False,outcome='prepared_ui_only',
        bindingEvidence='qualified_physical_unit_control_and_catalog',finalDispatchReadbackQualified=False)
    if mode=='bad-lease': item['leaseID']=str(uuid.uuid4())
    if mode=='bad-review': item['reviewID']=str(uuid.uuid4())
    if mode=='physical-claim': item['physicalInputAttempted']=True
    if mode=='changed-dialog' and index==1: scene['dialogWindowID']=790
    if mode=='stale': scene['observedAt']='2020-01-01T00:00:00Z'
    if mode=='wrong-recipe': scene['recipe']={**scene['recipe'],'temperature_c':45}
    if mode=='inspect-input' and index==1: item['uiInputAttempts']=1
    result=dict(dryingPreparationConfigured=True,evidence='drying_ui_preparation',dryingPreparation=item,mutationsEnabled=False)
    reply=dict(version=1,requestId=request['requestId'],ok=True,state='succeeded',result=result)
    if mode=='wrong-id': reply['requestId']=str(uuid.uuid4())
    if mode=='failed': reply=dict(version=1,requestId=request['requestId'],ok=False,state='failed',error='dryingBlocked')
    if mode=='uncertain': reply['ok']=False;reply['state']='uncertain';item['outcome']='preparation_unobserved'
    data=json.dumps(reply)+'\n'
    if mode=='duplicate-first' and index==0: data+=data
    if mode=='split':
        for char in data: sys.stdout.write(char);sys.stdout.flush()
    else: sys.stdout.write(data);sys.stdout.flush()
    if mode=='extra-after-close' and index==1:
        sys.stdin.read();print('{}',flush=True);break
record(dict(event='eof',pid=os.getpid()))
'''.replace('MODE', repr(mode)).replace('TRACE', repr(str(self.trace)))
        # Use the interpreter running this suite. The macOS developer-tools
        # launcher can consume the worker deadline before this fixture starts.
        self.helper.write_text("#!/bin/sh\nexec " + shlex.quote(sys.executable) +
                               " -B -c " + shlex.quote(source) + ' "$@"\n')
        self.helper.chmod(0o700)
        return WorkerProcess(self.helper, self.app, hashlib.sha256(self.helper.read_bytes()).hexdigest(), timeout=timeout)

    def conversation(self, process=None, **kwargs):
        return DryingWorkerConversation(process or self.process(), enabled=True, qualification_path=self.qualification, **kwargs)

    def run_conversation(self, conversation, parameters=None, **kwargs):
        return conversation.prepare_and_inspect(parameters or self.parameters(), expected_printer_label="Synthetic Printer",
            request_id=self.first_id, inspection_id=self.second_id, **kwargs)

    def events(self):
        return [json.loads(line) for line in self.trace.read_text().splitlines()] if self.trace.exists() else []

    def assert_error(self, code, callback):
        with self.assertRaises(SupervisorError) as caught:
            callback()
        self.assertEqual(str(caught.exception), code)
        self.assertNotIn('private-marker', str(caught.exception))

    def test_two_requests_same_pid_exact_lease_and_only_preparation_flags(self):
        process = self.process()
        # Inherited privileged modes must not leak into this conversation.
        process.adapter_arguments = ['--lamp-control', 'true', '--motion-control', 'true']
        process.stage_arguments = ['--artifact-root', '/never-use']
        with patch.dict(os.environ, {'STUDIO_PRIVATE_TOKEN': 'synthetic-private-marker'}):
            prepared, inspected = self.run_conversation(self.conversation(process))
        self.assertEqual(prepared['requestId'], self.first_id); self.assertEqual(inspected['requestId'], self.second_id)
        events = self.events(); requests = [e for e in events if e['event']=='request']
        self.assertEqual([e['command'] for e in requests], ['prepareDryingDialog', 'inspectPreparedDryingDialog'])
        self.assertEqual(len({e['pid'] for e in events}), 1)
        self.assertEqual(requests[1]['request']['parameters']['lease_id'], self.first_id)
        self.assertEqual(events[0]['argv'], ['--application-path', str(self.app), '--drying-preparation', 'true', '--drying-qualification-path', str(self.qualification)])
        self.assertFalse(events[0]['private_env']); self.assertEqual(events[-1]['event'], 'eof')
        self.assertFalse(process.lock.locked())
        with self.assertRaises(ProcessLookupError): os.kill(events[0]['pid'], 0)
        self.assertEqual(inspected['result']['dryingPreparation']['outcome'], 'prepared_ui_only')
        self.assertFalse(inspected['result']['dryingPreparation']['finalDispatchReadbackQualified'])

    def test_default_off_and_no_constructor_activation(self):
        process = self.process(); disabled = DryingWorkerConversation(process)
        self.assertFalse(self.trace.exists())
        self.assert_error('drying_preparation_not_configured', lambda: self.run_conversation(disabled))
        self.assertFalse(self.trace.exists())
        self.assert_error('invalid_drying_worker_configuration', lambda: DryingWorkerConversation(process, enabled=True))
        self.assert_error('invalid_drying_worker_configuration', lambda: DryingWorkerConversation(process, qualification_path=self.qualification))
        process.adapter = 'connect'
        self.assert_error('invalid_drying_worker_configuration', lambda: self.conversation(process))

    def test_failed_or_uncertain_preparation_never_inspects_or_retries(self):
        for mode in ('failed', 'uncertain'):
            with self.subTest(mode=mode):
                if self.trace.exists(): self.trace.unlink()
                prepared, inspected = self.run_conversation(self.conversation(self.process(mode)))
                self.assertFalse(prepared['ok']); self.assertIsNone(inspected)
                self.assertEqual(len([e for e in self.events() if e['event']=='request']), 1)
                self.assertEqual(self.events()[-1]['event'], 'eof')

    def test_correlation_lease_physical_claim_and_changed_dialog_reject(self):
        for mode, code in (('wrong-id','uncorrelated_worker_response'), ('bad-lease','invalid_drying_worker_response'),
                           ('bad-review','invalid_drying_worker_response'), ('physical-claim','invalid_drying_worker_response'),
                           ('changed-dialog','drying_dialog_changed'), ('stale','invalid_drying_worker_response'),
                           ('wrong-recipe','invalid_drying_worker_response'), ('inspect-input','invalid_drying_worker_response')):
            with self.subTest(mode=mode):
                process=self.process(mode)
                self.assert_error(code, lambda: self.run_conversation(self.conversation(process)))
                self.assertFalse(process.lock.locked())

    def test_extra_malformed_truncated_and_failed_process_output_reject(self):
        for mode, code in (('duplicate-first','invalid_worker_response'), ('extra-after-close','invalid_worker_response'),
                           ('malformed','invalid_worker_response'), ('truncated','invalid_worker_response'), ('nonzero','worker_process_failed')):
            with self.subTest(mode=mode):
                self.assert_error(code, lambda: self.run_conversation(self.conversation(self.process(mode))))

    def test_fragmented_lines_are_not_duplicate_responses(self):
        prepared, inspected=self.run_conversation(self.conversation(self.process('split')))
        self.assertTrue(prepared['ok']);self.assertTrue(inspected['ok'])

    def test_output_budgets_discard_stderr_and_release_shared_lock(self):
        for mode in ('stderr-limit','stdout-limit'):
            process=self.process(mode)
            self.assert_error('worker_output_limit',lambda:self.run_conversation(self.conversation(process)))
            self.assertFalse(process.lock.locked())

    def test_one_deadline_covers_both_requests_and_reaps_process(self):
        for mode in ('timeout','second-timeout'):
            if self.trace.exists(): self.trace.unlink()
            process=self.process(mode,timeout=2);start=time.monotonic()
            self.assert_error('worker_timeout',lambda:self.run_conversation(self.conversation(process)))
            self.assertLess(time.monotonic()-start,3.5);self.assertFalse(process.lock.locked())
            self.assertEqual(len([e for e in self.events() if e['event']=='spawn']),1)
            self.assertEqual(len([e for e in self.events() if e['event']=='request']),2 if mode=='second-timeout' else 1)
            with self.assertRaises(ProcessLookupError):os.kill(self.events()[0]['pid'],0)

    def test_precancel_launches_nothing_and_running_cancel_reaps(self):
        process=self.process('timeout');cancel=threading.Event();cancel.set()
        self.assert_error('worker_cancelled',lambda:self.run_conversation(self.conversation(process),cancel=cancel))
        self.assertFalse(self.trace.exists());cancel.clear()
        def cancel_after_launch():
            deadline=time.monotonic()+1.5
            while not self.trace.exists() and time.monotonic()<deadline:time.sleep(0.01)
            cancel.set()
        timer=threading.Thread(target=cancel_after_launch);timer.start();self.addCleanup(timer.join)
        self.assert_error('worker_cancelled',lambda:self.run_conversation(self.conversation(process),cancel=cancel))
        self.assertFalse(process.lock.locked())
        with self.assertRaises(ProcessLookupError):os.kill(self.events()[0]['pid'],0)

    def test_orphaned_pipe_writer_is_killed_with_process_group(self):
        process=self.process('orphan',timeout=2)
        self.assert_error('worker_timeout',lambda:self.run_conversation(self.conversation(process)))
        self.assertTrue(any(e['event']=='orphan' for e in self.events()))
        time.sleep(3.2)
        self.assertFalse(Path(str(self.trace)+'.orphan').exists());self.assertFalse(process.lock.locked())

    def test_shared_worker_lock_blocks_launch(self):
        process=self.process();process.lock.acquire()
        try:self.assert_error('worker_busy',lambda:self.run_conversation(self.conversation(process)))
        finally:process.lock.release()
        self.assertFalse(self.trace.exists())

    def test_selector_or_launch_failure_releases_shared_lock_without_raw_error(self):
        process=self.process();conversation=self.conversation(process)
        for target in ('selectors.DefaultSelector', 'subprocess.Popen'):
            with patch('controller.server.drying_worker.'+target, side_effect=OSError('private-marker')):
                self.assert_error('worker_io_failed', lambda:self.run_conversation(conversation))
            self.assertFalse(process.lock.locked());self.assertFalse(self.trace.exists())

    def test_executable_and_private_qualification_rechecked_before_launch(self):
        process=self.process();conversation=self.conversation(process)
        self.helper.write_text(self.helper.read_text()+'\n# replacement\n')
        self.assert_error('worker_build_changed',lambda:self.run_conversation(conversation))
        process=self.process();conversation=self.conversation(process)
        self.qualification.write_text(self.qualification.read_text()+' ')
        self.assert_error('drying_qualification_changed',lambda:self.run_conversation(conversation))
        self.assertFalse(self.trace.exists());self.assertFalse(process.lock.locked())
        self.qualification.chmod(0o644)
        self.assert_error('private_drying_qualification_required',lambda:self.conversation(process))

    def test_symlink_and_hardlinked_qualification_rejected(self):
        process=self.process();link=self.root/'link.json';link.symlink_to(self.qualification)
        self.assert_error('noncanonical_worker_path',lambda:DryingWorkerConversation(process,enabled=True,qualification_path=link))
        link.unlink();os.link(self.qualification,link)
        self.assert_error('private_drying_qualification_required',lambda:self.conversation(process))

    def test_invalid_target_recipe_and_extra_command_fields_never_launch(self):
        conversation=self.conversation()
        for mutate in (lambda p:p.update(command='startDrying'),lambda p:p.update(lease_id=str(uuid.uuid4())),
                       lambda p:p['binding'].update(serial_sha256='b'*64),lambda p:p['binding']['unit'].update(kind=3),
                       lambda p:p['recipe'].update(temperature_c=86),lambda p:p['recipe'].update(duration_hours=True),
                       lambda p:p['binding']['origin'].update(process_started_at=10**1000),
                       lambda p:p['recipe'].update(preset_id='\ud800'),
                       lambda p:p['recipe'].update(rotate_spools=1),lambda p:p.update(observed_at='2020-01-01T00:00:00Z')):
            p=self.parameters();mutate(p)
            with self.assertRaises(SupervisorError):self.run_conversation(conversation,p)
        self.assert_error('invalid_drying_worker_request',lambda:conversation.prepare_and_inspect(self.parameters(),expected_printer_label='Synthetic Printer',request_id='no-uuid'))
        self.assert_error('invalid_drying_worker_request',lambda:conversation.prepare_and_inspect(self.parameters(),expected_printer_label='Synthetic Printer',request_id=self.first_id,inspection_id=self.first_id.upper()))
        self.assert_error('drying_qualification_binding_changed',lambda:conversation.prepare_and_inspect(self.parameters(),expected_printer_label='Another Printer'))
        self.assertFalse(self.trace.exists())


if __name__=='__main__':unittest.main()
