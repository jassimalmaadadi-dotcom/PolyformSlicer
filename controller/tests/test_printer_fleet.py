"""Owner roster updates across native and Windows stores, using synthetic printers only."""
from concurrent.futures import ThreadPoolExecutor
import os
import json
from pathlib import Path
import tempfile
import threading
import unittest
import uuid
from unittest.mock import patch

from controller import further_printers as f
from controller.windows.destinations import FurtherPrinterStore


def uid():
    return str(uuid.uuid4())


def printer(n):
    return f.primary_member(f'FAKEPRINTER{n:03d}', f'10.0.0.{n}', f'Printer {n}')


class Vault:
    def __init__(self):
        self.values = {}

    def read(self, key):
        return self.values.get(key)

    def write(self, key, value):
        self.values[key] = value


class FleetTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        os.chmod(self.tmp.name, 0o700)
        self.path = Path(self.tmp.name) / f.NAME
        self.now = 100
        self.service = uid()
        self.tablet, self.phone = uid(), uid()
        self.sessions = {self.tablet: uid(), self.phone: uid()}
        self.store = f.FileStore(self.path, b'synthetic-scope')
        self.fleet = self.make(self.store)

    def make(self, store):
        return f.PrinterFleet(store, printer(1), self.service, lambda: self.now)

    def publish(self, owner, revision, rows, selected=None, reports=(), **changes):
        body = {'schema_version': 1, 'installation_id': owner, 'controller_session_id': self.service,
                'session_id': self.sessions[owner], 'device_class': 'ipad' if owner == self.tablet else 'iphone',
                'revision': revision, 'printers': rows, 'selected_printer_id': selected,
                'observations': [{'id': row['id'], 'state': state, 'age_seconds': age} for row, state, age in reports]}
        return self.fleet.publish(dict(body, **changes))

    def states(self):
        return {item['id']: item['state'] for item in self.fleet.snapshot()['printers']}

    def test_interleaved_clients_share_only_members_they_own(self):
        a, b, c = (printer(i) for i in (1, 2, 3))
        with ThreadPoolExecutor(2) as executor:
            first = executor.submit(self.publish, self.tablet, 1, [a, b], b['id'], [(b, 'printing', 1)])
            second = executor.submit(self.publish, self.phone, 1, [a, c], c['id'], [(c, 'paused', 0)])
            self.assertEqual(first.result(), second.result())
        self.assertEqual(self.states(), {a['id']: 'unknown', b['id']: 'printing', c['id']: 'paused'})
        self.assertEqual(self.fleet.snapshot()['devices'], [
            {'device_class': 'ipad', 'session_id': self.sessions[self.tablet], 'selected_printer_id': b['id']},
            {'device_class': 'iphone', 'session_id': self.sessions[self.phone], 'selected_printer_id': c['id']}])
        self.publish(self.phone, 2, [b, c], b['id'])
        self.publish(self.tablet, 2, [a], a['id'])
        self.assertEqual(set(f.read(self.path)), {b['host'], c['host']})
        self.publish(self.phone, 3, [dict(b, name='Updated name', host='10.0.0.20')])
        self.assertEqual(f.read(self.path), ['10.0.0.20'])
        self.assertEqual(self.fleet.snapshot()['printers'][1]['name'], 'Updated name')
        self.publish(self.phone, 4, [])
        self.assertEqual(f.read(self.path), [])
        raw = self.path.read_text()
        self.assertNotIn(self.tablet, raw)
        self.assertNotIn(self.sessions[self.tablet], raw)
        self.assertNotIn('selected_printer_id', raw)

    def test_migration_and_legacy_snapshots_are_non_destructive(self):
        a, b = printer(1), printer(2)
        for store in (self.store, FurtherPrinterStore(Vault(), 'a'*64, threading.RLock(), active=lambda: True)):
            with self.subTest(store=type(store).__name__):
                store.write_document(f.document([b['host'], '10.0.0.33']))
                self.fleet = self.make(store)
                self.fleet.bind_primary()
                self.assertEqual(store.read_document()['schema_version'], 3)
                self.publish(self.tablet, 1, [a, b], b['id'])
                self.assertEqual(len(self.fleet.snapshot()['printers']), 3)
                self.assertEqual(self.fleet.legacy(['10.0.0.44']), ['10.0.0.44'])
                self.assertEqual(self.fleet.legacy([]), [])
                self.publish(self.phone, 1, [b])
                self.assertEqual(self.fleet.legacy([b['host']]), [b['host']])
                self.publish(self.tablet, 2, [a])
                self.assertIn(b['host'], self.fleet.legacy(), 'The second modern owner still has this route')
                self.publish(self.phone, 2, [])
                self.assertEqual(set(self.fleet.legacy()), {'10.0.0.33', '10.0.0.44'})
                self.assertNotIn(b['id'], self.states())
                self.assertNotIn('legacy-' + b['host'], self.states())
                self.fleet.legacy([b['host']])
                self.assertEqual(self.states()['legacy-' + b['host']], 'unknown')

    def test_restart_drops_live_state_and_fences_the_old_process(self):
        a, b = printer(1), printer(2)
        old = self.service
        self.publish(self.tablet, 12, [a, b], b['id'], [(a, 'idle', 0), (b, 'printing', 0)])
        self.service = uid()
        self.fleet = self.make(self.store)
        self.assertEqual(self.states(), {a['id']: 'unknown', b['id']: 'unknown'})
        self.assertEqual(self.fleet.snapshot()['devices'], [])
        with self.assertRaisesRegex(f.FleetConflict, 'fleet_session_changed'):
            self.publish(self.tablet, 13, [], controller_session_id=old)
        self.publish(self.tablet, 14, [a, b], a['id'])
        new_session = uid()
        self.publish(self.tablet, 20, [b], b['id'], session_id=new_session)
        for rev in (19, 20):
            with self.assertRaisesRegex(f.FleetConflict, 'fleet_revision_stale'):
                self.publish(self.tablet, rev, [], None)
        self.assertEqual(self.fleet.snapshot()['devices'][0]['session_id'], new_session)
        self.assertEqual(self.fleet.snapshot()['devices'][0]['selected_printer_id'], b['id'])

    def test_observation_age_selection_and_foreground_have_independent_lifetimes(self):
        a, b = printer(1), printer(2)
        self.publish(self.tablet, 1, [a,b], b['id'], [(a,'idle',2), (b,'printing',29)])
        self.now += 1
        self.assertEqual(self.states()[b['id']], 'unknown')
        self.assertEqual(self.fleet.snapshot()['devices'][0]['selected_printer_id'], b['id'])
        self.publish(self.phone, 1, [a], None, [(a,'offline',0)])
        self.assertEqual(self.states()[a['id']], 'idle')
        self.assertEqual(self.fleet.snapshot('paused')['printers'][0]['state'], 'paused')
        self.now += 29
        self.assertEqual(len(self.fleet.snapshot()['devices']), 1)
        self.now += 1
        self.assertEqual(self.fleet.snapshot()['devices'], [])
        self.assertEqual(set(self.states().values()), {'unknown'})

    def test_bounds_fail_atomically_and_cannot_expand_the_gateway(self):
        self.publish(self.tablet, 1, [printer(i) for i in range(1, 9)])
        before = self.path.read_bytes()
        with self.assertRaises(ValueError):
            self.publish(self.phone, 1, [printer(i) for i in range(10, 19)])
        for bad in (dict(printer(2), host='127.0.0.1'), dict(printer(2), host='10.0.0.2:443'),
                    dict(printer(2), id='fake'), dict(printer(2), access_code='fixture'),
                    dict(printer(2), name='bad\nname')):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                self.publish(self.tablet, 2, [bad])
        with self.assertRaises(ValueError):
            self.publish(self.phone, 2, [], printer(1)['id'])
        with self.assertRaises(ValueError):
            self.publish(self.phone, 2, [printer(3)], reports=[(printer(1),'idle',0)])
        with self.assertRaises(ValueError):
            self.publish(self.phone, 2, [printer(3)], reports=[(printer(3),'idle',30)])
        with self.assertRaisesRegex(f.FleetConflict, 'fleet_address_conflict'):
            self.publish(self.phone, 2, [dict(printer(9), host=printer(1)['host'])])
        self.assertEqual(self.path.read_bytes(), before)
        routes = f.Destinations(self.path, b'synthetic-scope')()
        self.assertEqual(routes, f.targets([printer(i)['host'] for i in range(2,9)]))
        self.assertEqual(f.Destinations(self.path, b'rotated')(), set())
        self.assertEqual(self.make(f.FileStore(self.path, b'rotated')).snapshot()['printers'], [
            dict(printer(1), primary=True, state='unknown')])

    def test_disjoint_full_rosters_are_all_visible_and_routable_on_both_hosts(self):
        for store in (self.store, FurtherPrinterStore(Vault(), 'b'*64, threading.RLock(), active=lambda: True)):
            with self.subTest(store=type(store).__name__):
                self.fleet = self.make(store)
                a = [printer(i) for i in range(1,9)]
                b = [printer(i) for i in range(9,17)]
                self.publish(self.tablet, 1, a, a[3]['id'])
                self.publish(self.phone, 1, b, b[2]['id'])
                self.assertEqual(len(self.fleet.snapshot()['printers']), 16)
                all_routes = f.targets([row['host'] for row in a[1:]+b])
                if isinstance(store, f.FileStore):
                    self.assertEqual(f.Destinations(self.path, b'synthetic-scope')(), all_routes)
                else:
                    self.assertEqual(store.targets(), all_routes)
                self.assertEqual(len(self.fleet.legacy()), f.MAX_PRINTERS)
                self.fleet.legacy(['10.0.0.99'])
                self.assertIn('10.0.0.99', self.fleet.legacy())
                self.assertEqual(len(self.fleet.snapshot()['printers']), 17)
                self.assertEqual(self.make(store).snapshot()['printers'][16]['id'], 'legacy-10.0.0.99')

    def test_owners_are_bounded_without_leaving_empty_rosters_behind(self):
        owners = [uid() for _ in range(f.MAX_OWNERS + 1)]
        for owner in owners:
            self.sessions[owner] = uid()
        for index, owner in enumerate(owners[:-1]):
            self.publish(owner, 1, [printer(index+2)])
        with self.assertRaisesRegex(f.FleetConflict, 'fleet_limit_reached'):
            self.publish(owners[-1], 1, [printer(30)])
        self.publish(owners[0], 2, [])
        self.publish(owners[-1], 1, [printer(30)])
        self.assertEqual(len(self.fleet.snapshot()['printers']), 1+f.MAX_OWNERS)

    def test_paired_classes_outlive_empty_rosters_expiry_and_restart_for_this_credential_scope(self):
        vault = Vault()
        windows = FurtherPrinterStore(vault, 'b'*64, threading.RLock(), active=lambda: True,
                                      history_complete=lambda paired: True)
        for store in (self.store, windows):
            with self.subTest(store=type(store).__name__):
                self.fleet = self.make(store)
                first = self.fleet.snapshot()
                self.assertEqual(first['paired_devices'], [])
                self.assertEqual(first['pairing_history_complete'], store is windows)
                if store is self.store:
                    store.begin_pairing_history()
                self.assertTrue(self.fleet.snapshot()['pairing_history_complete'])
                self.publish(self.tablet, 1, [])
                self.assertEqual(self.fleet.snapshot()['paired_devices'], ['ipad'])
                self.now += 31
                self.assertEqual(self.fleet.snapshot()['devices'], [])
                self.assertEqual(self.make(store).snapshot()['paired_devices'], ['ipad'])
                self.fleet.confirm_device('iphone')
                self.assertEqual(self.make(store).snapshot()['paired_devices'], ['ipad','iphone'])
                rotated = (f.FileStore(self.path, b'new-scope') if store is self.store else
                           FurtherPrinterStore(vault, 'c'*64, threading.RLock(), active=lambda: True))
                self.assertEqual(self.make(rotated).snapshot()['paired_devices'], [])
                self.assertFalse(self.make(rotated).snapshot()['pairing_history_complete'])

    def test_previous_roster_does_not_assign_hashed_owners_to_device_classes(self):
        old = {'schema_version': 2, 'primary': printer(1), 'legacy_hosts': ['10.0.0.33'],
               'owners': [{'owner': '0'*64, 'printers': [printer(2)]}]}
        self.store.write_document(old)
        self.fleet.bind_primary()
        self.assertEqual(self.fleet.snapshot()['paired_devices'], [])
        self.assertFalse(self.fleet.snapshot()['pairing_history_complete'])
        self.assertEqual(set(self.fleet.legacy()), {'10.0.0.2','10.0.0.33'})
        with self.assertRaises(ValueError):
            self.publish(self.phone, 1, [], device_class='other')
        self.assertEqual(self.fleet.snapshot()['paired_devices'], [])

    def test_independent_gateway_markers_merge_without_replacing_owner_registry(self):
        connector = f.FileStore(self.path, b'synthetic-scope')
        with ThreadPoolExecutor(2) as executor:
            published = executor.submit(self.publish, self.tablet, 1, [printer(2)])
            flowed = executor.submit(connector.confirm_tunnel_device, 'iphone')
            published.result()
            flowed.result()
        self.assertEqual(self.make(self.store).snapshot()['paired_devices'], ['ipad','iphone'])
        self.assertEqual(self.store.read_document()['paired_devices'], ['ipad'])
        self.assertFalse(self.fleet.snapshot()['pairing_history_complete'])
        rotated = f.FileStore(self.path, b'rotated')
        rotated.begin_pairing_history()
        connector.confirm_tunnel_device('ipad')
        self.assertEqual(self.make(rotated).snapshot()['paired_devices'], [])
        self.assertTrue(self.make(rotated).snapshot()['pairing_history_complete'])
        self.assertEqual(f.read(self.path), [printer(2)['host']])

    def test_scope_and_untyped_setup_count_govern_negative_pairing_status(self):
        self.store.begin_pairing_history()
        initial = self.fleet.snapshot()
        scope = self.store.scope
        self.assertEqual(initial['pairing_scope'], scope)
        self.assertTrue(initial['pairing_history_complete'])
        path = self.path.with_name(f'pairing-history-{scope}.json')
        def issued(n):
            path.write_text(json.dumps({'schema_version': 1, 'scope': scope, 'issued_count': n}))
        issued(1)
        self.assertFalse(self.fleet.snapshot()['pairing_history_complete'])
        self.publish(self.tablet, 1, [])
        self.assertTrue(self.fleet.snapshot()['pairing_history_complete'])
        issued(2)
        self.store.begin_pairing_history()  # Idempotent prepare must not wipe issuance history.
        self.assertFalse(self.fleet.snapshot()['pairing_history_complete'])
        self.store.confirm_tunnel_device('iphone')
        self.assertTrue(self.fleet.snapshot()['pairing_history_complete'])
        for invalid in (True, 3, -1):
            issued(invalid)
            self.assertFalse(self.fleet.snapshot()['pairing_history_complete'])
        issued(1)
        path.chmod(0o644)
        self.assertFalse(self.fleet.snapshot()['pairing_history_complete'])
        # Even a correctly shaped confirmation cannot be imported without its credential scope.
        record = self.store.read_document()
        f.write_document(self.path, record)
        with self.assertRaises(OSError):
            self.fleet.snapshot()

    def test_failed_commit_keeps_previous_routes_status_and_revision_retryable(self):
        a, b = printer(1), printer(2)
        self.publish(self.tablet, 1, [a], a['id'])
        before = self.path.read_bytes()
        with patch('os.replace', side_effect=OSError('fixture')):
            with self.assertRaises(OSError):
                self.publish(self.tablet, 2, [b], b['id'])
            # Selection/status-only heartbeats never rewrite the private file.
            self.publish(self.tablet, 2, [a], None, [(a, 'idle', 0)])
        self.assertEqual(self.path.read_bytes(), before)
        self.assertEqual(self.fleet.snapshot()['devices'][0]['selected_printer_id'], None)
        self.publish(self.tablet, 3, [b], b['id'])
        self.assertEqual(f.read(self.path), [b['host']])
        self.assertEqual(list(self.path.parent.iterdir()), [self.path])


if __name__ == '__main__':
    unittest.main()
