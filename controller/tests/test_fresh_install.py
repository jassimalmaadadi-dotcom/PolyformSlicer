"""Offline first-install/activation tests. Every executable provider is fake."""
import base64
import contextlib
import io
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import types
import time
import threading
import unittest
import uuid
from controller import fresh_install as f
from controller.server.native_server import admitted_manifest, NativeReports, NativeReportSink
from controller.server.report_stream import ReportStreamError
from controller.server.task_observation import TaskStreamReceipt
from controller.server.service import utc


class FakeLaunch:
    def __init__(self):self.loaded={};self.bootstraps=[];self.fail_label=None
    def __call__(self,args,**kwargs):
        if args[1]=='print':
            label=args[2].rsplit('/',1)[1]
            if label not in self.loaded:return types.SimpleNamespace(returncode=113,stdout=b'',stderr=('Bad request.\nCould not find service "'+label+'"\n').encode())
            path,value=self.loaded[label]
            out='path = '+str(path)+'\nprogram = '+value['ProgramArguments'][0]+'\narguments = {\n'+''.join('\t'+v+'\n' for v in value['ProgramArguments'])+'}\n'
            return types.SimpleNamespace(returncode=0,stdout=out.encode(),stderr=b'')
        if args[1]=='bootstrap':
            path=Path(args[3]);value=plistlib.loads(path.read_bytes());label=value['Label'];self.bootstraps.append(label)
            if self.fail_label==label:self.fail_label=None;raise subprocess.CalledProcessError(1,args)
            self.loaded[label]=(path,value);return types.SimpleNamespace(returncode=0)
        raise AssertionError('No other service operation is permitted')


class FreshInstallTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.addCleanup(self.tmp.cleanup)
        self.base=Path(self.tmp.name).resolve();self.base.chmod(0o700)
        app=f.private_dir(self.base/'Studio.app');helper=app/'sender';f.write_once(helper,b'synthetic signed helper')
        self.runtime=types.SimpleNamespace(app=app,helper=helper,helper_hash=f.qualified_file(helper),
            python=app/'python',source=app/'source',manifest_hash='a'*64)
        self.activation=f.private_dir(self.base/'activation')/'activation.json'
        activation={'schema_version':2,'remote_protocol':3,'kind':'studio_remote_activation','activation_id':str(uuid.uuid4()),'proxy_host':'relay.example.com',
                    'app_username':'studio-app-'+('a'*24),'app_secret':'b'*64,'host_username':'studio-host-'+('c'*24),'host_secret':'d'*64}
        f.write_once(self.activation,f.canonical(activation))
        self.request={'printer':{'name':'Synthetic H2C','host':'192.168.1.22','serial':'SYNTHETIC12345'},'hostname':'synthetic-mac.local','activation_path':str(self.activation)}
        def tls(private,hostname):
            # Deliberately fake certificate provider; no openssl or TLS socket.
            cert=b'-----BEGIN CERTIFICATE-----\n'+base64.b64encode(b'synthetic-offline-DER')+b'\n-----END CERTIFICATE-----\n'
            f.write_once(private/'controller-key.pem',b'synthetic-private-key')
            f.write_once(private/'controller.pem',cert);return cert
        self.installer=f.FreshInstaller(self.base/'new-install',self.runtime,tls=tls)

    def test_empty_install_is_private_resumable_and_does_not_create_history(self):
        first=self.installer.prepare(self.request);private=self.installer.root/'private'
        token=f.read_private(private/'controller.json')
        self.assertEqual(self.installer.prepare(self.request),first)
        self.assertEqual(f.read_private(private/'controller.json'),token)
        self.assertTrue(first['prepared']);self.assertFalse(first['activated']);self.assertFalse(first['credentials_read'])
        self.assertEqual(list((self.installer.root/'state').iterdir()),[])
        self.assertEqual((self.installer.root.stat().st_mode&0o777),0o700)
        for path in private.iterdir():self.assertEqual(path.stat().st_mode&0o777,0o600)
        context=json.loads(f.read_private(private/'Studio Companion Setup.json'))
        self.assertEqual(context['printer'],self.request['printer'])
        self.assertNotIn('access_code',context['printer'])

    def test_interrupted_tls_prepare_resumes_identity_without_overwriting_old_install(self):
        original=self.installer.tls
        def fail(private,hostname):raise RuntimeError('synthetic interruption')
        self.installer.tls=fail
        with self.assertRaises(RuntimeError):self.installer.prepare(self.request)
        config=f.read_private(self.installer.root/'private/controller.json')
        self.installer.tls=original;self.installer.prepare(self.request)
        self.assertEqual(f.read_private(self.installer.root/'private/controller.json'),config)
        changed={**self.request,'printer':{**self.request['printer'],'serial':'DIFFERENT12345'}}
        with self.assertRaises(f.SetupError):self.installer.prepare(changed)
        self.assertEqual(f.read_private(self.installer.root/'private/controller.json'),config)

    def test_pairing_history_begins_only_for_a_new_gateway_credential(self):
        from controller.further_printers import FileStore, NAME
        from controller.remote_access import direct_tag_key
        self.installer.prepare(self.request)
        private = self.installer.root/'private'
        gateway = json.loads(f.read_private(private/'gateway.json'))
        store = FileStore(private/NAME, direct_tag_key(gateway['secret']))
        self.assertTrue(store.pairing_history_complete([]))
        marker = private/f'pairing-history-{store.scope}.json'
        marker.unlink()  # Simulate an existing generation created by a previous release.
        self.installer.prepare(self.request)
        self.assertFalse(store.pairing_history_complete([]))
        self.assertFalse(marker.exists())

    def test_relay_authority_is_sealed_before_activation_and_native_startup(self):
        self.installer.prepare(self.request);private=self.installer.root/'private'
        manifest=json.loads(f.read_private(private/'installation.json'))
        for name in ('gateway','host','endpoint','remote'):
            self.assertIn(manifest[name],manifest['files'])
        plists=self.installer.launch_plists();installation=str(private/'installation.json')
        # launchd starts the app's own executable for each service, so macOS counts the
        # service's local-network use as the app's (started directly it was "python3").
        self.assertEqual(plists[f.REMOTE_LABEL]['ProgramArguments'],[str(self.runtime.helper),'--companion-service','relay','--manifest',installation])
        self.assertEqual(plists[f.LABEL]['ProgramArguments'],[str(self.runtime.helper),'--companion-service','controller','--manifest',installation])
        target=private/'gateway.json';before=target.read_bytes();target.write_bytes(before+b' ')
        launch=FakeLaunch()
        with self.assertRaises(f.SetupError):self.installer.activate(self.base/'LaunchAgents',runner=launch)
        with self.assertRaises(f.SetupError):admitted_manifest(private/'installation.json',runtime_factory=lambda _:self.runtime)
        self.assertEqual(launch.bootstraps,[]);self.assertEqual(target.read_bytes(),before+b' ')

    def test_old_managed_presence_blocks_prepare_and_activation_without_reading_history(self):
        old=self.base/'legacy-managed';old.mkdir(mode=0o700)
        ledger=old/'jobs.sqlite3';ledger.write_bytes(b'opaque retained uncertain print');ledger.chmod(0)
        self.installer.legacy=(old,)
        with self.assertRaisesRegex(f.SetupError,'existing_managed_installation'):self.installer.prepare(self.request)
        self.assertFalse(self.installer.root.exists())
        with self.assertRaisesRegex(f.SetupError,'existing_managed_installation'):self.installer.activate(self.base/'LaunchAgents',runner=FakeLaunch())
        self.assertEqual(ledger.stat().st_mode&0o777,0)
        ledger.chmod(0o600);self.assertEqual(ledger.read_bytes(),b'opaque retained uncertain print')
        self.assertFalse((self.base/'LaunchAgents').exists())

    def test_wrong_activation_or_symlink_fails_before_secret_generation(self):
        self.activation.chmod(0o644)
        with self.assertRaises(f.SetupError):self.installer.prepare(self.request)
        self.assertFalse(self.installer.root.exists())
        self.activation.chmod(0o600)
        link=self.activation.parent/'link.json';link.symlink_to(self.activation)
        with self.assertRaises(f.SetupError):self.installer.prepare({**self.request,'activation_path':str(link)})

    def test_native_admission_checks_seals_without_historical_fake_jobs(self):
        self.installer.prepare(self.request);manifest=self.installer.root/'private/installation.json'
        value,config,worker=admitted_manifest(manifest,runtime_factory=lambda _:self.runtime)
        self.assertEqual(value['kind'],f.KIND);self.assertNotIn('adapter',worker)
        self.assertEqual(config['controller_id'],value['controller_id'])
        with open(self.installer.root/'private/worker.json','ab') as stream:stream.write(b' ')
        with self.assertRaises(f.SetupError):admitted_manifest(manifest,runtime_factory=lambda _:self.runtime)
        self.assertEqual(list((self.installer.root/'state').iterdir()),[])

    def test_gateway_permits_controller_mqtt_and_printer_camera_only(self):
        from controller.remote_access import load_config
        self.installer.prepare(self.request);path=self.installer.root/'private/gateway.json'
        value=json.loads(f.read_private(path))
        self.assertEqual(value['targets'],['127.0.0.1:9443','192.168.1.22:8883','192.168.1.22:322'])
        self.assertEqual(value['aliases'],{'synthetic-mac.local:9443':'127.0.0.1:9443'})
        self.assertEqual(load_config(path).targets,frozenset({('127.0.0.1',9443),('192.168.1.22',8883),('192.168.1.22',322)}))

    def test_unmarked_fresh_runtime_keeps_legacy_camera_worker(self):
        self.installer.prepare(self.request)
        worker=json.loads(f.read_private(self.installer.root/'private/worker.json'))
        self.assertNotIn('camera_h264_qualified_sha256',worker)

    def test_qualified_fresh_runtime_seals_exact_final_helper_pin(self):
        self.runtime.camera_h264_qualified_sha256=self.runtime.helper_hash
        self.installer.prepare(self.request)
        path=self.installer.root/'private/installation.json'
        manifest,_,worker=admitted_manifest(path,runtime_factory=lambda _:self.runtime)
        self.assertEqual(worker['camera_h264_qualified_sha256'],self.runtime.helper_hash)
        self.assertEqual(worker['camera_h264_qualified_sha256'],worker['lan_print']['executable_sha256'])
        worker_path=self.installer.root/'private/worker.json'
        self.assertEqual(manifest['files'][str(worker_path)]['sha256'],f.digest(f.read_private(worker_path)))
        before=worker_path.read_bytes();self.installer.prepare(self.request)
        self.assertEqual(worker_path.read_bytes(),before)

    def test_fresh_worker_rejects_qualification_for_another_helper(self):
        for pin in ['a'*64,self.runtime.helper_hash.upper(),True]:
            with self.subTest(pin=pin):
                self.runtime.camera_h264_qualified_sha256=pin
                with self.assertRaisesRegex(f.SetupError,'runtime_camera_qualification_invalid'):
                    self.installer.prepare(self.request)
                self.assertFalse((self.installer.root/'private/worker.json').exists())

    def test_partial_activation_retry_only_starts_missing_exact_owned_agent(self):
        self.installer.prepare(self.request);agents=f.private_dir(self.base/'LaunchAgents');runner=FakeLaunch();runner.fail_label=f.REMOTE_LABEL
        first=self.installer.activate(agents,runner);self.assertFalse(first['activated']);self.assertEqual(first['registered_count'],1)
        second=self.installer.activate(agents,runner);self.assertTrue(second['activated'])
        third=self.installer.activate(agents,runner);self.assertTrue(third['activated'])
        self.assertEqual(runner.bootstraps.count(f.LABEL),1);self.assertEqual(runner.bootstraps.count(f.REMOTE_LABEL),2)

    def test_foreign_launch_definition_is_kept_and_never_bootstrapped(self):
        self.installer.prepare(self.request);agents=f.private_dir(self.base/'LaunchAgents');target=agents/(f.LABEL+'.plist')
        target.write_bytes(b'foreign owned definition');target.chmod(0o600);runner=FakeLaunch()
        with self.assertRaises(f.SetupError):self.installer.activate(agents,runner)
        self.assertEqual(target.read_bytes(),b'foreign owned definition');self.assertEqual(runner.bootstraps,[])


class FreshRuntimeQualificationTests(unittest.TestCase):
    """Synthetic signed-bundle admission; no executable or signature tool runs."""
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.addCleanup(self.tmp.cleanup)
        self.app=Path(self.tmp.name).resolve()/'Synthetic.app'
        self.root=self.app/'Contents/Resources/FreshRuntime'
        files={'python/bin/python3':b'synthetic Python, never executed',
               'source/controller/server/native_server.py':b'# synthetic host',
               'source/controller/remote_websocket_connector.py':b'# synthetic relay'}
        for name,raw in files.items():self.write(self.root/name,raw)
        self.helper=self.app/'Contents/MacOS/studio-printer-link'
        self.write(self.helper,b'synthetic final signed helper')
        self.manifest={'schema_version':1,'kind':'studio_fresh_runtime','team':'T'*10,
                       'python':'python/bin/python3','files':{name:f.digest(raw) for name,raw in files.items()}}
        self.write(self.root/'manifest.json',f.canonical(self.manifest))
        self.info=self.app/'Contents/Info.plist';self.signatures=[]
        self.write_info()

    @staticmethod
    def write(path,raw):
        path.parent.mkdir(parents=True,exist_ok=True);path.write_bytes(raw);path.chmod(0o644)

    def marker(self):
        return {'schema_version':2,'stream_contract_sha256':f.H264_STREAM_CONTRACT_SHA256,
                'native_offline_receipt_sha256':f.H264_NATIVE_OFFLINE_RECEIPT_SHA256,
                'runtime_manifest_sha256':f.digest((self.root/'manifest.json').read_bytes())}

    def write_info(self,marker=None,*,include=False,fmt=plistlib.FMT_XML):
        value={'CFBundleVersion':'999999','CFBundleIdentifier':'org.polyform.Studio.ControllerPrinterLink'}
        if include:value[f.H264_QUALIFICATION_KEY]=marker
        self.write(self.info,plistlib.dumps(value,fmt=fmt))

    def signature(self,app,team):
        self.signatures.append((app,team))

    def runtime(self):return f.Runtime(self.app,signature=self.signature)

    def test_missing_marker_is_legacy_even_for_high_build_number(self):
        runtime=self.runtime()
        self.assertIsNone(runtime.camera_h264_qualified_sha256)
        self.assertEqual(runtime.helper_hash,f.digest(self.helper.read_bytes()))
        self.assertEqual(self.signatures,[(self.app,'T'*10)])

    def test_valid_signed_xml_and_binary_markers_bind_final_helper_hash(self):
        for fmt in [plistlib.FMT_XML,plistlib.FMT_BINARY]:
            with self.subTest(fmt=fmt):
                self.write_info(self.marker(),include=True,fmt=fmt)
                runtime=self.runtime()
                self.assertEqual(runtime.camera_h264_qualified_sha256,f.digest(self.helper.read_bytes()))
                self.assertEqual(runtime.camera_h264_qualified_sha256,runtime.helper_hash)
        self.assertEqual(len(self.signatures),2)

    def test_signature_rejection_precedes_accepting_a_valid_marker(self):
        self.write_info(self.marker(),include=True)
        def reject(app,team):raise f.SetupError('runtime_identity_changed')
        with self.assertRaisesRegex(f.SetupError,'runtime_identity_changed'):
            f.Runtime(self.app,signature=reject)

    def test_present_marker_requires_exact_fields_and_integer_schema_two(self):
        valid=self.marker()
        cases=[False,[],"qualified",{},*[{k:v for k,v in valid.items() if k!=missing} for missing in valid],
               {**valid,'extra':True},{**valid,'helper_sha256':f.digest(self.helper.read_bytes())}]
        cases.extend({**valid,'schema_version':value} for value in [True,False,1,3,2.0,'2'])
        for marker in cases:
            with self.subTest(marker=marker):
                self.write_info(marker,include=True)
                with self.assertRaisesRegex(f.SetupError,'runtime_camera_qualification_invalid'):self.runtime()

    def test_contract_receipt_and_runtime_digests_must_match_exactly(self):
        valid=self.marker()
        for key in ['stream_contract_sha256','native_offline_receipt_sha256','runtime_manifest_sha256']:
            for wrong in ['0'*64,valid[key].upper(),valid[key][:-1],True,[],{'sha256':valid[key]}]:
                with self.subTest(key=key,value=wrong):
                    self.write_info({**valid,key:wrong},include=True)
                    with self.assertRaisesRegex(f.SetupError,'runtime_camera_qualification_invalid'):self.runtime()

    def test_changed_runtime_rejects_payload_and_resealed_manifest(self):
        self.write_info(self.marker(),include=True)
        name='source/controller/server/native_server.py';changed=b'# changed synthetic host'
        self.write(self.root/name,changed)
        with self.assertRaisesRegex(f.SetupError,'runtime_file_changed'):self.runtime()
        self.manifest['files'][name]=f.digest(changed)
        self.write(self.root/'manifest.json',f.canonical(self.manifest))
        with self.assertRaisesRegex(f.SetupError,'runtime_camera_qualification_invalid'):self.runtime()

    def test_duplicate_marker_or_marker_field_is_rejected(self):
        self.write_info(self.marker(),include=True);valid=self.info.read_bytes()
        for key in [f.H264_QUALIFICATION_KEY,'schema_version']:
            with self.subTest(key=key):
                token=('<key>'+key+'</key>').encode()
                duplicate=token+b'<string>ambiguous</string>'+token
                self.write(self.info,valid.replace(token,duplicate,1))
                with self.assertRaisesRegex(f.SetupError,'runtime_camera_qualification_invalid'):self.runtime()

    def test_qualification_uses_helper_bytes_after_signature_verification(self):
        self.write_info(self.marker(),include=True)
        final=b'synthetic final code signature bytes'
        def signed(app,team):self.signature(app,team);self.write(self.helper,final)
        runtime=f.Runtime(self.app,signature=signed)
        self.assertEqual(runtime.camera_h264_qualified_sha256,f.digest(final))

    def test_malformed_or_oversized_info_is_rejected(self):
        for raw in [b'not a plist',b'<?xml version="1.0"?><plist><dict>',plistlib.dumps([]),b'x'*((1<<20)+1)]:
            with self.subTest(size=len(raw)):
                self.write(self.info,raw)
                with self.assertRaises(f.SetupError):self.runtime()


class NativeReportsTests(unittest.TestCase):
    def reader(self, run_once):
        service = types.SimpleNamespace(lock=threading.RLock(), worker=None, clock=time.monotonic)
        worker = {'expectedPrinterSerial': 'SYNTHETIC12345', 'reports': {'host': '192.0.2.1'},
                  'lan_print': {'executable': '/synthetic', 'executable_sha256': 'a'*64}}
        return NativeReports(service, worker, subscriber=lambda *args, **kwargs: types.SimpleNamespace(run_once=run_once))

    def test_stale_and_truncated_sessions_reconnect_without_reusing_printer_state(self):
        sessions, delays = [], []
        def run_once(factory, *, cancel):
            self.assertIsNone(reader.service.worker)
            sink = factory(str(uuid.uuid4()), reader.sha)
            sessions.append(sink.session)
            try:
                self.assertFalse(sink.has_current_full)
                receipt = TaskStreamReceipt(sink.session, reader.sha, 1, time.time(), time.monotonic())
                if len(sessions) == 1:
                    sink.receive(b'{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE"}}', receipt)
                    self.assertIsNotNone(reader.service.worker)
                    raise ReportStreamError('report_stream_stale')
                sink.receive(b'{"print":{"command":"push_status","msg":1,"gcode_state":"IDLE"}}', receipt)
                self.assertIsNone(reader.service.worker)
                if len(sessions) == 2:
                    raise ReportStreamError('report_stream_truncated')
                cancel.set()
                return 'report_cancelled'
            finally:
                sink.disconnect()

        reader = self.reader(run_once)
        reader.stop.wait = delays.append
        with contextlib.redirect_stderr(io.StringIO()) as diagnostic:
            reader._run()
        self.assertEqual(len(set(sessions)), 3)
        self.assertEqual(delays, [1, 3])
        self.assertEqual([json.loads(line)['code'] for line in diagnostic.getvalue().splitlines()],
                         ['report_stream_stale', 'report_stream_truncated'])

    def test_helper_terminal_reason_is_honored_and_retries_back_off(self):
        outcomes = iter(['report_network_unavailable'] * 7 + ['report_tls_rejected'])
        delays = []
        reader = self.reader(lambda factory, *, cancel: next(outcomes))
        reader.stop.wait = delays.append
        with contextlib.redirect_stderr(io.StringIO()) as output:
            reader._run()
        self.assertEqual(delays, [1, 3, 10, 30, 30, 30, 30])
        records = [json.loads(line) for line in output.getvalue().splitlines()]
        self.assertEqual([r['retry_after_seconds'] for r in records], [1, 3, 10, 30, None])
        self.assertEqual(records[-1]['code'], 'report_tls_rejected')

    def test_terminal_integrity_or_credential_failure_does_not_loop_or_leak_text(self):
        for code in ('report_authentication_rejected', 'report_helper_unqualified', 'report_stream_invalid',
                     'report_stream_order_changed', 'report_stream_consumer_failed', 'synthetic-private-detail'):
            with self.subTest(code=code):
                def fail(factory, *, cancel):
                    raise ReportStreamError(code)
                reader = self.reader(fail)
                reader.stop.wait = lambda delay: self.fail('terminal error retried')
                with contextlib.redirect_stderr(io.StringIO()) as output:
                    reader._run()
                record = json.loads(output.getvalue())
                self.assertIsNone(record['retry_after_seconds'])
                self.assertEqual(record['code'], 'report_source_unavailable' if code == 'synthetic-private-detail' else code)

    def test_authenticated_state_keeps_original_age_and_no_legacy_capabilities(self):
        service=types.SimpleNamespace(lock=threading.RLock(),worker=None,clock=time.monotonic)
        session=str(uuid.uuid4());sha='a'*64;sink=NativeReportSink(service,'SYNTHETIC12345',session,sha)
        now=time.time()-1
        sink.receive(b'{"print":{"command":"push_status","msg":0,"gcode_state":"RUNNING"}}',TaskStreamReceipt(session,sha,1,now,time.monotonic()-1))
        printer=service.worker['printer']
        self.assertEqual(printer['state'],'printing');self.assertEqual(printer['identity']['source'],'lan_authenticated_mqtt')
        self.assertFalse(any(service.worker['capabilities'].values()))
        self.assertEqual(printer['observed_at'],utc(now))
        sink.receive(b'{"print":{"command":"push_status","msg":1,"bed_temper":25}}',TaskStreamReceipt(session,sha,2,time.time(),time.monotonic()))
        self.assertIs(service.worker['printer'],printer)
        with self.assertRaises(f.SetupError):sink.receive(b'{}',TaskStreamReceipt(session,'b'*64,3,time.time(),time.monotonic()))
        with self.assertRaises(f.SetupError):sink.receive(b'{}',TaskStreamReceipt(session,sha,2,time.time(),time.monotonic()))
        sink.disconnect();self.assertIsNone(service.worker)

    def test_retired_report_sink_cannot_clear_new_session(self):
        service=types.SimpleNamespace(lock=threading.RLock(),worker=None,clock=time.monotonic);sha='a'*64
        first=NativeReportSink(service,'SYNTHETIC12345',str(uuid.uuid4()),sha)
        first.receive(b'{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE"}}',TaskStreamReceipt(first.session,sha,1,time.time(),time.monotonic()))
        second=NativeReportSink(service,'SYNTHETIC12345',str(uuid.uuid4()),sha)
        second.receive(b'{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE"}}',TaskStreamReceipt(second.session,sha,1,time.time(),time.monotonic()))
        current=service.worker
        with self.assertRaisesRegex(f.SetupError, '^native_report_identity_changed$'):
            first.receive(b'{"print":{"command":"push_status","msg":0,"gcode_state":"RUNNING"}}', TaskStreamReceipt(first.session,sha,2,time.time(),time.monotonic()))
        self.assertIs(service.worker,current)
        first.disconnect();self.assertIs(service.worker,current)
        second.disconnect();self.assertIsNone(service.worker)

class OfflinePackagingTests(unittest.TestCase):
    def test_staging_preserves_sourceless_python_and_omits_source_backed_caches(self):
        from controller.stage_fresh_companion import stage
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            app = root / 'Fixture.app'
            (app / 'Contents/Resources').mkdir(parents=True)
            (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({}))
            payload = root / 'payload'
            inputs = (
                'bin/python3', 'lib/source.py', 'lib/source.pyc',
                'lib/__pycache__/source.cpython-313.opt-1.pyc', 'lib/standalone.pyc',
                'lib/__pycache__/standalone.cpython-313.pyc',
            )
            for relative in inputs:
                path = payload / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b'synthetic offline packaging fixture')
            for relative in ('controller/fresh_install.py', 'controller/server/native_server.py'):
                path = root / 'native' / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text('# synthetic controller module')
            calls = []

            def qualify(runtime, relative):
                calls.append((runtime, relative))
                return {'schema_version': 1, 'imports': ['ssl', 'sqlite3', 'websockets'],
                        'relocated': True, 'external_dependencies': False}

            result = stage(app, payload, root / 'native', root / 'output',
                           python_relative='bin/python3', team='T' * 10, qualifier=qualify)
            staged = Path(result['app']) / 'Contents/Resources/FreshRuntime'
            self.assertEqual(calls, [(staged / 'python', 'bin/python3')])
            files = json.loads((staged / 'manifest.json').read_bytes())['files']
            self.assertEqual({path for path in files if path.startswith('python/')},
                             {'python/' + inputs[index] for index in (0, 1, 4, 5)})
            self.assertTrue(all((payload / relative).is_file() for relative in inputs))

    def test_relocated_runtime_imports_are_bound_to_payload(self):
        from controller.stage_fresh_companion import qualify_python
        with tempfile.TemporaryDirectory() as temporary:
            root=Path(temporary).resolve(); executable=root/'bin/python3';executable.parent.mkdir();executable.write_bytes(b'synthetic interpreter')
            result={'executable':str(executable),'prefix':str(root),'base_prefix':str(root),
                    'path':[str(root/'lib/python312.zip')],'modules':[str(root/'lib'/(name+'.py')) for name in ['ssl','sqlite3','websockets']]}
            calls=[]
            def fake(args,**kwargs):calls.append(args);return types.SimpleNamespace(stdout=json.dumps(result).encode())
            value=qualify_python(root,'bin/python3',runner=fake)
            self.assertTrue(value['relocated']);self.assertEqual(len(calls),1);self.assertIn('-I',calls[0])
            result['modules'][-1]='/opt/homebrew/lib/python/websockets/__init__.py'
            with self.assertRaises(f.SetupError):qualify_python(root,'bin/python3',runner=fake)

    def test_external_macho_dependency_blocks_packaging(self):
        from controller.stage_fresh_companion import qualify_python
        with tempfile.TemporaryDirectory() as temporary:
            root=Path(temporary).resolve();exe=root/'python';exe.write_bytes(b'\xcf\xfa\xed\xfe')
            value={'executable':str(exe),'prefix':str(root),'base_prefix':str(root),'path':[str(root/'lib')],
                   'modules':[str(root/'ssl.py'),str(root/'sqlite3.py'),str(root/'websockets.py')]}
            def fake(args,**kwargs):
                if args[0]=='/usr/bin/otool':return types.SimpleNamespace(stdout=b'Load command 0\n cmd LC_LOAD_DYLIB\n name /opt/homebrew/lib/libssl.dylib (offset 24)\n')
                return types.SimpleNamespace(stdout=json.dumps(value).encode())
            with self.assertRaises(f.SetupError):qualify_python(root,'python',runner=fake)

    def test_bare_install_id_is_not_a_load_dependency_but_external_load_and_rpath_fail(self):
        from controller.stage_fresh_companion import qualify_python
        with tempfile.TemporaryDirectory() as temporary:
            root=Path(temporary).resolve();exe=root/'python';exe.write_bytes(b'\xcf\xfa\xed\xfe')
            library=root/'libtcl.dylib';library.write_bytes(b'synthetic non-MachO dependency fixture')
            value={'executable':str(exe),'prefix':str(root),'base_prefix':str(root),'path':[str(root/'lib')],
                   'modules':[str(root/'ssl.py'),str(root/'sqlite3.py'),str(root/'websockets.py')]}
            commands='cmd LC_ID_DYLIB\n name libtcl9thread3.0.6.dylib (offset 24)\ncmd LC_RPATH\n path @loader_path/ (offset 12)\ncmd LC_LOAD_DYLIB\n name @rpath/libtcl.dylib (offset 24)\n'
            def fake(args,**kwargs):
                if args[0]=='/usr/bin/otool':
                    self.assertEqual(args[1],'-l');return types.SimpleNamespace(stdout=commands.encode())
                return types.SimpleNamespace(stdout=json.dumps(value).encode())
            self.assertTrue(qualify_python(root,'python',runner=fake)['relocated'])
            commands+='cmd LC_LOAD_DYLIB\n name /opt/homebrew/lib/libssl.dylib (offset 24)\n'
            with self.assertRaises((f.SetupError,ValueError)):qualify_python(root,'python',runner=fake)
            commands='cmd LC_RPATH\n path @loader_path/../../outside (offset 12)\n'
            with self.assertRaises(f.SetupError):qualify_python(root,'python',runner=fake)

    def test_final_seals_follow_nested_signing_changes_in_inactive_copy(self):
        from controller.stage_fresh_companion import seal_runtime
        with tempfile.TemporaryDirectory() as temporary:
            builds=Path(temporary).resolve();app=builds/'Candidate.app';root=app/'Contents/Resources/FreshRuntime'
            python=root/'python/bin/python3';python.parent.mkdir(parents=True);python.write_bytes(b'synthetic before nested signing')
            manifest=root/'manifest.json';value={'schema_version':1,'kind':'studio_fresh_runtime','team':'T'*10,'python':'python/bin/python3','files':{'python/bin/python3':f.qualified_file(python)}}
            manifest.write_bytes(f.canonical(value));previous=manifest.read_bytes()
            python.write_bytes(b'synthetic after nested signing');calls=[]
            result=seal_runtime(app,team='T'*10,builds_root=builds,qualifier=lambda root,relative:calls.append((root,relative)))
            self.assertTrue(result['requires_outer_signing']);self.assertFalse(result['activated'])
            self.assertNotEqual(manifest.read_bytes(),previous)
            self.assertEqual(json.loads(manifest.read_bytes())['files']['python/bin/python3'],f.qualified_file(python))
            self.assertEqual(calls,[(root/'python','bin/python3')]);self.assertFalse((builds/'private').exists())
