"""First-install native LAN host. Never constructs a desktop/AX worker.

Launch is an explicit setup action. The sender starts idle; only authenticated,
new owner API requests can admit existing LAN print/storage state machines.
"""
import argparse
import hashlib
import json
import math
import re
import ssl
from pathlib import Path
import sys
import threading
import time
from controller.fresh_install import KIND, Runtime, read_private, require, digest, qualified_file
from .service import ControllerService, load_config, KINDS, utc
from .http_server import ControllerHandler, ControllerHTTPServer
from .lan_print import RACK_MODELS, H2C_PRODUCT, H2C_CODES, H2CProductIdentity
from .supervised_server import start_lan_print
from .report_stream import MacReportSubscriber, ReportStreamError
from .motion_control import _unique
from .motion_runtime import _text


class NativeControllerHandler(ControllerHandler):
    """Hold through sending the final response byte, including storage downloads."""
    def guarded(self):
        # The updater probes the new controller while the admission fence is held.
        # Device-labeled requests can change pairing history, even on /health.
        if (self.command == 'GET' and self.path in ('/v1/health', '/v1/status') and self.client_address[0] == '127.0.0.1'
                and 'X-Polyform-Device-Class' not in self.headers and 'X-Polyform-Mobile-Session' not in self.headers):
            return self.dispatch()
        from contextlib import ExitStack
        from controller.fresh_transaction import update_activity
        with ExitStack() as stack:
            try:
                stack.enter_context(update_activity(self.server.update_private))
            except (OSError, ValueError):
                return self.respond(503, {'error': {'code': 'update_busy', 'message': 'Companion is updating. Try again shortly.'}})
            return self.dispatch()

    do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = do_OPTIONS = do_HEAD = guarded


class NativeControllerService(ControllerService):
    # Where the paired iPad's further printers are kept (controller.further_printers);
    # set once the installation is admitted.
    further_printers_path = None
    further_printers_store = None

    printer_fleet = None
    printer_contexts = None

    def configure_fleet(self, store, serial, address, name):
        from controller.further_printers import PrinterFleet, primary_member
        self.printer_fleet = PrinterFleet(store, primary_member(serial, address, name), self.session_id, self.clock)
        self.mobile_connections.confirm_device = self.printer_fleet.confirm_device
        try:
            self.printer_fleet.bind_primary()
        except (OSError, ValueError):
            # The sealed primary controller stays available if the separate owner registry is damaged.
            pass

    def fleet_snapshot(self):
        fleet = self.printer_fleet
        if fleet is None:
            return None
        state = self.current_printer_state(fleet.primary['id'])
        try:
            snapshot = fleet.snapshot(state)
            return self.printer_contexts.decorate(snapshot) if self.printer_contexts is not None else snapshot
        except (OSError, ValueError, TypeError):
            return None

    def current_printer_state(self, key):
        with self.lock:
            sink = getattr(self, '_native_model_sink', None)
            if (sink is not None and not sink.closed and sink.has_current_full and sink.printer is not None and
                    sink.expected_sha == key and sink.state_receipt is not None):
                receipt = sink.state_receipt
                if (0 <= self.clock() - receipt.received_uptime < 30 and
                        0 <= self.wall() - receipt.received_at < 30):
                    return sink.printer['state']
        return 'unknown'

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
                lane, jobs = result.get('lan_print'), self.lan_print
                if (subscription is not None and lane is not None and jobs is not None and
                        lane.get('printer_serial_sha256') == sink.expected_sha):
                    if (lane.get('helper') == 'ready' and jobs._feed_review_available(product=True) and
                            self.lan_feed_identity(sink.expected_sha) == H2CProductIdentity(sink.session, True)):
                        lane['h2c_product_review'] = 1
                        lane['h2c_tool_review'] = 1
                    if (evidence is not None and evidence.get('printer_type') in H2C_CODES
                            and jobs._feed_review_available(product=True)):
                        lane['h2c_tool_review'] = 1
                    version_model = jobs._a1_project_model()
                    if version_model is not None:
                        lane['a1_version_printer_type'] = version_model
        fleet = self.fleet_snapshot()
        if fleet is not None:
            result['printer_fleet'] = fleet
        if self.printer_contexts is not None:
            result['secondary_printer_activity'] = self.printer_contexts.activity()
            try:
                self.printer_contexts.recovery.refresh_mac()
            except (ValueError, OSError, TypeError):
                # A damaged local operator request cannot disable ordinary status reads.
                pass
        return result


def _finite_report_number(text):
    value = float(text)
    if not math.isfinite(value):
        raise ValueError('native_report_invalid_json')
    return value


A1_MODELS = {'N1': 'Bambu Lab A1 mini', 'N2S': 'Bambu Lab A1'}


def a1_version_model(info):
    """Return (model code, claims A1 identity) from an authenticated version reply."""
    if (type(info) is not dict or info.get('command') != 'get_version' or
            info.get('result', 'success') != 'success' or type(info.get('module')) is not list):
        return None, False
    modules = info['module']
    ota = [module for module in modules if type(module) is dict and module.get('name') == 'ota']
    boards = [module for module in modules if type(module) is dict and module.get('name') == 'esp32']
    projects = [module.get('project_name') for module in ota + boards if 'project_name' in module]
    claims_a1 = (any(project in A1_MODELS for project in projects if type(project) is str) or
                 any(module.get('product_name') in A1_MODELS.values() for module in ota))
    if not claims_a1 or len(ota) != 1 or len(boards) != 1 or any(type(module) is not dict for module in modules):
        return None, claims_a1
    product = ota[0].get('product_name')
    if boards[0].get('hw_ver') == 'AP05':
        # A1 mini 01.04.00.00 (ha-bambulab #1257) reports both N1 projects
        # instead of an OTA product name. A single project is insufficient.
        if ('product_name' not in ota[0] and projects == ['N1', 'N1'] and
                boards[0].get('product_name', '') in ('', A1_MODELS['N1'])):
            return 'N1', True
        if product == A1_MODELS['N1'] and all(project == 'N1' for project in projects):
            return 'N1', True
        if projects == ['N2S', 'N2S'] and product in (None, A1_MODELS['N2S']):
            return 'N2S', True
    return None, True


def firmware_blocks_print(report):
    """Same force/repair and in-progress fields as StudioFirmwareUpgradeState."""
    state = report.get("upgrade_state", {})
    if type(state) is not dict or any(type(state.get(k, False)) is not bool
                                      for k in ("force_upgrade", "consistency_request")):
        return True
    force = state.get("force_upgrade", False)
    cfg = report.get("cfg", "")
    if type(cfg) is str and cfg and re.fullmatch("[0-9A-Fa-f]+", cfg):
        force = bool(int(cfg[-1], 16) & 4)
    updating = state.get("dis_state") in (2, "2") or state.get("status") in (
        "DOWNLOADING", "FLASHING", "UPGRADE_REQUEST", "PRE_FLASH_START", "PRE_FLASH_SUCCESS")
    return force or state.get("consistency_request", False) or updating


def h2c_version(info):
    """A single authenticated OTA identity. Other modules can describe accessories."""
    if (type(info) is not dict or info.get('command') != 'get_version' or
            info.get('result', 'success') != 'success' or type(info.get('module')) is not list):
        return False
    names = set()
    for module in info['module']:
        if type(module) is not dict or not _text(module.get('name')) or module['name'] in names:
            return False
        names.add(module['name'])
        if module['name'] == 'ota' and module.get('product_name') != H2C_PRODUCT:
            return False
        if module['name'] in ('ota', 'esp32') and (
                module.get('project_name') in (*A1_MODELS, *RACK_MODELS)
                or module.get('product_name', '') not in ('', H2C_PRODUCT)):
            return False
    return 'ota' in names


def h2c_topology(report):
    """Use only one complete report, never a merged inventory or inferred variant."""
    def integer(value):
        if type(value) is str and re.fullmatch('[0-9]{1,19}', value):
            value = int(value)
        if type(value) is not int or not 0 <= value < 2**63:
            raise ValueError()
        return value
    try:
        if ('printer_type' in report or report.get('command') != 'push_status' or 'result' in report
                or type(report.get('msg')) is not int or report['msg'] != 0 or not _text(report['gcode_state'])
                or not re.fullmatch('[0-9a-fA-F]{16}', report['fun']) or not int(report['fun'], 16) & (1 << 60)):
            return False
        device = report['device']
        if 'holder' in device:
            holder = device['holder']
            if type(holder) is not dict or ('stat' in holder and integer(holder['stat']) != 0):
                return False
            # DevNozzleRack V1: info2 bits 1...4 identify the rack (AB = 0).
            # Only older AB reports use the calibration flag alone.
            if 'info2' in holder:
                if integer(holder['info2']) & 30 != 0:
                    return False
            elif type(holder.get('info')) is not int or holder['info'] not in (0, 1):
                return False
        extruder = device['extruder']
        if (integer(extruder['state']) & 15 != 2 or type(extruder['info']) is not list or
                len(extruder['info']) != 2 or {integer(item['id']) for item in extruder['info']} != {0, 1}):
            return False
        nozzles = device['nozzle']['info']
        if type(nozzles) is not list or not 1 <= len(nozzles) <= 18:
            return False
        seen, installed = set(), False
        for nozzle in nozzles:
            position = integer(nozzle['id'])
            if (position in seen or position not in (0, 1) and not 16 <= position <= 31
                    or not _text(nozzle['type']) or type(nozzle['diameter']) is bool):
                return False
            seen.add(position)
            diameter = float(nozzle['diameter'])
            if diameter == 0 and nozzle['type'] == 'N/A':
                continue
            if not 0.1 <= diameter <= 1 or nozzle['type'] == 'N/A':
                return False
            integer(nozzle['stat'])
            installed = True
        return installed
    except (KeyError, TypeError, ValueError, OverflowError):
        return False


class NativeReportSink:
    """Authenticated status only. Never fabricates freshness from rereads."""
    def __init__(self, service, serial, session, expected_sha, camera=None, notifications=None):
        self.service, self.serial, self.session, self.expected_sha = service, serial, session, expected_sha
        self.last_sequence = -1
        self.closed = False
        self.printer = None
        self.state_receipt = self.terminal_receipt = None
        self.camera = camera
        self.notifications = notifications
        self.model_evidence = None
        self.a1_version_code = None
        self.a1_version_claimed = False
        self.a1_version_rejected = False
        self.explicit_model_code = None
        self.a1_version_product = None
        self.a1_product_changed = False
        self.a1_identity_conflict = False
        self.firmware = {}
        self.h2c_claimed = self.h2c_conflict = False
        self.h2c_version_receipt = self.h2c_full_receipt = None
        self.has_current_full = False
        self.rack_identity = None
        self.rack_last_reported_model = None
        self.rack_conflict = False
        self.rack_full_uptime = None
        self.rack_product = None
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
            self.state_receipt = receipt
            if state not in ('idle', 'finished', 'failed'):
                self.terminal_receipt = None
            elif report.get('msg') == 0:
                self.terminal_receipt = receipt
        if self.terminal_receipt is receipt and 0 <= self.service.clock() - receipt.received_uptime < 30:
            inherited = getattr(getattr(self.service, 'printer_contexts', None), 'promoted', None)
            secondary = inherited or (self.service if getattr(self.service, 'printer_parent', None) is not None else None)
            ledger = getattr(secondary, 'lan_print', None)
            if ledger is not None and ledger.printer_serial_sha256 == self.expected_sha and ledger.secondary:
                ledger.observe_secondary_terminal(receipt.received_at)
        if self.notifications is not None:
            self.notifications.receive_shared_report(raw, receipt)
    def _observe_model(self, value, receipt):
        try:
            report = value.get('print', {})
            model = report.get('printer_type') if (type(report) is dict and report.get('command') == 'push_status' and 'result' not in report and type(report.get('msg', 0)) is int and report.get('msg', 0) in (0, 1)) else None
            info = value.get('info', {})
            a1_code, claims_a1 = a1_version_model(info)
            product = None
            if (type(info) is dict and info.get('command') == 'get_version' and
                    info.get('result', 'success') == 'success' and type(info.get('module')) is list):
                ota = [m for m in info['module'] if type(m) is dict and m.get('name') == 'ota']
                if len(ota) == 1: product = ota[0].get('product_name')
            if not _text(model): model = None
            if not _text(product): product = None
            with self.service.lock:
                if self.closed or getattr(self.service, '_native_model_sink', None) is not self: return
                self._observe_h2c(info, report, receipt)
                self._observe_rack_identity(report, model, product, receipt)
                if model is None and product is None and not claims_a1: return
                restrictions = getattr(self.service, '_unqualified_model_serials', set())
                if model in RACK_MODELS or product in RACK_MODELS.values():
                    restrictions.add(self.expected_sha)
                    registry = getattr(self.service, 'model_restrictions', None)
                    if registry is not None: registry.remember(self.expected_sha)
                self.service._unqualified_model_serials = restrictions
                if self.model_evidence is not None and (
                        self.model_evidence.get('printer_type') in RACK_MODELS or self.model_evidence.get('product_name') in RACK_MODELS.values()):
                    # Keep the restriction while allowing a current exact
                    # full report to corroborate an earlier product-only reply.
                    if model not in RACK_MODELS or self.rack_model_status() != RACK_MODELS[model]:
                        return
                self._observe_a1_identity(model, product, a1_code, claims_a1)
                if self.a1_identity_conflict:
                    self.model_evidence = None
                    return
                if model is None and product is None: return
                if model is None and self.model_evidence is not None and self.model_evidence.get('printer_type') is not None: return
                self.model_evidence = {'session_id': self.session, 'printer_serial_sha256': self.expected_sha,
                    'printer_type': model, 'product_name': product, 'observed_at': utc(receipt.received_at),
                    '_received_at': receipt.received_at, '_received_uptime': receipt.received_uptime}
        except (ValueError, TypeError, OverflowError, AttributeError):
            with self.service.lock: self.model_evidence = None

    def _observe_h2c(self, info, report, receipt):
        if type(info) is dict and info.get('command') == 'get_version':
            modules = info.get('module')
            if type(modules) is list and any(type(m) is dict and m.get('name') == 'ota'
                                              and m.get('product_name') == H2C_PRODUCT for m in modules):
                self.h2c_claimed = True
            if h2c_version(info):
                self.h2c_version_receipt = receipt
            else:
                self.h2c_version_receipt = None
                # A failed read is not a contradictory identity. A real
                # conflicting product/code remains blocked until reconnect.
                if info.get("result", "success") == "success":
                    self.h2c_conflict = True
        if type(report) is not dict or report.get('command') != 'push_status':
            return
        if type(report.get('msg', 0)) is int and report.get('msg', 0) == 0 and 'result' not in report:
            self.firmware = {}
        if 'cfg' in report:
            self.firmware['cfg'] = report['cfg']
        if 'upgrade_state' in report:
            state = report['upgrade_state']
            if type(state) is dict and type(self.firmware.get('upgrade_state')) is dict:
                state = {**self.firmware['upgrade_state'], **state}
            self.firmware['upgrade_state'] = state
        if 'printer_type' in report and report['printer_type'] not in H2C_CODES:
            self.h2c_conflict = True
        if type(report.get('msg')) is int and report['msg'] == 0 and 'result' not in report:
            self.h2c_full_receipt = receipt if h2c_topology(report) else None
        elif (type(report.get('msg')) is not int or report['msg'] != 1 or 'result' in report or
              any(k in report for k in ('printer_type', 'ams', 'fun', 'vt_tray', 'vir_slot', 'nozzle_diameter',
                                         'nozzle_type', 'flag3')) or type(report.get('device', {})) is not dict or
              any(k in report.get('device', {}) for k in ('holder', 'extruder', 'nozzle'))):
            self.h2c_full_receipt = None

    def h2c_requires_product_review(self):
        return self.h2c_claimed and (self.h2c_conflict or self.explicit_model_code not in H2C_CODES)

    def firmware_blocks_print(self):
        return firmware_blocks_print(self.firmware)

    def h2c_product_eligible(self):
        if (self.closed or self.h2c_conflict or self.firmware_blocks_print() or self.explicit_model_code is not None or
                self.rack_conflict or self.a1_version_claimed or self.a1_identity_conflict or
                self.a1_product_changed or self.a1_version_product != H2C_PRODUCT or
                self.service._native_model_sink is not self or self.model_evidence is None or
                self.model_evidence.get('product_name') != H2C_PRODUCT or
                self.model_evidence.get('printer_type') is not None):
            return False
        return all(r is not None and r.session_id == self.session and r.serial_sha256 == self.expected_sha
                   and 0 <= self.service.clock() - r.received_uptime <= 30
                   and 0 <= self.service.wall() - r.received_at <= 30
                   for r in (self.h2c_version_receipt, self.h2c_full_receipt))

    def _observe_a1_identity(self, model, product, a1_code, claims_a1):
        if claims_a1:
            self.a1_version_claimed = True
            if a1_code is None:
                self.a1_version_rejected = True
        if a1_code is not None:
            if self.a1_version_code not in (None, a1_code):
                self.a1_identity_conflict = True
            self.a1_version_code = a1_code
        if model is not None:
            previous = self.explicit_model_code
            if previous not in (None, model) and (previous in A1_MODELS or model in A1_MODELS):
                self.a1_identity_conflict = True
            self.explicit_model_code = model
        if product is not None:
            if self.a1_version_product not in (None, product):
                self.a1_product_changed = True
            self.a1_version_product = product
        current = self.a1_version_code or self.explicit_model_code
        if ((self.a1_version_rejected and self.explicit_model_code in A1_MODELS) or
                (self.a1_version_code is not None and self.explicit_model_code not in (None, self.a1_version_code)) or
                (current in A1_MODELS and (self.a1_product_changed or
                 self.a1_version_product not in (None, A1_MODELS[current])))):
            self.a1_identity_conflict = True

    def a1_version_model_status(self):
        """A project-only proof. Keep derived codes out of ordinary model evidence."""
        if (not self.closed and not self.a1_identity_conflict and not self.a1_version_rejected and
                self.explicit_model_code is None):
            return self.a1_version_code
        return None

    def a1_project_requires_version_proof(self):
        return self.a1_version_claimed and self.explicit_model_code is None

    def _observe_rack_identity(self, report, code, product, receipt):
        if product is not None:
            if self.rack_product not in (None, product):
                self.rack_conflict = True
            self.rack_product = product
        if (type(report) is not dict or report.get('command') != 'push_status'
                or 'result' in report or type(report.get('msg', 0)) is not int or report.get('msg', 0) not in (0, 1)):
            return
        if 'printer_type' in report:
            reported_model = RACK_MODELS.get(code, code)
            if self.rack_last_reported_model is not None and reported_model != self.rack_last_reported_model:
                self.rack_conflict = True
            self.rack_last_reported_model = reported_model
        if report.get('msg', 0) == 0 and 'gcode_state' in report:
            model = RACK_MODELS.get(code)
            if model is not None:
                self.rack_identity = model
            self.rack_full_uptime = receipt.received_uptime if model is not None else None

    def rack_model_status(self):
        if (self.closed or self.rack_conflict or self.rack_product not in (None, self.rack_identity)
                or self.rack_full_uptime is None or not 0 <= self.service.clock() - self.rack_full_uptime <= 30):
            return None
        return self.rack_identity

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
        self.thread = threading.Thread(target=self._run, name='studio-native-reports', daemon=True)
        self.thread.start()

    def _run(self):
        from .motion_startup import REPORT_DIAGNOSTIC_REASONS, REPORT_RETRY_BACKOFF, REPORT_TRANSIENT_REASONS
        # Sleep and an interrupted pipe can both invalidate the current receipt.
        # The decoder has already retired that sink. Only a new authenticated
        # subscription and its own full report can reestablish printer status.
        retryable = REPORT_TRANSIENT_REASONS | {
            'report_stream_stale', 'report_stream_truncated', 'report_credential_unavailable',
        }
        failures = 0
        last_diagnostic = None
        while not self.stop.is_set():
            sink = None
            def open_sink(session, serial_hash):
                nonlocal sink
                sink = NativeReportSink(self.service, self.serial, session, serial_hash,
                                        self.camera, self.notifications)
                return sink

            started = time.monotonic()
            try:
                reason = self.subscriber.run_once(open_sink, cancel=self.stop)
            except ReportStreamError as error:
                reason = error.code
            except Exception:
                reason = 'report_source_unavailable'
            if self.stop.is_set():
                return
            if reason not in REPORT_DIAGNOSTIC_REASONS:
                reason = 'report_source_unavailable'
            if sink is not None and sink.has_current_full and time.monotonic() - started >= REPORT_RETRY_BACKOFF[-1]:
                failures = 0
            delay = REPORT_RETRY_BACKOFF[min(failures, len(REPORT_RETRY_BACKOFF) - 1)] if reason in retryable else None
            diagnostic = (reason, delay)
            if diagnostic != last_diagnostic:
                print(json.dumps({'event': 'native_printer_reader', 'code': reason,
                                  'retry_after_seconds': delay}), file=sys.stderr, flush=True)
                last_diagnostic = diagnostic
            if delay is None or self.stop.wait(delay):
                return
            failures += 1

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


def start_printer_contexts(service, private, worker):
    from .printer_contexts import PrinterContexts, mac_reader

    def attach(stack, child, selected):
        config = dict(worker, expectedPrinterSerial=selected['serial'],
                      reports=dict(worker['reports'], host=selected['host']))
        jobs, link = start_lan_print(child, config)
        stack.callback(jobs.close)
        stack.callback(child.printer_storage.close)
        if link is None:
            raise ValueError('printer_link_unavailable')
        stack.callback(link.shutdown)
        reports = NativeReports(child, config)
        stack.callback(reports.close)
        reports.start()

    roster = service.printer_fleet
    contexts = PrinterContexts(service, mac_reader(private, roster.store, roster.primary), attach)
    contexts.recovery.private = private
    return contexts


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
        primary = json.loads(read_private(args.manifest.parent/'setup-intent.json')).get('printer', {})
        name = primary.get('name') if primary.get('serial') == worker['expectedPrinterSerial'] else None
        from controller.remote_access import direct_tag_key
        gateway_scope = direct_tag_key(json.loads(read_private(manifest['gateway']))['secret'])
        service.configure_fleet(further_printers.FileStore(service.further_printers_path, gateway_scope),
                               worker['expectedPrinterSerial'], worker['reports']['host'], name)
        jobs,link=start_lan_print(service,worker)
        start_printer_contexts(service, args.manifest.parent, worker)
        start_native_notifications(service, args.manifest.parent, worker['expectedPrinterSerial'])
        server=ControllerHTTPServer((manifest['bind'],manifest['port']),service,config['bearer_token'],manifest['cert'],manifest['key'])
        server.update_private = args.manifest.parent
        server.RequestHandlerClass = NativeControllerHandler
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
        if service is not None and service.printer_contexts is not None:service.printer_contexts.close()
        if reports is not None:reports.close()
        if camera is not None:camera.close()
        if link is not None:link.shutdown()
        if service is not None and service.printer_storage is not None:service.printer_storage.close()
        if jobs is not None:jobs.close()
        if service is not None:service.close()

if __name__=='__main__':raise SystemExit(main())
