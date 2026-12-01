"""First-install native LAN host. Never constructs a desktop/AX worker.

Launch is an explicit setup action. The sender starts idle; only authenticated,
new owner API requests can admit existing LAN print/storage state machines.
"""
import argparse
import hashlib
import json
import math
import ssl
from pathlib import Path
import sys
import threading
import time
from controller.fresh_install import KIND, Runtime, read_private, require, digest, qualified_file
from .service import ControllerService, load_config, KINDS, utc
from .http_server import ControllerHTTPServer
from .supervised_server import start_lan_print
from .report_stream import MacReportSubscriber, ReportStreamError
from .motion_control import _unique
from .motion_runtime import _text


class NativeControllerService(ControllerService):
    # Where the paired iPad's further printers are kept (controller.further_printers);
    # set once the installation is admitted.
    further_printers_path = None
    further_printers_store = None

    def status(self):
        result = super().status()
        # This identifies the native host process, not a printer observation.
        # No legacy GUI capability or synthetic printer telemetry is granted.
        result['worker'] = {'connected': True, 'heartbeat_age_seconds': 0}
        further_printers = self.further_printers_path is not None or self.further_printers_store is not None
        result['native_companion'] = {'schema_version': 1, 'mode': 'lan', 'desktop_worker': False,
                                      'further_printers': further_printers}
        with self.lock:
            sink = getattr(self, '_native_model_sink', None)
            printer = result.get('printer')
            if sink is not None and sink.has_current_full and sink.printer is not None and printer is sink.printer and (printer.get('identity') or {}).get('serial_sha256') == sink.expected_sha:
                subscription, evidence = sink.model_status()
                if subscription is not None: result['printer_model_subscription'] = subscription
                if evidence is not None: result['printer_model_evidence'] = evidence
        return result


def _finite_report_number(text):
    value = float(text)
    if not math.isfinite(value):
        raise ValueError('native_report_invalid_json')
    return value


class NativeReportSink:
    """Authenticated status only. Never fabricates freshness from rereads."""
    def __init__(self, service, serial, session, expected_sha, camera=None, notifications=None):
        self.service, self.serial, self.session, self.expected_sha = service, serial, session, expected_sha
        self.last_sequence = -1
        self.closed = False
        self.printer = None
        self.camera = camera
        self.notifications = notifications
        self.model_evidence = None
        self.has_current_full = False
        self.model_subscribed_at = utc(time.time())
        with service.lock:
            service._native_model_sink = self
        if camera is not None:
            camera.begin(session, expected_sha)
    def receive(self, raw, receipt):
        require(not self.closed and receipt.session_id == self.session and receipt.serial_sha256 == self.expected_sha and
                receipt.sequence > self.last_sequence and 0 <= time.time() - receipt.received_at <= 15,
                'native_report_identity_changed')
        with self.service.lock:
            require(getattr(self.service, '_native_model_sink', None) is self, 'native_report_identity_changed')
        # One strict interpretation before any report-derived state changes.
        # The decoder retires this sink on a parse error, as for broken JSON.
        value = json.loads(raw, object_pairs_hook=_unique,
            parse_constant=_finite_report_number, parse_float=_finite_report_number)
        if type(value) is not dict:
            raise ValueError('native_report_invalid_json')
        self.last_sequence = receipt.sequence
        self._observe_model(value, receipt)
        report=value.get('print') if type(value) is dict else None
        if type(report) is not dict:return
        # Camera endpoints belong to authenticated report identity, including
        # partial camera-only reports, rather than a caller-supplied media URL.
        if self.camera is not None:self.camera.receive(self.session,report,receipt)
        if (report.get('command') != 'push_status' or type(report.get('msg', 0)) is not int or report.get('msg', 0) not in (0, 1) or 'result' in report or 'gcode_state' not in report):return
        if report.get('msg', 0) == 1 and not self.has_current_full:return
        states={'IDLE':'idle','PREPARE':'preparing','RUNNING':'printing','PAUSE':'paused','FINISH':'finished','FAILED':'failed'}
        state=states.get(report['gcode_state'],'unknown') if type(report['gcode_state']) is str else 'unknown'
        printer={'id':'lan-'+self.expected_sha,'name':'Paired printer','state':state,
                 'observed_at':utc(receipt.received_at),'cloud_connected':None,
                 'identity':{'schema_version':1,'serial_sha256':self.expected_sha,'source':'lan_authenticated_mqtt'}}
        with self.service.lock:
            require(not self.closed and getattr(self.service, '_native_model_sink', None) is self, 'native_report_identity_changed')
            if report.get('command') == 'push_status' and type(report.get('msg', 0)) is int and report.get('msg', 0) == 0 and 'result' not in report:
                self.has_current_full = True
            self.service.worker={'id':'native-reports','seen':self.service.clock(),
                                 'capabilities':{key:False for key in KINDS},'printer':printer}
            self.printer=printer
        if self.notifications is not None:
            self.notifications.receive_shared_report(raw, receipt)
    def _observe_model(self, value, receipt):
        try:
            report = value.get('print', {})
            model = report.get('printer_type') if (type(report) is dict and report.get('command') == 'push_status' and 'result' not in report and type(report.get('msg', 0)) is int and report.get('msg', 0) in (0, 1)) else None
            info = value.get('info', {})
            product = None
            if type(info) is dict and info.get('command') == 'get_version' and type(info.get('module')) is list:
                ota = [m for m in info['module'] if type(m) is dict and m.get('name') == 'ota']
                if len(ota) == 1: product = ota[0].get('product_name')
            if not _text(model): model = None
            if not _text(product): product = None
            if model is None and product is None: return
            with self.service.lock:
                if self.closed or getattr(self.service, '_native_model_sink', None) is not self: return
                restrictions = getattr(self.service, '_unqualified_model_serials', set())
                if model in ('N10', 'N10-V2') or product == 'Bambu Lab H3C':
                    restrictions.add(self.expected_sha)
                    registry = getattr(self.service, 'model_restrictions', None)
                    if registry is not None: registry.remember(self.expected_sha)
                self.service._unqualified_model_serials = restrictions
                if self.model_evidence is not None and (self.model_evidence.get('printer_type') in ('N10', 'N10-V2') or self.model_evidence.get('product_name') == 'Bambu Lab H3C'): return
                if model is None and self.model_evidence is not None and self.model_evidence.get('printer_type') is not None: return
                self.model_evidence = {'session_id': self.session, 'printer_serial_sha256': self.expected_sha,
                    'printer_type': model, 'product_name': product, 'observed_at': utc(receipt.received_at),
                    '_received_at': receipt.received_at, '_received_uptime': receipt.received_uptime}
        except (ValueError, TypeError, OverflowError, AttributeError):
            with self.service.lock: self.model_evidence = None

    def model_status(self):
        if self.closed: return None, None
        subscription = {'session_id': self.session, 'printer_serial_sha256': self.expected_sha, 'subscribed_at': self.model_subscribed_at, 'unqualified_observed': self.expected_sha in getattr(self.service, '_unqualified_model_serials', set()) or (getattr(self.service, 'model_restrictions', None) is not None and self.service.model_restrictions.restricted(self.expected_sha))}
        value = self.model_evidence
        if value is None: return subscription, None
        mono_age = self.service.clock() - value['_received_uptime']
        if mono_age < 0: return subscription, None
        return subscription, {k: v for k, v in value.items() if not k.startswith('_')}

    def disconnect(self):
        self.closed=True
        if self.camera is not None:self.camera.disconnect(self.session)
        if self.notifications is not None:self.notifications.disconnect_shared_report(self.session)
        with self.service.lock:
            if getattr(self.service, '_native_model_sink', None) is self:self.service._native_model_sink=None
            self.model_evidence=None
            if self.service.worker and self.service.worker.get('printer') is self.printer:self.service.worker=None


class NativeReports:
    def __init__(self, service, worker, subscriber=MacReportSubscriber, camera=None, notifications=None):
        serial=worker['expectedPrinterSerial'];link=worker['lan_print']
        self.service,self.serial=service,serial;self.sha=hashlib.sha256(serial.encode()).hexdigest()
        self.subscriber=subscriber(link['executable'],link['executable_sha256'],host=worker['reports']['host'],serial=serial,
            enabled=True,request_initial_status=True,credential_source='keychain',status_refresh_seconds=10,owner_helper=True)
        self.stop=threading.Event();self.thread=None
        self.camera=camera
        self.notifications=notifications
    def start(self):
        def run():
            from .motion_startup import REPORT_TRANSIENT_REASONS
            failures=0
            while not self.stop.is_set():
                reason=None
                try:
                    self.subscriber.run_once(lambda session,sha:
                        NativeReportSink(self.service, self.serial, session, sha, self.camera, self.notifications), cancel=self.stop)
                    reason='report_stream_ended'
                except ReportStreamError as error:reason=error.code
                except Exception:return
                if reason not in REPORT_TRANSIENT_REASONS and reason != 'report_credential_unavailable':return
                if self.stop.wait((1,3,10,30)[min(failures,3)]):return
                failures+=1
        self.thread=threading.Thread(target=run,name='studio-native-reports',daemon=True);self.thread.start()
    def close(self):
        self.stop.set()
        if self.thread is not None:self.thread.join(timeout=10)


def admitted_manifest(path, runtime_factory=Runtime):
    path=Path(path)
    value=json.loads(read_private(path))
    expected={'schema_version','kind','controller_id','certificate_pin','tls_host','bind','port','app','runtime_sha256',
              'state','files','config','worker_config','cert','key','gateway','host','endpoint','remote'}
    require(set(value)==expected and value['schema_version']==1 and value['kind']==KIND,
            'fresh_installation_required')
    runtime=runtime_factory(value['app'])
    require(value['runtime_sha256']==runtime.manifest_hash and value['bind']=='0.0.0.0' and value['port']==9443,
            'runtime_file_changed')
    private=path.parent
    require(path.name=='installation.json' and private.name=='private' and
            Path(value['state'])==private.parent/'state', 'fresh_installation_path_changed')
    for name,file in [('config','controller.json'),('worker_config','worker.json'),('cert','controller.pem'),('key','controller-key.pem'),
                      ('gateway','gateway.json'),('host','host.json'),('endpoint','host.endpoint'),('remote','remote.json')]:
        require(value[name]==str(private/file),'fresh_installation_path_changed')
    require(set(value['files'])=={value[k] for k in ('config','worker_config','cert','key','gateway','host','endpoint','remote')}|{str(runtime.helper)},
            'fresh_installation_seal_changed')
    for source,seal in value['files'].items():
        require(type(seal) is dict and set(seal)=={'sha256','private'},'fresh_installation_seal_changed')
        expected_private=source!=str(runtime.helper)
        require(seal['private'] is expected_private,'fresh_installation_seal_changed')
        observed=digest(read_private(source)) if expected_private else qualified_file(source)
        require(observed==seal['sha256'],'fresh_installation_seal_changed')
    config=load_config(value['config']);worker=json.loads(read_private(value['worker_config']))
    intent=json.loads(read_private(private/'setup-intent.json'))
    require(value['tls_host']==intent['hostname'] and
            digest(ssl.PEM_cert_to_DER_cert(read_private(value['cert']).decode('ascii')))==value['certificate_pin'],
            'fresh_installation_identity_changed')
    require(config['controller_id']==value['controller_id'] and
            worker['lan_print']['executable']==str(runtime.helper) and
            worker['lan_print']['executable_sha256']==runtime.helper_hash,'fresh_installation_identity_changed')
    return value,config,worker


def start_native_notifications(service, private, expected_serial):
    from .notification_runtime import prepare_native_notification_runtime
    runtime = None
    try:
        runtime = prepare_native_notification_runtime(service, private, expected_serial)
        if runtime is not None:
            runtime.start()
            service.print_notifications = runtime
    except Exception:
        if runtime is not None:
            runtime.close()
        print('native_print_notifications_unavailable', file=sys.stderr)


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--manifest',type=Path,required=True)
    parser.add_argument('--role',choices=('controller','relay'),default='controller');args=parser.parse_args()
    service=server=link=jobs=reports=camera=None
    try:
        import os, pwd
        from controller.fresh_install import reject_legacy, legacy_paths
        reject_legacy(legacy_paths(Path(pwd.getpwuid(os.getuid()).pw_dir)))
        manifest,config,worker=admitted_manifest(args.manifest)
        if args.role=='relay':
            # The relay verifies the same signed runtime and private authority
            # seals before opening any carrier; it never constructs a sender.
            import asyncio
            from controller.remote_websocket_connector import run, TerminalConnectorError
            try:asyncio.run(run(Path(manifest['gateway']),Path(manifest['host'])))
            except (TerminalConnectorError,ssl.SSLCertVerificationError,ValueError):
                print('remote_connector_configuration_or_authorization_failed',file=sys.stderr)
                return 0
            return 0
        service=NativeControllerService(manifest['state'],config['controller_id'])
        from controller import further_printers
        service.further_printers_path=Path(manifest['gateway']).parent/further_printers.NAME
        jobs,link=start_lan_print(service,worker)
        start_native_notifications(service, args.manifest.parent, worker['expectedPrinterSerial'])
        server=ControllerHTTPServer((manifest['bind'],manifest['port']),service,config['bearer_token'],manifest['cert'],manifest['key'])
        # No camera is offered from the Mac: its helper has no camera modes. The iPad's own
        # camera reaches the printer's camera port through this Mac's paired link when away,
        # and directly at home. Offering one here would make the iPad choose a route that
        # cannot start (it prefers the companion's camera whenever one is announced).
        reports=NativeReports(service,worker,notifications=service.print_notifications);reports.start()
        server.serve_forever(poll_interval=.2)
        return 0
    except KeyboardInterrupt:return 0
    except Exception:
        # No raw errors, paths, reports or credential material in service logs.
        print('native_companion_startup_failed',file=sys.stderr);return 1
    finally:
        if server is not None:server.server_close()
        if reports is not None:reports.close()
        if camera is not None:camera.close()
        if link is not None:link.shutdown()
        if service is not None and service.printer_storage is not None:service.printer_storage.close()
        if jobs is not None:jobs.close()
        if service is not None:service.close()

if __name__=='__main__':raise SystemExit(main())
