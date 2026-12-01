import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import sqlite3
import tempfile
import unittest
from unittest import mock

from controller import installation as install, lifecycle as life
from controller.tests import test_lifecycle as fixture


class InstallationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls): fixture.LifecycleTests.setUpClass()
    @classmethod
    def tearDownClass(cls): fixture.LifecycleTests.tearDownClass()

    def setUp(self):
        self.f = fixture.LifecycleTests(); self.f.setUp()
        self.addCleanup(self.f.doCleanups)
        self.root = self.f.root
        self.stages = self.root / 'stages'; self.stages.mkdir(mode=0o700)
        self.stage = self.stages / 'stage-synthetic.gcode.3mf'; self.stage.write_bytes(b'synthetic immutable bytes'); self.stage.chmod(0o400)
        self.journal = self.stages / 'synthetic-send-attempt.json'; self.journal.write_text('{"spent":true}'); self.journal.chmod(0o600)
        self.artifacts = self.f.state / 'artifacts'; self.artifacts.mkdir(mode=0o700)
        self.artifact = self.artifacts / 'synthetic.3mf'; self.artifact.write_bytes(b'synthetic upload'); self.artifact.chmod(0o400)
        db = sqlite3.connect(self.f.state/'jobs.sqlite3')
        db.execute('CREATE TABLE artifacts(id TEXT PRIMARY KEY,sha TEXT,bytes INTEGER,path TEXT)')
        db.execute('INSERT INTO artifacts VALUES(?,?,?,?)',('synthetic',install.hash_file(self.artifact),self.artifact.stat().st_size,str(self.artifact)))
        db.execute('CREATE TABLE spent_authorizations(id TEXT PRIMARY KEY,body TEXT)')
        db.execute('INSERT INTO spent_authorizations VALUES(?,?)',('synthetic','spent'))
        db.commit(); db.close()
        self.f.update_worker(stage_root=str(self.stages), executable_sha256=install.hash_file(self.f.helper))
        self.f.policy()
        self.guardian = self.root/'guardian.py'; self.guardian.write_text('# synthetic offline source\n')
        self.launcher = self.root/'launcher.py'; self.launcher.write_text('# synthetic offline source\n')
        self.destination = self.root/'installation'

    def migrate(self):
        return install.stage_existing(self.f.manifest,self.destination,guardian=self.guardian,launcher=self.launcher)

    def test_pairing_ledger_spent_authority_stage_bytes_and_originals_preserved(self):
        source_files = {p:p.read_bytes() for p in (self.f.config,self.f.worker,self.f.grant,self.f.cert,self.f.key,self.stage,self.journal)}
        result = self.migrate()
        self.assertTrue(result['pairing_unchanged']); self.assertFalse(result['activated'])
        self.assertEqual(result['job_count'],1); self.assertEqual(result['stage_files_copied'],2)
        p = life.Policy(result['manifest']); p.admission(1700000000)
        self.assertFalse(p.data['allow_start'])
        self.assertEqual(Path(p.data['config']).read_bytes(),self.f.config.read_bytes())
        worker = json.loads(Path(p.data['worker_config']).read_bytes())
        self.assertEqual((Path(worker['stage_root'])/self.stage.name).read_bytes(),self.stage.read_bytes())
        self.assertEqual((Path(worker['stage_root'])/self.journal.name).read_bytes(),self.journal.read_bytes())
        self.assertEqual({p:p.read_bytes() for p in source_files},source_files)
        for state in (self.f.state,Path(p.data['state'])):
            db = sqlite3.connect(state/'jobs.sqlite3')
            self.assertEqual(db.execute('SELECT state FROM jobs').fetchone()[0],'uncertain')
            self.assertEqual(db.execute('SELECT body FROM spent_authorizations').fetchone()[0],'spent'); db.close()

    def test_paired_policy_migration_never_reintroduces_legacy_grant(self):
        self.f.paired_policy()
        before = self.f.grant.read_bytes()
        result = self.migrate()
        policy = life.Policy(result['manifest']); policy.admission(1700000000)
        self.assertEqual(policy.data['actuation_policy'], 'paired_print_only')
        worker = json.loads(Path(policy.data['worker_config']).read_bytes())
        self.assertTrue(worker['paired_print_confirmation'])
        self.assertNotIn('supervised_print_authorization_file', worker)
        self.assertEqual(Path(policy.data['grant']).read_bytes(), before)
        self.assertEqual(self.f.grant.read_bytes(), before)

    def prepare_schema4_migration(self):
        self.f.paired_motion_policy()
        self.f.update_worker(stage_root=str(self.stages)); self.f.policy()
        lock = self.f.state / '.controller.lock'; lock.write_bytes(b''); lock.chmod(0o600)
        claims = self.f.motion_state / 'claims'; claims.mkdir(mode=0o700)
        claim = claims / 'synthetic-original.json'
        claim.write_bytes(b'{"spent":true,"opaque":"retained"}'); claim.chmod(0o600)
        return claim

    def add_auxiliary_ledger(self, filename, table, state='uncertain'):
        path = self.f.state / filename
        db = sqlite3.connect(path)
        try:
            db.execute('CREATE TABLE '+table+'(id TEXT PRIMARY KEY,state TEXT,proof BLOB)')
            db.execute('INSERT INTO '+table+' VALUES(?,?,?)', ('original', state, b'\x00\xffopaque-proof'))
            db.execute('CREATE TRIGGER retained_no_delete BEFORE DELETE ON '+table+" BEGIN SELECT RAISE(ABORT,'preserved'); END")
            db.commit()
            return install.rows_digest(db, table)
        finally:
            db.close(); path.chmod(0o600)

    def test_schema4_stages_independent_exact_resources_journals_and_auxiliary_history(self):
        claim = self.prepare_schema4_migration()
        worker_before = json.loads(self.f.worker.read_bytes())
        protected = {path: path.read_bytes() for path in (self.f.reader, self.f.motion_qualification, claim, self.journal, self.f.grant)}
        ledgers = [('lan-prints.sqlite3', 'lan_print_jobs'), ('bridge-prints.sqlite3', 'bridge_print_jobs')]
        digests = {filename: self.add_auxiliary_ledger(filename, table) for filename, table in ledgers}
        result = self.migrate()
        policy = life.Policy(result['manifest']); policy.admission(self.f.wall)
        worker = json.loads(Path(policy.data['worker_config']).read_bytes())
        self.assertEqual(policy.data['schema_version'], 4)
        self.assertEqual(policy.data['actuation_policy'], 'paired_print_and_motion')
        self.assertFalse(policy.data['allow_start']); self.assertFalse(result['activated'])
        self.assertNotIn('supervised_print_authorization_file', worker)
        self.assertNotIn('lan_print', worker)
        self.assertEqual(worker['reports']['executable_sha256'], worker_before['reports']['executable_sha256'])
        self.assertEqual(worker['motion']['qualification_sha256'], worker_before['motion']['qualification_sha256'])
        self.assertEqual({k:v for k,v in worker['motion'].items() if k not in ('qualification_path','state_root')},
                         {k:v for k,v in worker_before['motion'].items() if k not in ('qualification_path','state_root')})
        new_report = Path(worker['reports']['executable'])
        new_qualification = Path(worker['motion']['qualification_path'])
        new_motion = Path(worker['motion']['state_root'])
        self.assertNotEqual(new_report, self.f.reader)
        self.assertNotEqual(new_qualification, self.f.motion_qualification)
        self.assertNotEqual(new_motion, self.f.motion_state)
        self.assertEqual(new_report.read_bytes(), protected[self.f.reader])
        self.assertEqual(new_qualification.read_bytes(), protected[self.f.motion_qualification])
        self.assertEqual((new_motion/'claims'/claim.name).read_bytes(), protected[claim])
        self.assertEqual({path:path.read_bytes() for path in protected}, protected)
        for filename, table in ledgers:
            db = sqlite3.connect(Path(policy.data['state'])/filename)
            try:
                self.assertEqual(install.rows_digest(db, table), digests[filename])
                self.assertEqual(db.execute('SELECT state,proof FROM '+table).fetchone(), ('uncertain', b'\x00\xffopaque-proof'))
                with self.assertRaises(sqlite3.IntegrityError): db.execute('DELETE FROM '+table)
            finally: db.close()
        # Removing only the fixture's old dependencies cannot break the new
        # seals. Runtime/interpreter bundling remains the next separate step.
        self.f.reader.unlink(); self.f.motion_qualification.unlink(); shutil.rmtree(self.f.motion_state)
        life.Policy(result['manifest']).admission(self.f.wall)

    def test_schema4_refuses_a_running_controller_without_creating_destination(self):
        import fcntl
        self.prepare_schema4_migration()
        with (self.f.state/'.controller.lock').open('rb') as lock:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaisesRegex(life.LifecycleError, 'controller_must_be_stopped'):
                self.migrate()
        self.assertFalse(self.destination.exists())

    def test_schema4_pending_auxiliary_print_is_not_copied_as_safe_or_recovered(self):
        self.prepare_schema4_migration()
        digest = self.add_auxiliary_ledger('lan-prints.sqlite3', 'lan_print_jobs', state='sending')
        with self.assertRaisesRegex(life.LifecycleError, 'pending_work'): self.migrate()
        self.assertTrue((self.destination/'STAGING').exists())
        db = sqlite3.connect(self.f.state/'lan-prints.sqlite3')
        try: self.assertEqual(install.rows_digest(db, 'lan_print_jobs'), digest)
        finally: db.close()

    def test_schema4_extra_seals_fail_closed(self):
        self.prepare_schema4_migration()
        extra = self.f.private('extra-sealed-input', b'preserve, do not discard')
        self.f.data['files'][str(extra)] = self.f.seal(extra, True); self.f.policy()
        with self.assertRaisesRegex(life.LifecycleError, 'unsupported_schema4_migration_seal'): self.migrate()
        self.assertEqual(extra.read_bytes(), b'preserve, do not discard')

    def test_schema4_unhandled_lan_helper_configuration_is_not_silently_dropped(self):
        self.prepare_schema4_migration()
        self.f.update_worker(lan_print={'enabled': False, 'executable': str(self.f.helper),
            'executable_sha256': install.hash_file(self.f.helper), 'root': str(self.root)})
        self.f.policy()
        with self.assertRaisesRegex(life.LifecycleError, 'unsupported_schema4_migration_topology'):
            self.migrate()
        self.assertFalse(json.loads(self.f.worker.read_bytes())['lan_print']['enabled'])

    def test_schema4_orphaned_auxiliary_wal_keeps_fence_and_original_bytes(self):
        self.prepare_schema4_migration()
        wal = self.f.state/'lan-prints.sqlite3-wal'
        wal.write_bytes(b'opaque orphaned ledger bytes'); wal.chmod(0o600)
        with self.assertRaisesRegex(life.LifecycleError, 'orphaned_migration_ledger'):
            self.migrate()
        self.assertEqual(wal.read_bytes(), b'opaque orphaned ledger bytes')

    def prepare_existing_bridge(self, *, print_enabled=True):
        self.prepare_schema4_migration()
        bridge = self.root/'existing-bridge'; bridge.mkdir(mode=0o700)
        for name, mode in (('bin',0o755),('cert',0o755),('login-config',0o700),('log',0o700)):
            (bridge/name).mkdir(mode=mode)
        executable = bridge/'bin/studio-bambu-bridge'
        executable.write_bytes(b'synthetic bridge; never executed'); executable.chmod(0o755)
        certificate = bridge/'cert/slicer_base64.cer'
        certificate.write_bytes(b'synthetic certificate bytes'); certificate.chmod(0o644)
        chain = bridge/'cert/chain.cer'; chain.write_bytes(b'synthetic unsealed chain'); chain.chmod(0o644)
        private_state = bridge/'login-config/opaque-state.bin'
        private_state.write_bytes(b'\x00\xffsynthetic-private-state'); private_state.chmod(0o600)
        (bridge/'serial.txt').write_bytes(b'SYNTHETIC12345'); (bridge/'serial.txt').chmod(0o600)
        (bridge/'log/retained.log').write_bytes(b'original synthetic log'); (bridge/'log/retained.log').chmod(0o644)
        plugin = self.root/'synthetic-networking.dylib'
        plugin.write_bytes(b'synthetic pinned plugin; never loaded'); plugin.chmod(0o755)
        section = {'executable':str(executable),'executable_sha256':install.hash_file(executable),
                   'plugin':str(plugin),'plugin_sha256':install.hash_file(plugin),'root':str(bridge),'cert_dir':str(bridge/'cert')}
        self.f.update_worker(bambu_bridge=section)
        if print_enabled: self.f.update_worker(bambu_bridge_print=True)
        for path in (executable,plugin,certificate): self.f.data['files'][str(path)] = self.f.seal(path,False)
        self.f.policy()
        return section, private_state

    def test_existing_bridge_copies_exact_state_and_pins_without_changing_print_authority(self):
        section, private_state = self.prepare_existing_bridge()
        root = Path(section['root']); before = install._closed_bridge_signature(root)
        evidence = self.add_auxiliary_ledger('bridge-prints.sqlite3','bridge_print_jobs')
        result = self.migrate(); policy = life.Policy(result['manifest']); policy.admission(self.f.wall)
        worker = json.loads(Path(policy.data['worker_config']).read_bytes()); copied = worker['bambu_bridge']
        self.assertIs(worker['bambu_bridge_print'], True)
        self.assertNotIn('lan_print',worker); self.assertFalse(policy.data['allow_start'])
        self.assertEqual(install._closed_bridge_signature(Path(copied['root'])),before)
        self.assertEqual(install._closed_bridge_signature(root),before)
        self.assertEqual((Path(copied['root'])/'login-config/opaque-state.bin').read_bytes(),private_state.read_bytes())
        for key in ('executable','plugin'):
            self.assertNotEqual(copied[key],section[key])
            self.assertEqual(install.hash_file(copied[key]),section[key+'_sha256'])
            self.assertEqual(copied[key+'_sha256'],section[key+'_sha256'])
        cert = Path(copied['cert_dir'])/'slicer_base64.cer'
        self.assertEqual(policy.data['files'][str(cert)],self.f.data['files'][str(Path(section['cert_dir'])/'slicer_base64.cer')])
        chain = Path(copied['cert_dir'])/'chain.cer'
        self.assertEqual(policy.data['files'][str(chain)]['sha256'],install.hash_file(chain))
        self.assertNotIn(str(Path(copied['root'])/'login-config/opaque-state.bin'),policy.data['files'])
        db=sqlite3.connect(Path(policy.data['state'])/'bridge-prints.sqlite3')
        try: self.assertEqual(install.rows_digest(db,'bridge_print_jobs'),evidence)
        finally: db.close()
        shutil.rmtree(root);Path(section['plugin']).unlink()
        life.Policy(result['manifest']).admission(self.f.wall)

    def test_existing_bridge_without_print_flag_does_not_gain_print_authority(self):
        self.prepare_existing_bridge(print_enabled=False)
        result = self.migrate(); policy=life.Policy(result['manifest']);policy.admission(self.f.wall)
        worker=json.loads(Path(policy.data['worker_config']).read_bytes())
        self.assertIn('bambu_bridge',worker);self.assertNotIn('bambu_bridge_print',worker)
        self.assertNotIn('lan_print',worker);self.assertFalse(policy.data['allow_start'])

    def test_existing_bridge_wrong_config_pin_fails_without_replacing_source(self):
        section, private_state = self.prepare_existing_bridge()
        section['plugin_sha256']='0'*64
        self.f.update_worker(bambu_bridge=section);self.f.policy()
        before=private_state.read_bytes()
        with self.assertRaisesRegex(life.LifecycleError,'migration_helper_changed'):self.migrate()
        self.assertEqual(private_state.read_bytes(),before)

    def test_existing_bridge_symlinked_private_state_is_not_followed(self):
        section, private_state = self.prepare_existing_bridge()
        (Path(section['root'])/'login-config/linked').symlink_to(private_state)
        before=private_state.read_bytes()
        with self.assertRaisesRegex(life.LifecycleError,'unsafe_migration_file'):self.migrate()
        self.assertEqual(private_state.read_bytes(),before)

    def prepare_printer_link_candidate(self):
        self.prepare_schema4_migration()
        server = self.f.source/'controller/server'; server.mkdir(parents=True)
        for name in ('supervised_server.py', 'printer_link.py', 'lan_print.py'):
            path=server/name; path.write_bytes(b'# synthetic module, never executed\n')
            self.f.data['source_files'][str(path)]=self.f.seal(path,False)
        self.f.policy()
        app=self.root/'candidate/StudioPrinterLink.app'
        (app/'Contents/MacOS').mkdir(parents=True)
        executable=app/install.PRINTER_LINK_EXECUTABLE
        executable.write_bytes(b'synthetic executable, never launched'); executable.chmod(0o755)
        (app/'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier':install.PRINTER_LINK_ID,
            'CFBundleExecutable':'studio-printer-link','CFBundlePackageType':'APPL'}))
        # Public vendor anchors; no installed/private files or Keychain access.
        anchors=Path(install.__file__).parent/'printer-link/Resources/printer.cer'
        for relative in install.PRINTER_LINK_ANCHORS:
            path=app/relative; path.parent.mkdir(parents=True,exist_ok=True); path.write_bytes(anchors.read_bytes())
        result=self.migrate()
        return app,result

    def test_stage_printer_link_seals_whole_bundle_disabled_and_preserves_existing_authority(self):
        app,result=self.prepare_printer_link_candidate()
        before=life.Policy(result['manifest']); worker=json.loads(Path(before.data['worker_config']).read_bytes())
        config=Path(before.data['config']).read_bytes()
        database=Path(before.data['state'])/'jobs.sqlite3'; database_bytes=database.read_bytes()
        inventory=install.inspect_printer_link_bundle(app)
        with mock.patch.object(install.subprocess,'run',side_effect=AssertionError('no process')):
            receipt=install.stage_printer_link(self.destination,helper_bundle=app,bundle_sha256=inventory['bundle_sha256'])
        after=life.Policy(result['manifest']); after.admission(self.f.wall)
        updated=json.loads(Path(after.data['worker_config']).read_bytes())
        section=updated.pop('lan_print'); self.assertFalse(section['enabled']); self.assertEqual(updated,worker)
        self.assertFalse(after.data['allow_start']); self.assertFalse(receipt['activated'])
        self.assertFalse(receipt['signature_verified']); self.assertFalse(receipt['credentials_read'])
        self.assertEqual(Path(after.data['config']).read_bytes(),config)
        self.assertEqual(database.read_bytes(),database_bytes)
        for key in ('motion','reports'): self.assertEqual(updated[key],worker[key])
        copied=Path(section['root'])/'StudioPrinterLink.app'
        self.assertEqual(install.inspect_printer_link_bundle(copied),inventory)
        for relative,digest in inventory['files'].items():
            self.assertEqual(after.data['files'][str(copied/relative)]['sha256'],digest)
        shutil.rmtree(app)
        life.Policy(result['manifest']).admission(self.f.wall)
        anchor=copied/install.PRINTER_LINK_ANCHORS[0]; anchor.write_bytes(b'changed')
        with self.assertRaisesRegex(life.LifecycleError,'sealed_file_changed'):
            life.Policy(result['manifest']).admission(self.f.wall)

    def test_stage_printer_link_rejects_wrong_pin_before_metadata_changes(self):
        app,result=self.prepare_printer_link_candidate()
        policy=life.Policy(result['manifest']); previous=Path(policy.data['worker_config']).read_bytes()
        with self.assertRaisesRegex(life.LifecycleError,'migration_helper_changed'):
            install.stage_printer_link(self.destination,helper_bundle=app,bundle_sha256='0'*64)
        self.assertEqual(Path(policy.data['worker_config']).read_bytes(),previous)
        self.assertFalse((self.destination/'private/printer-link').exists())

    def test_stage_printer_link_rejects_missing_anchor_or_resource_symlink(self):
        app,result=self.prepare_printer_link_candidate()
        anchor=app/install.PRINTER_LINK_ANCHORS[1]; anchor.unlink()
        with self.assertRaisesRegex(life.LifecycleError,'printer_link_trust_unavailable'):
            install.inspect_printer_link_bundle(app)
        anchor.symlink_to(app/install.PRINTER_LINK_ANCHORS[0])
        with self.assertRaisesRegex(life.LifecycleError,'unsafe_migration_file'):
            install.inspect_printer_link_bundle(app)

    def test_stage_printer_link_requires_inactive_copy_and_never_replaces_existing_route(self):
        app,result=self.prepare_printer_link_candidate()
        inventory=install.inspect_printer_link_bundle(app)
        manifest=Path(result['manifest']); data=json.loads(manifest.read_bytes()); data['allow_start']=True
        manifest.write_bytes(life.canonical(data))
        with self.assertRaisesRegex(life.LifecycleError,'inactive_schema4_required'):
            install.stage_printer_link(self.destination,helper_bundle=app,bundle_sha256=inventory['bundle_sha256'])
        data['allow_start']=False; manifest.write_bytes(life.canonical(data))
        install.stage_printer_link(self.destination,helper_bundle=app,bundle_sha256=inventory['bundle_sha256'])
        before=manifest.read_bytes()
        with self.assertRaisesRegex(life.LifecycleError,'printer_link_already_configured'):
            install.stage_printer_link(self.destination,helper_bundle=app,bundle_sha256=inventory['bundle_sha256'])
        self.assertEqual(manifest.read_bytes(),before)


    def test_print_recovery_history_and_dispatch_journals_survive_original_storage_loss(self):
        # New append-only ledgers must survive migration, not just the original
        # jobs/artifact schema used by early controller installations.
        db=sqlite3.connect(self.f.state/'jobs.sqlite3')
        bodies={
            'print_dispatch_recoveries':{'job':'old-print','fingerprint':'a'*64,'body':json.dumps({'evidence':'print_dispatch_observed','details':{'send_attempted':True,'outcome':{'kind':'send_outcome_unknown'}}})},
            'print_resolutions':{'job':'old-print','receipt':'fixed-acknowledgment','request_sha':'b'*64,'recorded':1700000000,'body':json.dumps({'kind':'owner_acknowledged_unknown','historical_outcome':'unknown'})},
            'print_task_events':{'job':'old-print','phase':'printing','recorded':1699999990,'body':json.dumps({'source':'connect_device_ui','phase':'printing'})}}
        for table,row in bodies.items():
            db.execute('CREATE TABLE '+table+'('+','.join(k+(' REAL' if k=='recorded' else ' TEXT') for k in row)+')')
            db.execute('INSERT INTO '+table+' VALUES('+','.join('?' for _ in row)+')',tuple(row.values()))
        db.commit();before={t:install.rows_digest(db,t) for t in ['jobs',*bodies]};db.close()
        receipt=self.stages/'stage-11111111-1111-4111-8111-111111111111.connect-send-outcome.json'
        content=json.dumps({'send_attempted':True,'send_attempted_at':'2023-11-14T22:12:00Z','outcome':'unknown'}).encode()
        receipt.write_bytes(content);receipt.chmod(0o600)
        result=self.migrate();policy=life.Policy(result['manifest'])
        # Remove availability, not the preserved source data. Candidate must
        # read its own journals/artifacts after the original path disappears.
        hidden=self.root/'original-storage-retained';self.f.state.rename(hidden)
        staged_original=self.root/'original-stages-retained';self.stages.rename(staged_original)
        policy.admission(1700000000)
        db=sqlite3.connect(Path(policy.data['state'])/'jobs.sqlite3')
        self.assertEqual({t:install.rows_digest(db,t) for t in before},before);db.close()
        worker=json.loads(Path(policy.data['worker_config']).read_bytes())
        migrated=Path(worker['stage_root'])/receipt.name
        self.assertEqual(migrated.read_bytes(),content);self.assertEqual(migrated.stat().st_mode&0o777,0o600)
        self.assertEqual((staged_original/receipt.name).read_bytes(),content)
        self.assertFalse(policy.data['allow_start'])

    def test_artifact_index_is_relocated_but_immutable_bytes_unchanged(self):
        result = self.migrate(); p = life.Policy(result['manifest'])
        db=sqlite3.connect(Path(p.data['state'])/'jobs.sqlite3')
        target=Path(db.execute('SELECT path FROM artifacts').fetchone()[0]); db.close()
        self.assertEqual(target.parent,Path(p.data['state'])/'artifacts')
        self.assertEqual(target.read_bytes(),self.artifact.read_bytes()); self.assertEqual(target.stat().st_mode & 0o777,0o400)

    def test_uncertain_motion_and_immutable_blob_bindings_survive_migration_exactly(self):
        original = sqlite3.connect(self.f.state / 'jobs.sqlite3')
        original.execute('CREATE TABLE job_motion_bindings(job TEXT PRIMARY KEY,binding TEXT,parameters BLOB,context BLOB)')
        original.execute('CREATE TABLE job_motion_worker_outcomes(job TEXT PRIMARY KEY,body TEXT NOT NULL)')
        original.execute('INSERT INTO jobs VALUES(?,?,?,?,?)', ('home-synthetic', 'home', 'uncertain', '{}', None))
        parameters = b'{"command":"home"}'
        context = b'{"revision":9007199254740991,"kept":"\\u0000"}'
        original.execute('INSERT INTO job_motion_bindings VALUES(?,?,?,?)',
                         ('home-synthetic', '{"fixed":"binding"}', parameters, context))
        original.execute('INSERT INTO job_motion_worker_outcomes VALUES(?,?)',
                         ('home-synthetic', '{"reply":{"error":"motionSceneUnqualified"}}'))
        original.commit()
        tables = ('jobs', 'job_motion_bindings', 'job_motion_worker_outcomes')
        before = {name: install.rows_digest(original, name) for name in tables}
        result = self.migrate(); policy = life.Policy(result['manifest'])
        migrated = sqlite3.connect(Path(policy.data['state']) / 'jobs.sqlite3')
        self.addCleanup(original.close); self.addCleanup(migrated.close)
        self.assertEqual({name: install.rows_digest(original, name) for name in tables}, before)
        self.assertEqual({name: install.rows_digest(migrated, name) for name in tables}, before)
        self.assertEqual(migrated.execute('SELECT parameters,context,typeof(parameters),typeof(context) FROM job_motion_bindings').fetchone(),
                         (parameters, context, 'blob', 'blob'))
        self.assertEqual(migrated.execute('SELECT state FROM jobs WHERE id=?', ('home-synthetic',)).fetchone(), ('uncertain',))
        self.assertFalse(policy.data['allow_start'])

    def test_unindexed_artifact_is_retained(self):
        orphan=self.artifacts/'retained-orphan.3mf'; orphan.write_bytes(b'orphan'); orphan.chmod(0o400)
        result=self.migrate(); self.assertEqual(result['artifact_files_preserved'],2)

    def test_existing_destination_is_never_replaced(self):
        self.destination.mkdir(); marker=self.destination/'keep'; marker.write_text('keep')
        with self.assertRaisesRegex(life.LifecycleError,'fresh_persistent_destination_required'): self.migrate()
        self.assertEqual(marker.read_text(),'keep')

    def test_live_authority_or_pending_work_refuses_before_staging(self):
        self.f.grant.write_text('{"expires_at":"2099-01-01T00:00:00Z"}')
        with self.assertRaisesRegex(life.LifecycleError,'owner_authority_active'): self.migrate()
        self.assertFalse(self.destination.exists())
        self.f.grant.write_text('{"expires_at":"2020-01-01T00:00:00Z"}')
        db=sqlite3.connect(self.f.state/'jobs.sqlite3'); db.execute("INSERT INTO jobs(id,kind,state,parameters) VALUES('new','print','running','{}')"); db.commit();db.close()
        with self.assertRaisesRegex(life.LifecycleError,'pending_work'): self.migrate()
        self.assertFalse(self.destination.exists())

    def test_symlink_stage_refused_and_not_followed(self):
        (self.stages/'link').symlink_to(self.f.config)
        with self.assertRaisesRegex(life.LifecycleError,'unsafe_migration_file'): self.migrate()
        self.assertTrue((self.destination/'STAGING').exists())

    def install_bundle_fixture(self):
        app=self.root/'Worker.app'; executable=app/'Contents/MacOS/worker'; executable.parent.mkdir(parents=True)
        executable.write_bytes(self.f.helper.read_bytes()); executable.chmod(0o600)
        resources=app/'Contents/Resources'; resources.mkdir()
        payload=resources/'payload.py';payload.write_text('# synthetic bundled code')
        self.f.data['files'][str(executable)]=self.f.seal(executable,True)
        self.f.update_worker(executable=str(executable),executable_sha256=install.hash_file(executable));self.f.policy()
        return app,resources,payload

    def test_relative_internal_runtime_alias_survives_without_pointing_to_old_installation(self):
        app,resources,payload=self.install_bundle_fixture()
        (resources/'alias.py').symlink_to('payload.py')
        result=self.migrate();p=life.Policy(result['manifest']);worker=json.loads(Path(p.data['worker_config']).read_bytes())
        copied=Path(worker['executable']).parents[1]/'Resources/alias.py'
        self.assertTrue(copied.is_symlink());self.assertNotEqual(copied.resolve(),payload)
        self.assertEqual(copied.read_bytes(),payload.read_bytes())

    def test_external_or_absolute_bundle_alias_never_travels_with_migration(self):
        app,resources,payload=self.install_bundle_fixture()
        (resources/'alias.py').symlink_to(payload)
        with self.assertRaisesRegex(life.LifecycleError,'unsupported_helper_bundle_link'):self.migrate()

    def test_inactive_host_usage_description_is_signed_without_identity_or_metadata_changes(self):
        app, _, _ = self.install_bundle_fixture()
        # Match the actual wrapper's identity while retaining unrelated metadata.
        old_executable = app / 'Contents/MacOS/worker'
        executable = old_executable.with_name('studio-ax-worker'); old_executable.rename(executable)
        self.f.data['files'].pop(str(old_executable))
        self.f.data['files'][str(executable)] = self.f.seal(executable, True)
        self.f.update_worker(executable=str(executable), executable_sha256=install.hash_file(executable)); self.f.policy()
        original_metadata = {'CFBundleIdentifier': 'com.polyform.studio-controller-worker',
            'CFBundleExecutable': 'studio-ax-worker', 'CFBundlePackageType': 'APPL',
            'CFBundleVersion': 'preserve-17', 'LSUIElement': True, 'CustomNestedMetadata': {'unchanged': [1, 'two']}}
        original_info = app / 'Contents/Info.plist'
        original_info.write_bytes(plistlib.dumps(original_metadata)); before = original_info.read_bytes()
        staged = self.migrate()
        python_root = self.root / 'python-runtime'; (python_root / 'bin').mkdir(parents=True)
        (python_root / 'bin/python3.12').write_bytes(b'synthetic Python, never executed')
        connect_app = self.root / 'Connect.app'; connect_app.mkdir()
        signed = []
        def signing_call(argv, **kwargs):
            if argv[:3] == ['/usr/bin/codesign', '--force', '--sign']:
                copied = Path(argv[-1]); info = plistlib.loads((copied / 'Contents/Info.plist').read_bytes())
                self.assertEqual(info['NSLocalNetworkUsageDescription'],
                    'Read status from the printer you explicitly paired with this Mac controller.')
                self.assertEqual({k: v for k, v in info.items() if k != 'NSLocalNetworkUsageDescription'}, original_metadata)
                signed.append(copied)
            return mock.Mock(returncode=0)
        with mock.patch.object(install.subprocess, 'run', side_effect=signing_call):
            result = install.bundle_native_host(self.destination, worker_executable=executable,
                worker_sha256=install.hash_file(executable), signing_identity='synthetic-offline',
                application=connect_app, python_runtime=python_root)
        self.assertEqual(signed, [Path(result['app'])])
        self.assertEqual(original_info.read_bytes(), before)
        self.assertFalse(life.Policy(staged['manifest']).data['allow_start'])

    def test_host_metadata_rejects_foreign_identity_before_writing(self):
        app = self.root / 'Unrelated.app'; (app / 'Contents').mkdir(parents=True)
        path = app / 'Contents/Info.plist'
        base = {'CFBundleIdentifier': 'com.polyform.studio-controller-worker',
                'CFBundleExecutable': 'studio-ax-worker', 'CFBundlePackageType': 'APPL'}
        for field, value in [('CFBundleIdentifier', 'com.example.unrelated'),
                             ('CFBundleExecutable', 'different-tool'), ('CFBundlePackageType', 'BNDL')]:
            content = plistlib.dumps(dict(base, **{field: value})); path.write_bytes(content)
            with self.assertRaisesRegex(life.LifecycleError, 'invalid_native_host_metadata'):
                install._set_host_local_network_usage(app)
            self.assertEqual(path.read_bytes(), content)

    def test_artifact_digest_mismatch_refuses_activation(self):
        self.artifact.chmod(0o600); self.artifact.write_bytes(b'changed')
        with self.assertRaisesRegex(life.LifecycleError,'migration_artifact_binding_mismatch'): self.migrate()
        self.assertFalse((self.destination/'private/manifest.json').exists())

    def test_unsafe_file_permissions_refused(self):
        self.stage.chmod(0o644)
        with self.assertRaisesRegex(life.LifecycleError,'unsafe_migration_file'): self.migrate()

    def test_only_system_tmp_alias_is_admitted_not_arbitrary_symlinks(self):
        # Keep real files and symlinks in the fixture's private SSD tree. Only
        # this fixture's system-temp spellings are translated; resolution and
        # the production alias/admission checks still run unchanged.
        self.assertEqual(Path('/tmp').resolve(strict=True), Path('/private/tmp'))
        backing = self.root / 'tmp-alias-fixture'
        private_tmp = backing / 'private' / 'tmp'
        private_tmp.mkdir(parents=True)
        (backing / 'tmp').symlink_to(private_tmp, target_is_directory=True)
        name = 'studio-artifact-alias-fixture'
        physical = private_tmp / name
        physical.mkdir()
        (physical / 'artifact').write_bytes(b'synthetic')
        (physical / 'link').symlink_to(physical / 'artifact')
        (physical / 'nested').mkdir()
        (physical / 'nested' / 'artifact').write_bytes(b'synthetic')
        (physical / 'ancestor').symlink_to(physical / 'nested', target_is_directory=True)
        parent = Path('/private/tmp') / name
        source = parent / 'artifact'
        original_resolve = Path.resolve
        prefixes = (Path('/tmp') / name, parent)
        def fixture_resolve(path, *args, **kwargs):
            if any(path == prefix or prefix in path.parents for prefix in prefixes):
                resolved = original_resolve(backing / path.relative_to('/'), *args, **kwargs)
                return Path('/') / resolved.relative_to(backing)
            return original_resolve(path, *args, **kwargs)
        with mock.patch.object(Path, 'resolve', fixture_resolve):
            alias = Path('/tmp') / name / 'artifact'
            self.assertEqual(install.artifact_source(str(alias), parent), source)
            with self.assertRaisesRegex(life.LifecycleError, 'migration_artifact_binding_mismatch'):
                install.artifact_source(str(parent / 'link'), parent)
            with self.assertRaisesRegex(life.LifecycleError, 'migration_artifact_binding_mismatch'):
                install.artifact_source(str(Path('/tmp') / name / 'link'), parent)
            with self.assertRaisesRegex(life.LifecycleError, 'migration_artifact_binding_mismatch'):
                install.artifact_source(str(Path('/tmp') / name / 'ancestor' / 'artifact'), parent / 'nested')


class RowsDigestTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(':memory:')
        self.addCleanup(self.db.close)
        self.db.execute('CREATE TABLE retained(value)')

    def digest_for(self, values):
        self.db.execute('DELETE FROM retained')
        self.db.executemany('INSERT INTO retained VALUES(?)', [(v,) for v in values])
        return install.rows_digest(self.db, 'retained')

    def test_non_blob_and_empty_digests_remain_legacy_compatible(self):
        for values in ([], [None, 'plain text', 7, 1.5, '{"$sqlite_blob_hex":"ff"}']):
            rows = [[v] for v in values]
            expected = life.digest(life.canonical({'rows': sorted(rows, key=life.canonical)}))
            self.assertEqual(self.digest_for(values), expected)

    def test_blob_type_and_every_byte_are_preserved_without_decoding(self):
        values = [b'', None, '', b'\x00\xff', b'\x00\xfe', '00ff', '{"$sqlite_blob_hex":"00ff"}']
        self.assertEqual(len({self.digest_for([v]) for v in values}), len(values))
        self.assertNotEqual(self.digest_for([b'{"a":1}']), self.digest_for([b'{ "a": 1 }']))
        self.assertNotEqual(self.digest_for([b'{"a":1}']), self.digest_for(['{"a":1}']))

    def test_blob_digest_is_row_order_independent_and_detects_row_loss(self):
        values = [b'\xff\x00', 'same', b'', b'\xff\x00', None]
        baseline = self.digest_for(values)
        self.assertEqual(self.digest_for(list(reversed(values))), baseline)
        self.assertNotEqual(self.digest_for(values[1:]), baseline)
        self.assertNotEqual(self.digest_for([*values, b'\xff\x00']), baseline)

    def test_only_explicit_new_empty_table_allowed_without_losing_prior_rows(self):
        empty = self.digest_for([])
        original = {'jobs': self.digest_for(['uncertain-home']),
                    'job_motion_bindings': self.digest_for([b'{"unchanged":true}'])}
        expected = dict(original, job_motion_worker_outcomes=empty)
        allowed = ('job_motion_worker_outcomes',)
        self.assertTrue(install.history_digests_preserved(original, original))
        self.assertFalse(install.history_digests_preserved(expected, original))
        self.assertTrue(install.history_digests_preserved(expected, original, allowed_new_empty_tables=allowed))
        for bad in (dict(expected, jobs=empty),
                    {k: v for k, v in expected.items() if k != 'job_motion_bindings'},
                    dict(expected, job_motion_worker_outcomes=self.digest_for(['new-outcome'])),
                    dict(expected, unreviewed_new_table=empty),
                    dict(expected, job_motion_bindings=self.digest_for([b'{"unchanged":false}']))):
            self.assertFalse(install.history_digests_preserved(bad, original, allowed_new_empty_tables=allowed))


class ExplicitSourceAdditionTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.source = self.root / 'source'
        (self.source / 'controller/server').mkdir(parents=True)
        self.existing = self.source / 'controller/server/service.py'
        self.existing.write_bytes(b'# retained source\n')
        self.supplied = self.root / 'reviewed-module.py'
        self.supplied.write_bytes(b'# reviewed addition; never executed\n')
        self.replacement = (self.supplied, install.hash_file(self.supplied))

    def test_only_explicit_hash_pinned_new_module_is_added(self):
        before = self.existing.read_bytes()
        install._stage_source_additions(self.source, {'controller/server/lan_print.py': self.replacement})
        target = self.source / 'controller/server/lan_print.py'
        self.assertEqual(target.read_bytes(), self.supplied.read_bytes())
        self.assertEqual(install.hash_file(target), self.replacement[1])
        self.assertEqual(self.existing.read_bytes(), before)
        self.assertEqual(sorted(p.name for p in target.parent.iterdir()), ['lan_print.py', 'service.py'])

    def test_wrong_pin_prevents_all_additions_and_existing_file_never_replaced(self):
        with self.assertRaisesRegex(life.LifecycleError, 'migration_source_changed'):
            install._stage_source_additions(self.source, {
                'controller/server/lan_print.py': self.replacement,
                'controller/server/printer_link.py': (self.supplied, '0' * 64)})
        self.assertFalse((self.source / 'controller/server/lan_print.py').exists())
        with self.assertRaisesRegex(life.LifecycleError, 'invalid_source_addition'):
            install._stage_source_additions(self.source, {'controller/server/service.py': self.replacement})
        self.assertEqual(self.existing.read_bytes(), b'# retained source\n')

    def test_paths_and_dangling_symlink_cannot_escape_or_replace_package(self):
        for relative in ('../escape.py', '/absolute.py', 'controller/other.py',
                         'controller/server/../escape.py', 'controller/server/__init__.py',
                         'controller/server/nested/module.py', 'controller//server/new.py'):
            with self.subTest(relative=relative), self.assertRaisesRegex(life.LifecycleError, 'invalid_source_addition'):
                install._stage_source_additions(self.source, {relative: self.replacement})
        target = self.source / 'controller/server/new.py'
        target.symlink_to(self.root / 'absent.py')
        with self.assertRaisesRegex(life.LifecycleError, 'invalid_source_addition'):
            install._stage_source_additions(self.source, {'controller/server/new.py': self.replacement})
        self.assertTrue(target.is_symlink())
        self.assertFalse((self.root / 'absent.py').exists())


if __name__ == '__main__': unittest.main()
