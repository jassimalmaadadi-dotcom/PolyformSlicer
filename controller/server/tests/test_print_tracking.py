import copy
import hashlib
import json
import unittest
import uuid
from controller.server import print_tracking, print_review
from controller.server.service import KINDS, ControllerService, utc
from controller.server.tests import test_controller, test_guarded_dispatch

class PrintTrackingTests(test_guarded_dispatch.GuardedFixture, test_controller.ControllerFixture, unittest.TestCase):
    def setUp(self):
        super().setUp()
        self.issue(); self.submit(); self.dispatch()
        self.service.paired_client_id=self.app_id
        self.result=self.outcome('uncertain')
        self.d=self.result['details']
        self.result['details']['task_baseline']=self.sample('failed',stage=str(uuid.uuid4()),at=self.dispatched-1)
        self.service.complete(self.job['id'],self.token,'uncertain',self.result,error='printer_acceptance_unverified')
        self.original=dict(self.service.db.execute('SELECT * FROM jobs WHERE id=?',(self.job['id'],)).fetchone())
        self.worker_status()

    def worker_status(self):
        self.service.worker_update(self.supervisor.worker_id,{k:False for k in KINDS},
            {'id':self.job['printer_id'],'name':'Test printer','state':'unknown','observed_at':utc(self.clock.wall_time),
             'cloud_connected':None,'identity':{'schema_version':1,'serial_sha256':self.d['serial_sha256'],'source':'connect_selected_device_ui'}})

    def sample(self,phase='printing',stage=None,at=None):
        return {'schema_version':1,'observation_id':str(uuid.uuid4()),'serial_sha256':self.d['serial_sha256'],
                'process_id':self.d['process_id'],'process_started_at':self.d['process_started_at'],
                'observed_at':utc(self.clock.wall_time if at is None else at),
                'staged_filename':'stage-'+(stage or self.d['stage_request_id'])+'.gcode.3mf','phase':phase}

    def observe(self,value=None):
        self.worker_status()
        self.service.print_tracking.observe(self.supervisor.worker_id,self.job['printer_id'],value or self.sample())

    def pair(self,phase='printing'):
        self.clock.tick(2);self.observe(self.sample(phase));self.clock.tick(2);self.observe(self.sample(phase))

    def ack(self):
        return {'schema_version':1,'acknowledgment_id':str(uuid.uuid4()),'controller_id':self.service.controller_id,
                'session_id':self.service.session_id,'client_instance_id':self.service.paired_client_id,
                'printer_id':self.job['printer_id'],'previous_job_stopped':True,'no_retry_confirmed':True}

    def unchanged(self):
        self.assertEqual(dict(self.service.db.execute('SELECT * FROM jobs WHERE id=?',(self.job['id'],)).fetchone()),self.original)

    def test_current_display_expires_without_relabeling_historical_start(self):
        self.pair();report=self.service.status();current=report['observed_print']
        self.assertEqual(current['controller_request_id'],self.job['id'])
        self.assertEqual(current['source'],'connect_device_ui')
        self.assertNotIn('job_id',current);self.assertIsNone(report['task_control'])
        self.clock.tick(16);self.worker_status()
        self.assertIsNone(self.service.status()['observed_print'])
        self.assertIn('print_observation',self.service.get_job(self.job['id']));self.unchanged()

    def test_current_display_rejects_wrong_file_and_repeated_observation_mutation(self):
        self.clock.tick(2);self.observe();value=self.service.print_tracking.samples[self.job['printer_id']]
        changed={**value,'phase':'paused'}
        self.service.print_tracking.observe(self.supervisor.worker_id,self.job['printer_id'],changed)
        self.assertIsNone(self.service.status()['observed_print'])
        self.clock.tick(2);self.observe(self.sample(stage=str(uuid.uuid4())))
        self.assertIsNone(self.service.status()['observed_print']);self.unchanged()

    def test_two_readings_record_start_but_never_rewrite_or_resend(self):
        self.clock.tick(2);self.observe();self.assertNotIn('print_observation',self.service.get_job(self.job['id']))
        self.clock.tick(2);self.observe()
        job=self.service.get_job(self.job['id']);self.assertEqual(job['state'],'uncertain')
        self.assertEqual(job['print_observation']['last']['phase'],'printing');self.unchanged()
        self.assertIsNone(self.service.claim_next(self.supervisor.worker_id))

    def test_preparing_is_not_printing_and_pause_resume_records_new_transition(self):
        for phase in ('preparing','printing','paused','printing'):
            self.pair(phase)
            self.assertEqual(self.service.get_job(self.job['id'])['print_observation']['last']['phase'],phase)
        self.assertEqual(self.service.db.execute('SELECT COUNT(*) FROM print_task_events').fetchone()[0],4)
        self.unchanged()

    def test_terminal_after_observed_start_releases_only_new_preparations(self):
        self.pair();self.pair('finished')
        receipt=self.service.get_job(self.job['id'])['print_resolution']
        self.assertEqual(receipt['kind'],'connect_terminal_after_start')
        self.assertTrue(self.service.print_tracking.blocked(self.job['printer_id']))
        self.assertTrue(self.service.print_tracking.blocked(self.job['printer_id'],candidate_id=self.job['id'],stage=self.stage,review_value=self.review))
        self.clock.tick(2)
        stage={**self.stage,'id':str(uuid.uuid4()),'created_at':utc(self.clock.wall_time)}
        review={**self.review,'review_id':str(uuid.uuid4()),'observation':{**self.review['observation'],'observed_at':utc(self.clock.wall_time)}}
        self.assertFalse(self.service.print_tracking.blocked(self.job['printer_id'],stage=stage,review_value=review))
        self.unchanged()

    def test_terminal_without_started_observation_does_not_automatically_release(self):
        self.pair('failed')
        self.assertNotIn('print_resolution',self.service.get_job(self.job['id']))
        self.assertTrue(self.service.print_tracking.blocked(self.job['printer_id']))

    def test_wrong_target_process_stage_and_stale_or_duplicate_samples_never_confirm(self):
        for key,bad in [('serial_sha256','f'*64),('process_id',self.d['process_id']+1),('process_started_at',self.d['process_started_at']+1),
                        ('staged_filename','stage-'+str(uuid.uuid4())+'.gcode.3mf'),('observed_at',utc(self.clock.wall_time-100))]:
            self.service.print_tracking.samples.clear()
            self.clock.tick(2);a=self.sample();a[key]=bad;self.observe(a)
            self.clock.tick(2);b=copy.deepcopy(a);b['observation_id']=str(uuid.uuid4());self.observe(b)
            self.assertNotIn('print_observation',self.service.get_job(self.job['id']),key)
        self.service.print_tracking.samples.clear();self.clock.tick(2);a=self.sample();self.observe(a)
        self.clock.tick(2);self.observe(a)
        self.assertNotIn('print_observation',self.service.get_job(self.job['id']))

    def test_snapshot_extra_fields_booleans_nan_unknown_phase_rejected(self):
        for key,bad in [('action','send'),('process_id',True),('process_started_at',float('nan')),('phase','uploaded'),('schema_version',True)]:
            value=self.sample();value[key]=bad
            with self.subTest(key=key),self.assertRaises(print_review.ReviewInvalid):print_tracking.snapshot(value)

    def test_preexisting_same_file_or_active_baseline_never_confirms(self):
        for key,bad in [('phase','printing'),('staged_filename',self.d['outcome']['staged_filename'])]:
            result=copy.deepcopy(self.result);result['details']['task_baseline'][key]=bad
            self.service.db.execute('UPDATE jobs SET result=? WHERE id=?',(json.dumps(result),self.job['id']))
            self.service.print_tracking.samples.clear();self.pair()
            self.assertNotIn('print_observation',self.service.get_job(self.job['id']))

    def test_owner_acknowledgment_is_append_only_idempotent_and_accepts_swift_uppercase_UUIDs(self):
        self.pair('failed');body=self.ack()
        for key in ('acknowledgment_id','controller_id','session_id','client_instance_id'):body[key]=body[key].upper()
        result=self.service.print_tracking.acknowledge(self.job['id'],json.dumps(body).encode())
        self.assertEqual(result['job']['print_resolution']['kind'],'owner_acknowledged_unknown')
        self.clock.tick(100)
        self.assertEqual(result,self.service.print_tracking.acknowledge(self.job['id'],json.dumps(body).encode()))
        self.unchanged()
        body['acknowledgment_id']=str(uuid.uuid4())
        self.assertCode('print_acknowledgment_changed',lambda:self.service.print_tracking.acknowledge(self.job['id'],json.dumps(body).encode()))

    def test_acknowledgment_requires_explicit_owner_and_fresh_terminal_matching_file(self):
        body=self.ack()
        self.pair('preparing')
        self.assertCode('print_terminal_observation_unavailable',lambda:self.service.print_tracking.acknowledge(self.job['id'],json.dumps(body).encode()))
        self.pair('failed');body['previous_job_stopped']=False
        self.assertCode('invalid_print_acknowledgment',lambda:self.service.print_tracking.acknowledge(self.job['id'],json.dumps(body).encode()))
        body['previous_job_stopped']=True;body['client_instance_id']=str(uuid.uuid4())
        self.assertCode('print_acknowledgment_binding_mismatch',lambda:self.service.print_tracking.acknowledge(self.job['id'],json.dumps(body).encode()))
        body=self.ack();self.clock.tick(16)
        self.assertCode('print_terminal_observation_unavailable',lambda:self.service.print_tracking.acknowledge(self.job['id'],json.dumps(body).encode()))

    def test_old_queued_candidate_and_unrelated_unknown_stay_blocked(self):
        self.pair('failed');self.service.print_tracking.acknowledge(self.job['id'],json.dumps(self.ack()).encode())
        self.clock.tick(2);stage={**self.stage,'id':str(uuid.uuid4()),'created_at':utc(self.clock.wall_time)}
        review={**self.review,'review_id':str(uuid.uuid4()),'observation':{**self.review['observation'],'observed_at':utc(self.clock.wall_time)}}
        self.assertTrue(self.service.print_tracking.blocked(self.job['printer_id'],candidate_id=self.job['id'],stage=stage,review_value=review))
        self.assertFalse(self.service.print_tracking.blocked(self.job['printer_id'],stage=stage,review_value=review))
        row=dict(self.original);row.update(id=str(uuid.uuid4()),kind='home')
        self.service.db.execute('INSERT INTO jobs VALUES('+','.join('?'*len(row))+')',tuple(row.values()))
        self.assertTrue(self.service.print_tracking.blocked(self.job['printer_id'],stage=stage,review_value=review))

    def test_receipts_survive_restart_without_reopening_authorization(self):
        self.pair('failed');raw=json.dumps(self.ack()).encode();expected=self.service.print_tracking.acknowledge(self.job['id'],raw)
        self.service.close()
        self.service=ControllerService(self.root / "state",self.controller_id,clock=lambda:self.clock.monotonic,wall=lambda:self.clock.wall_time,paired_client_id=expected['job']['print_resolution']['client_instance_id'])
        self.assertEqual(self.service.print_tracking.acknowledge(self.job['id'],raw),expected)
        self.assertEqual(self.service.dispatch_authorizations,{})
        self.unchanged()

    def test_two_hour_completion_retains_original_start_and_resolves(self):
        self.pair();self.clock.tick(7200);self.pair('finished')
        job=self.service.get_job(self.job['id'])
        self.assertEqual(job['print_observation']['last']['phase'],'finished')
        self.assertIn('initial_start',job['print_observation'])
        self.assertEqual(job['print_resolution']['kind'],'connect_terminal_after_start');self.unchanged()

    def test_corrupt_or_changed_resolution_never_releases_or_breaks_get(self):
        self.pair('failed');result=self.service.print_tracking.acknowledge(self.job['id'],json.dumps(self.ack()).encode())
        good=result['job']['print_resolution']
        for key,bad in [('kind','anything'),('previous_job_stopped',False),('printer_id','other'),('stage_request_id',str(uuid.uuid4())),('artifact',{})]:
            receipt=copy.deepcopy(good);receipt[key]=bad
            self.service.db.execute('UPDATE print_resolutions SET body=?',(json.dumps(receipt),))
            self.assertNotIn('print_resolution',self.service.get_job(self.job['id']),key)
            self.assertTrue(self.service.print_tracking.blocked(self.job['printer_id']))
        self.service.db.execute('UPDATE print_resolutions SET body=?',('{invalid json',))
        self.assertNotIn('print_resolution',self.service.get_job(self.job['id']));self.unchanged()

    def test_lost_worker_reply_reads_journal_without_invoking_worker_or_changing_job(self):
        from pathlib import Path
        folder=self.root/'journal';folder.mkdir(mode=0o700)
        saved=folder/('stage-'+self.d['stage_request_id']+'.connect-send-outcome.json')
        saved.write_text(json.dumps(self.result));saved.chmod(0o600)
        self.service.db.execute('UPDATE jobs SET result=NULL,error=? WHERE id=?',('worker_outcome_unknown',self.job['id']))
        self.original=dict(self.service.db.execute('SELECT * FROM jobs WHERE id=?',(self.job['id'],)).fetchone())
        self.clock.tick(1);self.service.print_tracking.recover_journals(folder)
        self.assertEqual(self.service.get_job(self.job['id'])['recovered_print_result'],self.result)
        self.pair();self.assertEqual(self.service.get_job(self.job['id'])['print_observation']['last']['phase'],'printing')
        self.unchanged()
        saved.unlink();self.service.print_tracking.recover_journals(folder)
        self.assertEqual(self.service.get_job(self.job['id'])['recovered_print_result'],self.result)

    def test_lost_acknowledgment_before_commit_can_be_explicitly_retried_after_restart(self):
        body=self.ack();self.service.session_id=str(uuid.uuid4());self.pair('failed')
        result=self.service.print_tracking.acknowledge(self.job['id'],json.dumps(body).encode())
        self.assertEqual(result['job']['print_resolution']['kind'],'owner_acknowledged_unknown');self.unchanged()

    def test_corrupt_journal_does_not_break_monitoring_or_change_history(self):
        folder=self.root/'bad-journal';folder.mkdir(mode=0o700)
        path=folder/('stage-'+self.d['stage_request_id']+'.connect-send-outcome.json')
        self.service.db.execute('UPDATE jobs SET result=NULL WHERE id=?',(self.job['id'],))
        self.original=dict(self.service.db.execute('SELECT * FROM jobs WHERE id=?',(self.job['id'],)).fetchone())
        for raw in ('{truncated','{"evidence":1,"evidence":2}','{"value":NaN}'):
            path.write_text(raw);path.chmod(0o600)
            self.service.print_tracking.recover_journals(folder)
            self.assertNotIn('recovered_print_result',self.service.get_job(self.job['id']))
            self.assertIsNotNone(self.service.worker);self.unchanged()

    def test_missing_outcome_owner_resolution_uses_dispatch_binding_without_inventing_send(self):
        self.service.db.execute('UPDATE jobs SET result=NULL,error=? WHERE id=?',('worker_outcome_unknown',self.job['id']))
        self.original=dict(self.service.db.execute('SELECT * FROM jobs WHERE id=?',(self.job['id'],)).fetchone())
        self.pair();self.assertNotIn('print_observation',self.service.get_job(self.job['id']))
        self.pair('failed')
        resolved=self.service.print_tracking.acknowledge(self.job['id'],json.dumps(self.ack()).encode())['job']
        self.assertIsNone(resolved['result']);self.assertNotIn('recovered_print_result',resolved)
        self.assertEqual(resolved['print_resolution']['kind'],'owner_acknowledged_unknown')
        self.assertTrue(self.service.print_tracking.blocked(self.job['printer_id'],candidate_id=self.job['id'],stage=self.stage,review_value=self.review))
        self.unchanged()

    def test_missing_outcome_cannot_use_changed_or_undispatched_binding(self):
        self.service.db.execute('UPDATE jobs SET result=NULL WHERE id=?',(self.job['id'],));self.pair('failed')
        record=self.service.db.execute('SELECT binding,dispatched FROM job_supervised_print WHERE job=?',(self.job['id'],)).fetchone()
        for field,value in [('printer_id','other'),('controller_id',str(uuid.uuid4())),('artifact',{}),('print_review',{}),('stage_request_id',str(uuid.uuid4()))]:
            binding=json.loads(record['binding']);binding['dispatch_authorization'][field]=value
            self.service.db.execute('UPDATE job_supervised_print SET binding=? WHERE job=?',(json.dumps(binding),self.job['id']))
            self.assertCode('print_terminal_observation_unavailable',lambda:self.service.print_tracking.acknowledge(self.job['id'],json.dumps(self.ack()).encode()))
        binding=json.loads(record['binding']);binding['review']['target']['serial']='other-serial'
        self.service.db.execute('UPDATE job_supervised_print SET binding=? WHERE job=?',(json.dumps(binding),self.job['id']))
        sample=self.sample('failed');sample['serial_sha256']=hashlib.sha256(b'other-serial').hexdigest()
        self.service.print_tracking.samples[self.job['printer_id']]=sample
        self.assertCode('print_terminal_observation_unavailable',lambda:self.service.print_tracking.acknowledge(self.job['id'],json.dumps(self.ack()).encode()))
        binding=json.loads(record['binding']);binding['review']['artifact']['sha256']='a'*64;binding['dispatch_authorization']['artifact']['sha256']='a'*64
        self.service.db.execute('UPDATE job_supervised_print SET binding=? WHERE job=?',(json.dumps(binding),self.job['id']))
        self.service.print_tracking.samples[self.job['printer_id']]=self.sample('failed')
        self.assertCode('print_terminal_observation_unavailable',lambda:self.service.print_tracking.acknowledge(self.job['id'],json.dumps(self.ack()).encode()))
        self.service.db.execute('UPDATE job_supervised_print SET binding=?,dispatched=NULL WHERE job=?',(record['binding'],self.job['id']))
        self.assertCode('print_terminal_observation_unavailable',lambda:self.service.print_tracking.acknowledge(self.job['id'],json.dumps(self.ack()).encode()))
        self.assertNotIn('print_resolution',self.service.get_job(self.job['id']))

    def test_real_tls_acknowledgment_requires_auth_and_preserves_same_job(self):
        import http.client, ssl, subprocess, threading
        from controller.server.http_server import ControllerHTTPServer
        self.pair('failed');body=self.ack();raw=json.dumps(body).encode()
        cert=self.root/'ack-cert.pem';key=self.root/'ack-key.pem'
        subprocess.run(['openssl','req','-x509','-newkey','rsa:2048','-nodes','-days','1','-subj','/CN=localhost',
                        '-keyout',str(key),'-out',str(cert)],check=True,capture_output=True)
        server=ControllerHTTPServer(('127.0.0.1',0),self.service,'synthetic-token',cert,key,
                                     acknowledge_print=self.service.print_tracking.acknowledge)
        thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
        def request(token):
            conn=http.client.HTTPSConnection('127.0.0.1',server.server_port,context=ssl._create_unverified_context())
            conn.request('POST','/v1/jobs/'+self.job['id']+'/print-acknowledgment',body=raw,
                         headers={'Authorization':'Bearer '+token,'Content-Type':'application/json'})
            response=conn.getresponse();value=json.loads(response.read());conn.close();return response.status,value
        try:
            status,_=request('wrong');self.assertEqual(status,401)
            self.assertNotIn('print_resolution',self.service.get_job(self.job['id']))
            status,value=request('synthetic-token');self.assertEqual(status,200)
            self.assertEqual(value['job']['state'],'uncertain');self.assertEqual(value['job']['result'],self.result)
            self.assertEqual(request('synthetic-token'),(200,value));self.unchanged()
        finally:server.shutdown();server.server_close();thread.join(timeout=2)
