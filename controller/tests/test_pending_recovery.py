import copy
import json
import sqlite3
import unittest

from controller import lifecycle as life
from controller.tests import test_lifecycle as fixture
from controller.server.service import ControllerService


class PendingRecoveryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls): fixture.LifecycleTests.setUpClass()
    @classmethod
    def tearDownClass(cls): fixture.LifecycleTests.tearDownClass()
    def setUp(self):
        self.f=fixture.LifecycleTests(); self.f.setUp(); self.addCleanup(self.f.doCleanups)
    def insert(self, kind, state):
        db=sqlite3.connect(self.f.state/'jobs.sqlite3')
        db.execute('INSERT INTO jobs(id,kind,state,parameters) VALUES(?,?,?,?)',('pending',kind,state,'{}'));db.commit();db.close()
    def policy(self):
        return self.f.policy(schema_version=2,startup_recovery='quarantine_pending',allow_start=True)
    def test_legacy_manifest_still_defers_pending(self):
        self.insert('print','running')
        with self.assertRaisesRegex(life.LifecycleError,'pending_work'):self.f.policy().admission(self.f.wall)
    def test_schema2_read_only_admission_preserves_every_pending_row(self):
        for state in ('accepted','awaiting_execution','running'):
            with self.subTest(state=state):
                db=sqlite3.connect(self.f.state/'jobs.sqlite3');db.execute("DELETE FROM jobs WHERE id='pending'");db.commit();db.close()
                self.insert('print',state)
                before=(self.f.state/'jobs.sqlite3').read_bytes()
                guard=life.Guardian(self.policy(),self.f.ops)
                self.assertEqual(guard.step(0,self.f.wall)['state'],'starting')
                self.assertEqual(len(self.f.ops.launches),1);self.f.ops.launches.clear()
                self.assertEqual(before,(self.f.state/'jobs.sqlite3').read_bytes())
    def test_unknown_queued_kind_and_active_authority_refuse(self):
        self.insert('future_actuator','running')
        with self.assertRaisesRegex(life.LifecycleError,'pending_work_unqualified'):self.policy().admission(self.f.wall)
        self.f.grant.write_text('{"expires_at":"2099-01-01T00:00:00Z"}')
        with self.assertRaisesRegex(life.LifecycleError,'owner_authority_active'):self.policy().admission(self.f.wall)
    def test_paired_policy_admission_keeps_pending_and_original_rows_unchanged(self):
        self.insert('print','running')
        before=(self.f.state/'jobs.sqlite3').read_bytes()
        self.f.paired_policy().admission(self.f.wall)
        self.assertEqual((self.f.state/'jobs.sqlite3').read_bytes(),before)
    def test_schema_cannot_be_enabled_by_an_extra_key_on_legacy_manifest(self):
        with self.assertRaisesRegex(life.LifecycleError,'invalid_manifest'):
            self.f.policy(startup_recovery='quarantine_pending')
    def test_exact_original_uncertainty_remains_required(self):
        db=sqlite3.connect(self.f.state/'jobs.sqlite3');db.execute("UPDATE jobs SET state='succeeded'");db.commit();db.close()
        with self.assertRaisesRegex(life.LifecycleError,'original_job_changed'):self.policy().admission(self.f.wall)
    def test_actual_server_restart_quarantines_without_claim_or_replay(self):
        root=self.f.root/'full-state'
        service=ControllerService(root,self.f.controller)
        columns=[row[1] for row in service.db.execute('PRAGMA table_info(jobs)')]
        original=dict(id='historical',body_sha='0'*64,kind='print',printer='fixture',parameters='{}',artifact=None,
                      state='uncertain',created=1.,expires=2.,updated=1.,result=None,error='retained')
        values=[]
        for n,(kind,state) in enumerate([('print','accepted'),('print','awaiting_execution'),('print','running'),
                                      ('refresh_status','accepted'),('set_chamber_light','running')]):
            values.append({**original,'id':'pending-'+str(n),'kind':kind,'state':state,'error':None})
        for row in [original]+values:
            service.db.execute('INSERT INTO jobs('+','.join(columns)+') VALUES('+','.join('?' for _ in columns)+')',[row[k] for k in columns])
        service.close()
        recovered=ControllerService(root,self.f.controller);self.addCleanup(recovered.close)
        rows={row['id']:dict(row) for row in recovered.db.execute('SELECT * FROM jobs')}
        self.assertEqual(rows['historical'],original)
        self.assertEqual(rows['pending-3']['state'],'failed')
        for n in (0,1,2,4):self.assertEqual(rows['pending-'+str(n)]['state'],'uncertain')
        self.assertIsNone(recovered.claim_next('absent-worker'))
        self.assertTrue(recovered.startup_navigation_blocked())
        self.assertFalse(any(recovered.status()['capabilities'].values()))


if __name__=='__main__': unittest.main()
