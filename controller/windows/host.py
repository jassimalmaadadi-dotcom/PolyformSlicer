"""Lifecycle for the Windows controller, printer reports and remote carrier."""
import asyncio
from contextlib import ExitStack
from datetime import datetime, timedelta, timezone
from ipaddress import IPv4Address
import hashlib
import http.client
import json
import secrets
import socket
import ssl
import threading
import uuid

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

from controller import further_printers
from controller.server.http_server import ControllerHTTPServer, ControllerHandler
from controller.server.printer_contexts import PrinterContexts, RECORD, enrolled
from controller.server.printer_recovery import promotion_blocked

from . import lan, printer, relay
from .destinations import FurtherPrinterStore
from .pairing import PairingError, canonical, private_ip, valid_printer
from .state import WindowsControllerService
from .update_activity import ActivityGate

PORT = 9443


def new_identity():
    controller = str(uuid.uuid4())
    hostname = "polyform-" + controller[:12] + ".local"
    key = rsa.generate_private_key(public_exponent=65537, key_size=3072)
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, hostname)])
    now = datetime.now(timezone.utc)
    certificate = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
                   .serial_number(x509.random_serial_number()).not_valid_before(now - timedelta(minutes=5))
                   .not_valid_after(now + timedelta(days=825))
                   .add_extension(x509.SubjectAlternativeName([x509.DNSName(hostname), x509.IPAddress(IPv4Address("127.0.0.1"))]), False)
                   .add_extension(x509.BasicConstraints(ca=False, path_length=None), True)
                   .add_extension(x509.KeyUsage(digital_signature=True, content_commitment=False, key_encipherment=True,
                                                data_encipherment=False, key_agreement=False, key_cert_sign=False,
                                                crl_sign=False, encipher_only=None, decipher_only=None), True)
                   .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), False)
                   .sign(key, hashes.SHA256()))
    return {"controller_id": controller, "hostname": hostname, "token": secrets.token_urlsafe(32),
            "certificate": certificate.public_bytes(serialization.Encoding.PEM).decode("ascii"),
            "certificate_pin": certificate.fingerprint(hashes.SHA256()).hex(),
            "key": key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                     serialization.NoEncryption()).decode("ascii"),
            "gateway_user": "studio-win-" + secrets.token_hex(12), "gateway_secret": secrets.token_hex(32),
            "printer": None, "activation": None, "schema_version": 1, "mobile_setup_count": 0}


def pairing_history_complete(state, paired):
    if paired is None:
        return False
    if not state or not state.get("printer"):
        return True
    count = state.get("mobile_setup_count")
    return type(count) is int and 0 <= count <= len(paired)


def setup_data(state):
    item = state["printer"]
    if not valid_printer(item) or state["activation"] is None:
        raise PairingError("setup_failed")
    address = "https://" + state["hostname"] + ":9443"
    activation = state["activation"]
    pin = state["certificate_pin"]
    remote = {"schema_version": 3, "proxy_host": activation["proxy_host"], "proxy_port": 443,
              "username": state["gateway_user"], "secret": state["gateway_secret"],
              "relay_username": activation["app_username"], "relay_secret": activation["app_secret"],
              "gateway_certificate_pem": state["certificate"], "controller_address": address,
              "controller_certificate_sha256": pin, "printer_host": item["host"],
              "printer_serial_sha256": hashlib.sha256(item["serial"].encode()).hexdigest()}
    return canonical({"schema_version": 1, "kind": "studio_setup", "printer": item,
                      "controller": {"schema_version": 1, "address": address, "certificate_pem": state["certificate"],
                                     "certificate_sha256": pin, "token": state["token"]},
                      "remote": remote})


class HealthOnly(ControllerHandler):
    def parse_request(self):
        if not super().parse_request():
            return False
        if (self.client_address[0] != "127.0.0.1" or self.command != "GET" or self.path != "/v1/health"
                or self.headers.get_all("X-Polyform-Device-Class")):
            self.respond(503, {"error": "update_in_progress"})
            return False
        return True


class WindowsHTTPServer(ControllerHTTPServer):
    # A Windows SO_REUSEADDR listener can share a live port. Exclusive use is
    # needed here before the bind, and independent of the database lock.
    allow_reuse_address = False

    def server_bind(self):
        if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
            self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        super().server_bind()

    def process_request_thread(self, request, client_address):
        gate = getattr(self, "update_gate", None)
        if gate is not None and not gate.enter():
            self.slots.release()
            request.close()
            return
        try:
            super().process_request_thread(request, client_address)
        finally:
            if gate is not None:
                gate.leave()

    def verify_request(self, request, client_address):
        return client_address[0] == "127.0.0.1" or private_ip(client_address[0])


class Host:
    def __init__(self, vault, anchors, notify, relay_host=None):
        self.vault, self.anchors, self.notify = vault, anchors, notify
        self.relay_host = relay_host
        self.activity = ActivityGate()
        self.service = None
        self.trial = False
        self.trial_ready = threading.Event()
        self.identity = vault.read("installation")
        if self.identity is not None and self.identity.get("schema_version") != 1:
            raise OSError("invalid_companion_installation")
        self.cancel = threading.Event()
        self.cancel.set()
        self.ready = threading.Event()
        self.lock = threading.RLock()
        self.thread = None
        self.renew_route = False
        self.further_printers_lock = threading.RLock()
        self._desktop_recovery = None

    def prepare_identity(self):
        with self.lock:
            if self.identity is None:
                state = new_identity()
                self._save_identity(state)
            return self.identity

    def _save_identity(self, state):
        with self.further_printers_lock:
            self.vault.write("installation", state)
            self.identity = state

    def _verify_printer(self, selected, progress):
        progress("checking")
        try:
            printer.probe(selected, self.anchors)
        except printer.PrinterRefused:
            raise PairingError("printer_refused") from None
        except (printer.PrinterIdentityRejected, ssl.SSLCertVerificationError):
            raise PairingError("printer_identity_rejected") from None
        except printer.ReportAccessDenied:
            raise PairingError("report_access_denied") from None
        except (OSError, ValueError, EOFError):
            raise PairingError("printer_unreachable") from None

    def _print_printers(self, state, store):
        with self.further_printers_lock:
            if self.identity is not state:
                raise OSError("printer_list_scope_changed")
            primary = state["printer"]
            record = self.vault.read(RECORD)
            if type(record) is dict and record.get("scope") != store.scope:
                return {}  # A previous pairing has no authority in this one.
            return enrolled(record, store.scope, further_printers.primary_member(primary["serial"], primary["host"]),
                            validate_windows=valid_printer)

    def enable_print_files(self, selected, progress, cancelled):
        """Enroll a registered secondary without changing installation credentials or services."""
        with self.lock:
            state = self.identity
            if not state or not state.get("printer") or not valid_printer(selected):
                raise PairingError("needs_printer")
            primary = state["printer"]
            if selected["host"] == primary["host"] or selected["serial"] == primary["serial"]:
                raise PairingError("needs_printer")
            store = self.further_printers(state)
            key = hashlib.sha256(selected["serial"].encode("ascii")).hexdigest()

            def check_member():
                record = store.read_document()
                if (record.get("primary", {}).get("id") != hashlib.sha256(primary["serial"].encode("ascii")).hexdigest()
                        or further_printers.registered(record).get(key, {}).get("host") != selected["host"]):
                    raise PairingError("needs_printer")

            try:
                check_member()
                self._verify_printer(selected, progress)
                with self.further_printers_lock:
                    check_member()
                    printers = self._print_printers(state, store)
                    printers[key] = dict(selected, credential_revision=str(uuid.uuid4()))
                    record = dict(schema_version=1, scope=store.scope, printers=list(printers.values()))
                    enrolled(record, store.scope, further_printers.primary_member(primary["serial"], primary["host"]),
                             validate_windows=valid_printer)
                    if cancelled.is_set():
                        raise PairingError("setup_failed")
                    progress("saving")
                    self.vault.write(RECORD, record)
            except PairingError:
                raise
            except (ValueError, TypeError, OSError):
                raise PairingError("code_not_saved") from None

    def print_file_members(self):
        with self.lock:
            state = self.identity
            if not state or not state.get("printer"):
                return []
            try:
                enrolled = self._print_printers(state, self.further_printers(state))
                return [dict(id=key, host=p["host"], name=p["name"]) for key, p in enrolled.items()]
            except (OSError, ValueError, TypeError):
                return []

    def disable_print_files(self, printer_id, host):
        with self.lock, self.further_printers_lock:
            state = self.identity
            if not state or not state.get("printer"):
                raise PairingError("needs_printer")
            try:
                store = self.further_printers(state)
                printers = self._print_printers(state, store)
                if printers.get(printer_id, {}).get("host") != host:
                    raise PairingError("needs_printer")
                del printers[printer_id]
                self.vault.write(RECORD, dict(schema_version=1, scope=store.scope, printers=list(printers.values())))
            except PairingError:
                raise
            except (OSError, TypeError, ValueError):
                raise PairingError("code_not_saved") from None

    def print_file_recoveries(self):
        recovery = self._desktop_recovery
        return recovery.choices() if recovery is not None and not self.cancel.is_set() else []

    def resolve_print_file_operation(self, item):
        with self.lock:
            recovery = self._desktop_recovery
            if self.cancel.is_set() or recovery is None or not recovery.resolve(item):
                raise PairingError("printer_recovery_required")
            return True

    def configure(self, selected, confirmed, progress, cancelled, *, mobile_handoff=False):
        with self.lock:
            state = self.prepare_identity()
            current = state["printer"]
            if selected is None:
                if current is None:
                    raise PairingError("needs_printer")
                selected = current
            if not valid_printer(selected):
                raise PairingError("needs_printer")
            switching = current is not None and current["serial"] != selected["serial"]
            if switching and not confirmed:
                raise PairingError("needs_switch")
            if switching:
                target = hashlib.sha256(selected["serial"].encode("ascii")).hexdigest()
                if promotion_blocked(self.vault.root / "controller", target):
                    raise PairingError("printer_recovery_required")
            changed = selected != current or state["activation"] is None or self.renew_route
            if changed:
                if selected != current:
                    self._verify_printer(selected, progress)
                if cancelled.is_set():
                    raise PairingError("setup_failed")
                progress("preparing")
                stage = dict(state, printer=selected)
                if current is None:
                    stage["mobile_setup_count"] = 0
                if stage["activation"] is None or self.renew_route:
                    if self.relay_host is None:
                        raise PairingError("setup_failed")
                    try:
                        stage["activation"] = relay.enroll(self.vault, self.relay_host, cancelled)
                    except (OSError, ValueError, EOFError):
                        raise PairingError("setup_failed") from None
                if switching:
                    stage["gateway_secret"] = secrets.token_hex(32)
                    stage["token"] = secrets.token_urlsafe(32)
                    stage["mobile_setup_count"] = 0
                if cancelled.is_set():
                    raise PairingError("setup_failed")
                progress("saving")
                running = switching and self.thread is not None and self.thread.is_alive()
                if running and not self.stop():
                    raise PairingError("setup_failed")
                if switching and (cancelled.is_set() or promotion_blocked(self.vault.root / "controller", target)):
                    if running:
                        self.start()
                    raise PairingError("printer_recovery_required")
                try:
                    self._save_identity(stage)
                    self.renew_route = False
                    self.vault.remove("pending")
                except (OSError, ValueError):
                    if running:
                        self.start()
                    raise PairingError("code_not_saved") from None
            else:
                stage = state
        progress("starting")
        if changed:
            if not self.restart():
                raise PairingError("setup_failed")
        else:
            self.start()
        ready = self.ready.wait(15)
        if cancelled.is_set() or not ready or not self.controller_healthy(stage):
            raise PairingError("setup_failed")
        if mobile_handoff:
            with self.lock:
                if self.identity is not stage:
                    raise PairingError("setup_failed")
                # The v3 receipt has no device class. Count potential handoffs
                # before disclosure, so a dropped receipt cannot imply "unpaired".
                count = stage.get("mobile_setup_count")
                if type(count) is int and 0 <= count < 2:
                    try:
                        self.vault.write("installation", dict(stage, mobile_setup_count=count + 1))
                    except (OSError, ValueError):
                        raise PairingError("code_not_saved") from None
                    # Keep the identity object used by the active scoped store.
                    stage["mobile_setup_count"] = count + 1
        return setup_data(stage)

    @staticmethod
    def controller_healthy(state, *, expected_release=None):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.load_verify_locations(cadata=state["certificate"])
        connection = http.client.HTTPSConnection("127.0.0.1", PORT, timeout=5, context=context)
        try:
            connection.request("GET", "/v1/health", headers={"Authorization": "Bearer " + state["token"]})
            response = connection.getresponse()
            payload = response.read(32769)
            if response.status != 200 or len(payload) > 32768:
                return False
            result = json.loads(payload)
            return (type(result) is dict and result.get("ok") is True
                    and result.get("controller_id") == state["controller_id"]
                    and (expected_release is None or result.get("companion_build") == expected_release))
        except (OSError, ValueError, http.client.HTTPException):
            return False
        finally:
            connection.close()

    def revoke_devices(self):
        with self.lock:
            current = self.identity
            if current is None or current["printer"] is None:
                return
            state = dict(current, token=secrets.token_urlsafe(32), gateway_secret=secrets.token_hex(32),
                         mobile_setup_count=0)
            self._save_identity(state)
            running = not self.cancel.is_set()
        if running and not self.restart():
            raise OSError("companion_still_stopping")

    def saved_device_classes(self):
        # Load even when the user has paused Companion before restarting Windows.
        with self.lock:
            if not self.identity or not self.identity.get("printer"):
                return set()
            try:
                record = self.further_printers(self.identity).read_document()
                return set(record.get("paired_devices", []))
            except (OSError, ValueError):
                return None

    def further_printers(self, state):
        return FurtherPrinterStore(self.vault, state["gateway_secret"], self.further_printers_lock,
                                   active=lambda: self.identity is state,
                                   history_complete=lambda paired: pairing_history_complete(state, paired))

    def start(self):
        with self.lock:
            if self.thread is not None and self.thread.is_alive():
                return
            state = self.identity
            if state is None or state["printer"] is None or state["activation"] is None:
                return
            self.ready = threading.Event()
            self.cancel = threading.Event()
            self.thread = threading.Thread(target=self.serve, args=(state, self.cancel, self.ready),
                                           name="companion-host", daemon=True)
            self.thread.start()

    def stop(self):
        with self.lock:
            self.cancel.set()
            thread = self.thread
        if thread is not None:
            thread.join(timeout=20)
            if thread.is_alive():
                self.notify("failure", "host_stopping")
                return False
        self.notify("running", False)
        return True

    def restart(self):
        if not self.stop():
            return False
        self.start()
        return True

    def _attach_printer(self, lifetime, service, selected):
        from .jobs import WindowsPrinterTransport, attach
        serial_sha = hashlib.sha256(selected["serial"].encode()).hexdigest()
        transport = WindowsPrinterTransport(selected, self.anchors, service.artifacts,
                                            model_fence=lambda *, a1_project: service.model_write_block(serial_sha, a1_project=a1_project),
                                            print_model=lambda: printer.current_print_model_code(service, serial_sha),
                                            rack_model=lambda: service.lan_rack_printer_model(serial_sha))
        lifetime.enter_context(attach(service, selected, transport=transport))

    def _attach_secondary(self, lifetime, service, selected):
        self._attach_printer(lifetime, service, selected)
        stop = threading.Event()
        watcher = threading.Thread(target=printer.reports, args=(service, selected, self.anchors, stop, lambda _: None),
                                   name="companion-printer-reports", daemon=True)
        watcher.start()
        lifetime.callback(watcher.join, 10)
        lifetime.callback(stop.set)

    def serve(self, state, cancelled, ready):
        try:
            from contextlib import suppress
            with ExitStack() as lifetime:
                service = WindowsControllerService(self.vault.root / "controller", state["controller_id"])
                lifetime.callback(service.close)
                destinations = self.further_printers(state)
                service.further_printers_store = destinations
                service.configure_fleet(destinations, state["printer"]["serial"], state["printer"]["host"], state["printer"]["name"])
                self._attach_printer(lifetime, service, state["printer"])
                contexts = PrinterContexts(service, lambda: self._print_printers(state, destinations), self._attach_secondary)
                lifetime.callback(contexts.close)
                self._desktop_recovery = contexts.recovery
                with self.vault.materialize_certificate(state["certificate"], state["key"]) as (certificate, key):
                    server = WindowsHTTPServer(("0.0.0.0", PORT), service, state["token"], certificate, key)
                    server.update_gate = self.activity
                    if self.trial:
                        server.RequestHandlerClass = HealthOnly
                    lifetime.callback(server.server_close)
                    remote_tls = relay.relay_context(certificate, key)
                http = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.2}, daemon=True)
                http.start()
                lifetime.callback(http.join, 2)
                lifetime.callback(server.shutdown)
                if self.trial:
                    self.trial_ready.set()
                    while self.trial:
                        if cancelled.wait(.1):
                            return
                    server.RequestHandlerClass = ControllerHandler
                # A DNS firewall or a disconnected LAN must leave the loopback
                # relay and UI controls available. Report advertisement failure.
                advertised = False
                with suppress(OSError, ValueError):
                    lifetime.enter_context(lan.advertise(state["hostname"], PORT, lan.CONTROLLER_SERVICE,
                                                         state["hostname"].split(".")[0], {}))
                    advertised = True
                self.notify("lan", advertised)
                watcher = threading.Thread(target=printer.reports,
                                           args=(service, state["printer"], self.anchors, cancelled,
                                                 lambda value: self.notify("printer", value)), daemon=True)
                watcher.start()
                lifetime.callback(watcher.join, 2)

                def run_relay():
                    try:
                        asyncio.run(relay.run_carrier(state, remote_tls, cancelled,
                                                      lambda online, gone: self.relay_status(state, online, gone),
                                                      additional_targets=destinations.targets,
                                                      mobile_connections=server.mobile_connections,
                                                      update_gate=self.activity))
                    except (OSError, ValueError):
                        self.notify("relay", False)

                connector = threading.Thread(target=run_relay, daemon=True)
                connector.start()
                self.service = service
                ready.set()
                self.notify("running", True)
                last_connections = None
                last_fleet = last_recoveries = None
                while not cancelled.is_set():
                    connections = server.mobile_connections.snapshot()
                    if connections != last_connections:
                        self.notify("mobile_connections", connections)
                        last_connections = connections
                    fleet = service.fleet_snapshot()
                    if fleet != last_fleet:
                        self.notify("printer_fleet", fleet)
                        last_fleet = fleet
                    recoveries = contexts.recovery.choices()
                    if recoveries != last_recoveries:
                        self.notify("print_file_recoveries", recoveries)
                        last_recoveries = recoveries
                    cancelled.wait(1)
                connector.join(2)
        except Exception:
            self.notify("failure", "host_start_failed")
        finally:
            cancelled.set()
            self.service = None
            self._desktop_recovery = None
            self.notify("print_file_recoveries", [])
            self.notify("printer_fleet", None)
            for name in ("running", "printer", "relay"):
                self.notify(name, False)

    def relay_status(self, state, online, gone):
        if self.identity is not state:
            return
        first = gone and not self.renew_route
        self.renew_route = gone
        self.notify("relay", online)
        if first:
            self.notify("stale_route", True)
