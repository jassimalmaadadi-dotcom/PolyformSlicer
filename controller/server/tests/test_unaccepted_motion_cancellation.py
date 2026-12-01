"""Offline exact-UUID cancellation tests; no real worker, network or credentials."""
import hashlib
import json
from pathlib import Path
import tempfile
import threading
import unittest
from unittest import mock
import uuid

from controller.server.service import ControllerError, ControllerService


def uid(): return str(uuid.uuid4())


class UnacceptedMotionCancellationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.controller, self.original_session, self.job = uid(), uid(), uid()
        self.wall = 1_800_000_000.0
        self.service = ControllerService(self.root / 'state', self.controller, clock=lambda: 500., wall=lambda: self.wall)
        self.addCleanup(lambda: self.service.close())
        self.body = {'id': self.job, 'controller_id': self.controller, 'session_id': self.original_session,
            'kind': 'jog', 'printer_id': 'synthetic-printer', 'parameters': {'axis': 'x', 'distance_mm': 1},
            'motion_review': {'schema_version': 1, 'provider_id': uid(), 'adapter_session_id': uid(),
                'selection_generation': 2, 'hardware_generation': 1, 'snapshot_id': uid()}}

    def raw(self, body=None): return json.dumps(self.body if body is None else body, separators=(',', ':')).encode()
    def cancel(self, raw=None, **overrides):
        context = {'expected_job_id': self.job, 'expected_session_id': self.original_session,
                   'expected_printer_id': 'synthetic-printer', **overrides}
        return self.service.cancel_unaccepted_motion(self.raw() if raw is None else raw, **context)

    def rows(self):
        return {name: sorted([tuple(row) for row in self.service.db.execute('SELECT * FROM "' + name + '"')], key=repr)
                for name, in self.service.db.execute("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")}

    def seed(self, state='uncertain', kind='jog', job=None):
        job = self.job if job is None else job
        self.service.db.execute("INSERT INTO jobs VALUES(?,?,?,?,?,?, ?,?,?,?,NULL,?)",
            (job, 'a' * 64, kind, 'synthetic-printer', json.dumps({'axis': 'x', 'distance_mm': 1}),
             None, state, self.wall - 1000, self.wall - 500, self.wall - 1000, 'original_' + state))
        return job

    def test_exact_old_session_cancellation_is_terminal_without_outcome_or_admission(self):
        self.assertNotEqual(self.service.session_id, self.original_session)
        with mock.patch.object(self.service, '_expire', side_effect=AssertionError('must not expire history')), \
             mock.patch.object(self.service, '_motion_ready', side_effect=AssertionError('must not admit motion')):
            job = self.cancel()
        self.assertEqual(job['id'], self.job)
        self.assertEqual((job['kind'], job['printer_id'], job['parameters']), ('jog', 'synthetic-printer', self.body['parameters']))
        self.assertEqual(job['state'], 'failed')
        self.assertEqual(job['error'], {'code': 'motion_cancelled_before_acceptance'})
        self.assertIsNone(job['result']); self.assertIsNone(job['artifact_id'])
        self.assertNotIn('motion_resolution', job)
        self.assertEqual(job['created_at'], job['expires_at'])
        self.assertEqual(self.service.db.execute('SELECT body_sha FROM jobs').fetchone()[0], hashlib.sha256(self.raw()).hexdigest())
        self.assertEqual(self.service.deadlines, {}); self.assertEqual(self.service.claims, {})
        self.assertEqual(self.service.db.execute('SELECT count(*) FROM job_motion_bindings').fetchone()[0], 0)
        self.assertIsNone(self.service.claim_next('unconfigured'))

    def test_home_cancellation_and_cold_get_recover_same_terminal_job(self):
        self.body.update(kind='home', parameters={'axes': ['x', 'y', 'z']})
        before = self.cancel(); self.service.close()
        self.service = ControllerService(self.root / 'state', self.controller, clock=lambda: 800., wall=lambda: self.wall + 300)
        self.assertEqual(self.service.get_job(self.job), before)
        replay, created = self.service.submit(self.raw())
        self.assertFalse(created); self.assertEqual(replay, before)

    def test_same_id_late_post_is_terminal_or_conflicting_never_queued(self):
        job = self.cancel()
        with mock.patch.object(self.service, '_motion_ready', side_effect=AssertionError('must not admit')):
            replay, created = self.service.submit(self.raw())
            self.assertFalse(created); self.assertEqual(replay, job)
            for body in (dict(self.body, parameters={'axis': 'y', 'distance_mm': 1}),
                         dict(self.body, session_id=self.service.session_id), dict(self.body, kind='print')):
                with self.assertRaisesRegex(ControllerError, '^idempotency_conflict$'):
                    self.service.submit(self.raw(body))
            with self.assertRaisesRegex(ControllerError, '^idempotency_conflict$'):
                self.service.submit(json.dumps(self.body, indent=2).encode())
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM jobs WHERE state != 'failed'").fetchone()[0], 0)

    def test_every_existing_state_and_kind_is_rejected_without_any_history_change(self):
        for state in ('accepted', 'awaiting_execution', 'running', 'uncertain', 'failed', 'succeeded', 'delivered'):
            for kind in ('jog', 'home', 'print', 'set_chamber_light'):
                with self.subTest(state=state, kind=kind):
                    self.service.db.execute('DELETE FROM jobs'); self.seed(state, kind)
                    before = self.rows()
                    with self.assertRaisesRegex(ControllerError, '^motion_request_already_recorded$'): self.cancel()
                    self.assertEqual(self.rows(), before)

    def test_unrelated_expired_job_and_populated_audit_history_remain_exact(self):
        old = self.seed('accepted', 'print', uid())
        self.service.deadlines[old] = 0  # _expire would change it; cancellation must not call it.
        self.service.db.execute('INSERT INTO job_motion_bindings VALUES(?,?,?,?)', (old, '{}', b'\x00\xff', b'context'))
        self.service.db.execute('INSERT INTO job_motion_worker_outcomes VALUES(?,?)', (old, '{"immutable":true}'))
        self.service.db.execute('INSERT INTO job_motion_resolutions VALUES(?,?)', (old, '{"retained":true}'))
        before = self.rows(); self.cancel(); after = self.rows()
        after['jobs'] = [row for row in after['jobs'] if row[0] != self.job]
        self.assertEqual(after, before)
        self.assertEqual(self.service.deadlines, {old: 0})

    def test_orphan_motion_history_and_in_memory_claim_prevent_absence_inference(self):
        for table, values in (
            ('job_motion_bindings', (self.job, '{}', b'original', b'context')),
            ('job_motion_worker_outcomes', (self.job, '{}')),
            ('job_motion_resolutions', (self.job, '{}'))):
            with self.subTest(table=table):
                # Distinct UUIDs avoid editing the append-only resolution table.
                self.job = uid(); self.body['id'] = self.job; values = (self.job, *values[1:])
                self.service.db.execute('INSERT INTO ' + table + ' VALUES(' + ','.join('?' for _ in values) + ')', values)
                before = self.rows()
                with self.assertRaisesRegex(ControllerError, '^motion_request_already_recorded$'): self.cancel()
                self.assertEqual(self.rows(), before)
        self.job = uid(); self.body['id'] = self.job
        self.service.claims[self.job] = ('synthetic', 1000)
        before = self.rows()
        with self.assertRaisesRegex(ControllerError, '^motion_request_already_recorded$'): self.cancel()
        self.assertEqual(self.rows(), before)

    def test_wrong_identity_kind_parameters_and_review_create_nothing(self):
        cases = [dict(self.body, controller_id=uid()), dict(self.body, id=uid()), dict(self.body, session_id=uid()),
            dict(self.body, printer_id='other'), dict(self.body, kind='print'), dict(self.body, kind='set_chamber_light'),
            dict(self.body, kind='ams_dry_start'), dict(self.body, artifact_id=None), dict(self.body, mode='guarded_dispatch'),
            dict(self.body, parameters={'axis': 'x', 'distance_mm': True}),
            dict(self.body, parameters={'axis': 'x', 'distance_mm': 100}),
            dict(self.body, motion_review=None),
            dict(self.body, motion_review=dict(self.body['motion_review'], hardware_generation=2**53)),
            {key: value for key, value in self.body.items() if key != 'motion_review'}]
        before = self.rows()
        for body in cases:
            with self.subTest(body=body):
                with self.assertRaises(ControllerError): self.cancel(self.raw(body))
                self.assertEqual(self.rows(), before)

    def test_repeated_cancellation_rejects_and_preserves_first_terminal_timestamps(self):
        self.cancel(); before = self.rows(); self.wall += 600
        with self.assertRaisesRegex(ControllerError, '^motion_request_already_recorded$'): self.cancel()
        self.assertEqual(self.rows(), before)

    def test_submit_winning_transaction_cannot_be_overwritten_by_cancel(self):
        from controller.server.tests import test_motion_service_integration as fixtures
        fixture = fixtures.MotionServiceIntegrationTests(); fixture.setUp(); self.addCleanup(fixture.doCleanups)
        service = fixture.service; raw = fixture.raw(); body = json.loads(raw)
        inside, release, cancel_started = threading.Event(), threading.Event(), threading.Event()
        original_ready = service._motion_ready; outcomes = {}
        def gated_ready(*args, **kwargs):
            inside.set()
            if not release.wait(2): raise AssertionError('test release timed out')
            return original_ready(*args, **kwargs)
        def post():
            try: outcomes['post'] = service.submit(raw)
            except BaseException as error: outcomes['post_error'] = error
        def cancel():
            cancel_started.set()
            try: outcomes['cancel'] = service.cancel_unaccepted_motion(raw, expected_job_id=body['id'],
                expected_session_id=body['session_id'], expected_printer_id=body['printer_id'])
            except ControllerError as error: outcomes['cancel_error'] = error.code
        with mock.patch.object(service, '_motion_ready', side_effect=gated_ready):
            first = threading.Thread(target=post); first.start()
            self.assertTrue(inside.wait(2))
            second = threading.Thread(target=cancel); second.start(); self.assertTrue(cancel_started.wait(2))
            release.set(); first.join(2); second.join(2)
        self.assertFalse(first.is_alive()); self.assertFalse(second.is_alive())
        self.assertNotIn('post_error', outcomes)
        self.assertEqual(outcomes['cancel_error'], 'motion_request_already_recorded')
        self.assertEqual(outcomes['post'][0]['state'], 'accepted')
        self.assertEqual(service.get_job(body['id'])['state'], 'accepted')
        self.assertEqual(fixture.worker.calls, [])


if __name__ == '__main__': unittest.main()
