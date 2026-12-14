"""HTTPS-only authenticated API. There are deliberately no worker-control routes."""
import http.server
from contextlib import ExitStack
import json
import re
import secrets
import socket
import ssl
import threading
import time

from .archive import MAX_ARTIFACT
from .service import ControllerError, MAX_JSON


class ControllerHTTPServer(http.server.ThreadingHTTPServer):
    daemon_threads = True
    # Responses close their TCP connection. Permit the exact endpoint to return
    # while those closed sockets are in TIME_WAIT; never share a live listener.
    # ControllerService already holds .controller.lock before database startup.
    allow_reuse_address = True
    allow_reuse_port = False

    def __init__(self, address, service, token, certificate, private_key, *, prepare_existing_print_review=None,
                 authorize_existing_print_review=None, acknowledge_chamber_light=None, confirm_existing_print_review=None, acknowledge_print=None):
        self.service, self.token = service, token
        self.mobile_connections = service.mobile_connections
        self.prepare_existing_print_review = prepare_existing_print_review
        self.confirm_existing_print_review = confirm_existing_print_review
        self.authorize_existing_print_review = authorize_existing_print_review
        self.acknowledge_chamber_light = acknowledge_chamber_light
        self.acknowledge_print = acknowledge_print
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.context.minimum_version = ssl.TLSVersion.TLSv1_2
        self.context.load_cert_chain(certificate, private_key)
        self.slots = threading.BoundedSemaphore(4)
        super().__init__(address, ControllerHandler)

    def get_request(self):
        raw, address = super().get_request()
        raw.settimeout(10)
        try:
            return self.context.wrap_socket(raw, server_side=True, do_handshake_on_connect=False), address
        except BaseException:
            raw.close()
            raise

    def process_request(self, request, client_address):
        if not self.slots.acquire(blocking=False):
            request.close()
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self.slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            request.do_handshake()
            super().process_request_thread(request, client_address)
        except (OSError, ssl.SSLError):
            request.close()
        finally:
            self.slots.release()

    def handle_error(self, request, client_address):
        # Never log a request, identity, token, artifact name or raw exception.
        pass


class ControllerHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "StudioController/1"
    sys_version = ""

    def log_message(self, format, *args):
        pass

    def send_error(self, code, message=None, explain=None):
        self.respond(code, {"error": {"code": "invalid_http_request", "message": "Request rejected."}})

    def respond(self, code, body):
        raw = json.dumps(body, allow_nan=False, separators=(",", ":")).encode()
        self.send_response(code)
        grant = getattr(self, "_content_authorized", None)
        if grant is not None and self.command == "GET" and code in (200, 404) and grant():
            self.send_header("X-Polyform-Printer-Scope", grant.key)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        self.wfile.write(raw)

    def authorized(self):
        values = self.headers.get_all("Authorization", [])
        actual = values[0].encode("utf-8") if len(values) == 1 else b""
        expected = ("Bearer " + self.server.token).encode("ascii")
        if not secrets.compare_digest(actual, expected):
            raise ControllerError("unauthorized", 401)

    def camera_provider(self):
        provider = self.server.service.camera
        if provider is None:
            raise ControllerError("camera_unavailable", 409)
        return provider

    def notification_call(self, action):
        provider = self.server.service.print_notifications
        if provider is None:
            raise ControllerError("capability_unavailable", 409)
        from .print_notifications import NotificationError
        try:
            return action(provider)
        except NotificationError as error:
            raise ControllerError(error.code, 400) from None

    def camera_call(self, operation, *args):
        # Camera exceptions expose fixed categories only, never decoder output,
        # paths, upstream media URLs or account information.
        from .camera import CameraError
        try:
            return getattr(self.camera_provider(), operation)(*args)
        except CameraError as error:
            raise ControllerError(error.code, 409) from None

    def camera_frame(self, session_id):
        frame = self.camera_call("latest", session_id)
        self.send_response(200)
        self.send_header("Content-Type", "image/jpeg")
        self.send_header("Content-Length", str(len(frame.jpeg)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Camera-Session", frame.session_id)
        self.send_header("X-Camera-Sequence", str(frame.sequence))
        self.send_header("X-Camera-Age-Ms", str(frame.age_ms))
        self.send_header("X-Camera-Printer", frame.printer_id)
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        self.wfile.write(frame.jpeg)

    def camera_h264_provider(self):
        # Browser origins and arbitrary upstream addresses are never admitted.
        if self.headers.get_all("Origin"):
            raise ControllerError("camera_origin_rejected", 403)
        provider = self.camera_provider()
        if not getattr(provider, "h264_live_available", False):
            raise ControllerError("camera_unavailable", 409)
        return provider

    def camera_h264_call(self, operation, *args):
        from .camera import CameraError
        try:
            return getattr(self.camera_h264_provider(), operation)(*args)
        except CameraError as error:
            raise ControllerError(error.code, 409) from None

    def camera_h264_stream(self, session_id):
        from .camera import CameraError
        provider = self.camera_h264_provider()
        try:
            stream = provider.h264_open_stream(session_id)
        except CameraError as error:
            raise ControllerError(error.code, 409) from None
        try:
            self.send_response(200)
            self.send_header("Content-Type", "application/vnd.polyform.camera-h264")
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Connection", "close")
            self.end_headers()
            self.close_connection = True
            while True:
                packet = provider.h264_next(session_id, stream)
                if packet is not None:
                    self.wfile.write(packet)
                    self.wfile.flush()
        except (CameraError, OSError, ConnectionError):
            # Headers are already sent. A retired stream ends at EOF; never
            # append a JSON HTTP error, media pixels or arbitrary exception.
            pass
        finally:
            try:
                provider.h264_close_stream(session_id, stream)
            except Exception:
                self.close_connection = True

    def length(self, maximum, required=True):
        if self.headers.get_all("Transfer-Encoding"):
            raise ControllerError("transfer_encoding_not_supported")
        values = self.headers.get_all("Content-Length", [])
        if not values and not required:
            return 0
        if not values:
            raise ControllerError("content_length_required", 411)
        if len(values) != 1 or re.fullmatch(r"[0-9]{1,12}", values[0]) is None:
            raise ControllerError("invalid_content_length")
        value = int(values[0])
        if value > maximum:
            raise ControllerError("body_too_large", 413)
        return value

    def read_json(self, count):
        data = bytearray()
        deadline = time.monotonic() + 30
        while len(data) < count:
            if time.monotonic() >= deadline:
                raise ControllerError("body_deadline", 408)
            chunk = self.rfile.read(min(4096, count - len(data)))
            if not chunk:
                raise ControllerError("incomplete_body")
            data.extend(chunk)
        return bytes(data)

    def bridge_print_call(self, action):
        jobs = self.server.service.bridge_print
        if jobs is None:
            raise ControllerError("capability_unavailable", 409)
        from .bridge_print import BridgePrintError
        try:
            return action(jobs)
        except BridgePrintError as error:
            raise ControllerError(error.code, error.status) from None

    def lan_print_call(self, action):
        jobs = self._operation_service.lan_print
        if jobs is None:
            raise ControllerError("lan_print_disabled", 409)
        from .lan_print import LanPrintError
        try:
            return action(jobs)
        except LanPrintError as error:
            raise ControllerError(error.code, error.status) from None

    def further_printers_call(self, *, replacement=None):
        # The paired owner may edit the LAN destinations of the active gateway.
        service = self.server.service
        path = getattr(service, "further_printers_path", None)
        store = getattr(service, "further_printers_store", None)
        if path is None and store is None:
            raise ControllerError("capability_unavailable", 409)
        from controller import further_printers
        try:
            with service.lock:
                fleet = getattr(service, 'printer_fleet', None)
                if fleet is not None:
                    submitted = further_printers.parse(replacement) if replacement is not None else None
                    return further_printers.document(fleet.legacy(submitted))
                if replacement is None:
                    values = store.read() if store is not None else further_printers.read(path)
                else:
                    submitted = further_printers.parse(replacement)
                    previous = store.read() if store is not None else further_printers.read(path)
                    merged = list(dict.fromkeys(previous + submitted))
                    if len(merged) > further_printers.MAX_PRINTERS:
                        raise further_printers.FleetConflict('fleet_limit_reached')
                    if merged != previous:
                        if store is not None:
                            store.write(merged)
                        else:
                            further_printers.write(path, merged)
                    values = submitted
                return further_printers.document(values)
        except further_printers.FleetConflict as error:
            raise ControllerError(str(error), 409) from None
        except (ValueError, TypeError):
            raise ControllerError("invalid_printer_list") from None
        except OSError:
            raise ControllerError("printer_list_unavailable", 503) from None

    def storage_call(self, action):
        provider = self._operation_service.printer_storage
        if provider is None:
            raise ControllerError("storage_disabled", 409)
        from .printer_storage import PrinterStorageError
        try:
            return action(provider)
        except PrinterStorageError as error:
            raise ControllerError(error.code, error.status) from None

    def storage_content(self, operation_id):
        handle, file = self.storage_call(lambda provider: provider.content(operation_id))
        try:
            ranges = self.headers.get_all("Range", [])
            start, end = 0, file["size"] - 1
            if ranges:
                match = re.fullmatch(r"bytes=([0-9]{1,10})-([0-9]{1,10})", ranges[0]) if len(ranges) == 1 else None
                if match is None: raise ControllerError("storage_range_invalid", 416)
                start, end = map(int, match.groups())
                if not (0 <= start <= end < file["size"] and end - start + 1 <= 1 << 20):
                    raise ControllerError("storage_range_invalid", 416)
            self.send_response(206 if ranges else 200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(end - start + 1))
            self.send_header("Accept-Ranges", "bytes")
            if getattr(self, "_content_authorized", None) is not None:
                self.send_header("X-Polyform-Printer-Scope", self._content_authorized.key)
            self.send_header("X-Storage-Operation-ID", operation_id)
            if ranges: self.send_header("Content-Range", f"bytes {start}-{end}/{file['size']}")
            self.send_header("X-Artifact-SHA256", file["sha256"])
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.end_headers()
            handle.seek(start)
            remaining = end - start + 1
            deadline = time.monotonic() + (60 if ranges else 300)
            while remaining:
                check = getattr(self, "_content_authorized", None)
                if check is not None and not check(): raise ConnectionError("download grant expired")
                if time.monotonic() >= deadline: raise ConnectionError("download deadline")
                chunk = handle.read(min(65536, remaining))
                if not chunk: raise ConnectionError("download truncated")
                self.wfile.write(chunk); remaining -= len(chunk)
        finally:
            handle.close()

    def lan_print_body(self, *, required=True):
        count = self.length(MAX_JSON, required=required)
        if count == 0 and not required:
            return None
        if self.headers.get_content_type() != "application/json":
            raise ControllerError("unsupported_content_type", 415)
        from .service import parse_json
        raw = self.read_json(count)
        try:
            return parse_json(raw)
        except ControllerError as error:
            if error.status == 400:
                raise ControllerError("invalid_request") from None   # the LAN print contract's one 400 code
            raise

    def dispatch(self):
        lease = ExitStack()
        try:
            self.authorized()
            service = self._operation_service = self.server.service
            scope = {}
            if self.path.startswith("/v1/printers/"):
                # Resolve only these existing operations. No arbitrary subpaths,
                # primary fallback, artifact endpoints, controls or pairing.
                match = re.fullmatch(r"/v1/printers/([0-9a-f]{64})/(.+)", self.path)
                registry = getattr(service, "printer_contexts", None)
                routes = {
                    "GET": r"status|lan-prints/[0-9a-f-]{36}|printer-storage/operations/[0-9a-f-]{36}(?:/content)?",
                    "POST": (r"lan-prints(?:/nozzle-mapping)?|printer-storage/operations|"
                             r"(?:lan-prints|printer-storage/operations)/[0-9a-f-]{36}/(?:void|acknowledge)"),
                }
                if registry is None or not match or not re.fullmatch(routes.get(self.command, ""), match[2]):
                    raise ControllerError("not_found", 404)
                from .printer_contexts import request_owner
                child, allowed = lease.enter_context(registry.acquire(match[1], request_owner(self.headers)))
                if match[2] == "status":
                    self.length(0, required=False)
                    self._content_authorized = allowed
                    return self.respond(200, allowed.status(child))
                parts = match[2].split("/")
                storage = parts[0] == "printer-storage"
                index = 2 if storage else 1
                if len(parts) > index and parts[index] != "nozzle-mapping":
                    allowed.require("storage" if storage else "print", parts[index],
                                    creating=parts[-1] == "void")
                self._content_authorized = allowed
                self.path = "/v1/" + match[2]
                self._operation_service = child
                scope = {"authorized": allowed}
            if self.command == "GET":
                self.length(0, required=False)
                if self.path in ("/v1/health", "/v1/status"):
                    result = service.health() if self.path == "/v1/health" else service.status()
                    classes = self.headers.get_all("X-Polyform-Device-Class", [])
                    sessions = self.headers.get_all("X-Polyform-Mobile-Session", [])
                    if len(classes) == len(sessions) == 1:
                        confirmed = self.server.mobile_connections.observe(classes[0], sessions[0])
                        fleet = result.get("printer_fleet")
                        if confirmed and fleet is not None and classes[0] not in fleet["paired_devices"]:
                            # This very request may complete the outstanding untyped setup.
                            refreshed = service.fleet_snapshot()
                            if refreshed is not None:
                                result["printer_fleet"] = refreshed
                    if self.path == "/v1/status":
                        result["mobile_connections"] = self.server.mobile_connections.snapshot()
                    self.respond(200, result)
                elif self.path == "/v1/remote/printers":
                    self.respond(200, self.further_printers_call())
                elif re.fullmatch(r"/v1/artifact-transfers/[0-9a-f-]{36}", self.path):
                    self.respond(200, service.transfers().get(self.path.rsplit("/", 1)[1]))
                elif self.path == "/v1/print-notifications":
                    self.respond(200, self.notification_call(lambda provider: provider.status()))
                elif re.fullmatch(r"/v1/camera/sessions/[0-9A-Fa-f-]{36}/frame", self.path):
                    self.camera_frame(self.path.split("/")[4])
                elif re.fullmatch(r"/v1/camera/h264/sessions/[0-9a-f-]{36}/stream", self.path):
                    self.camera_h264_stream(self.path.split("/")[5])
                elif self.path == "/v1/contracts/print-review":
                    self.respond(200, {"schema_version": 1, "review_supported": True,
                                       "dispatch_qualified": False, "acceptance_qualified": False})
                elif re.fullmatch(r"/v1/print-reviews/[0-9A-Fa-f-]{36}", self.path):
                    self.respond(200, {"review": service.get_print_review(self.path.rsplit("/", 1)[1])})
                elif re.fullmatch(r"/v1/task-controls/[0-9A-Fa-f-]{36}", self.path):
                    if service.task_controls is None: raise ControllerError("capability_unavailable",409)
                    self.respond(200,{"control":service.task_controls.get(self.path.rsplit("/",1)[1])})
                elif re.fullmatch(r"/v1/jobs/[0-9A-Fa-f-]{36}", self.path):
                    self.respond(200, {"job": service.get_job(self.path.rsplit("/", 1)[1])})
                elif re.fullmatch(r"/v1/bridge-prints/[0-9a-f-]{36}", self.path):
                    self.respond(200, {"job": self.bridge_print_call(lambda jobs: jobs.get(self.path.rsplit("/", 1)[1]))})
                elif re.fullmatch(r"/v1/printer-storage/operations/[0-9a-f-]{36}/content", self.path):
                    self.storage_content(self.path.split("/")[4])
                elif re.fullmatch(r"/v1/printer-storage/operations/[0-9a-f-]{36}", self.path):
                    self.respond(200, {"operation": self.storage_call(lambda provider: provider.get(self.path.rsplit("/", 1)[1]))})
                elif re.fullmatch(r"/v1/lan-prints/[0-9a-f-]{36}", self.path):
                    self.respond(200, {"job": self.lan_print_call(lambda jobs: jobs.get(self.path.rsplit("/", 1)[1]))})
                else:
                    raise ControllerError("not_found", 404)
            elif self.command == "POST" and self.path == "/v1/print-notifications/installations":
                count = self.length(4096)
                if self.headers.get_content_type() != "application/json":
                    raise ControllerError("unsupported_content_type", 415)
                from .service import parse_json
                intent = parse_json(self.read_json(count))
                if (set(intent) != {"controller_id", "session_id", "installation_id", "device_token", "enabled"}
                        or intent["controller_id"] != service.controller_id or intent["session_id"] != service.session_id):
                    raise ControllerError("notification_session_changed", 409)
                self.respond(200, self.notification_call(lambda provider: provider.register(
                    intent["installation_id"], intent["device_token"], intent["enabled"])))
            elif self.command == "DELETE" and re.fullmatch(r"/v1/print-notifications/installations/[0-9a-f-]{36}", self.path):
                self.length(0, required=False)
                self.notification_call(lambda provider: provider.unregister(self.path.rsplit("/", 1)[1]))
                self.respond(200, {"enabled": False})
            elif self.command == "POST" and re.fullmatch(r"/v1/camera/h264/sessions/[0-9a-f-]{36}/heartbeat", self.path):
                count = self.length(512)
                if self.headers.get_content_type() != "application/json":
                    raise ControllerError("unsupported_content_type", 415)
                from .service import parse_json
                intent = parse_json(self.read_json(count))
                if set(intent) != {"nonce"}:
                    raise ControllerError("invalid_camera_nonce", 400)
                self.respond(200, self.camera_h264_call("h264_heartbeat", self.path.split("/")[5], intent["nonce"]))
            elif self.command == "POST" and self.path in ("/v1/camera/sessions", "/v1/camera/h264/sessions"):
                count = self.length(MAX_JSON)
                if self.headers.get_content_type() != "application/json":
                    raise ControllerError("unsupported_content_type", 415)
                from .service import parse_json
                intent = parse_json(self.read_json(count))
                if (set(intent) != {"controller_id", "session_id", "printer_id"}
                        or intent["controller_id"] != service.controller_id
                        or intent["session_id"] != service.session_id):
                    raise ControllerError("camera_source_changed", 409)
                encoded = self.path == "/v1/camera/h264/sessions"
                provider = self.camera_h264_provider() if encoded else self.camera_provider()
                if intent["printer_id"] != provider.printer_id:
                    raise ControllerError("camera_source_changed", 409)
                self.respond(201, self.camera_h264_call("h264_subscribe") if encoded else self.camera_call("subscribe"))
            elif self.command == "DELETE" and re.fullmatch(r"/v1/camera/h264/sessions/[0-9a-f-]{36}", self.path):
                self.length(0, required=False)
                self.camera_h264_call("h264_release", self.path.split("/")[5])
                self.respond(200, {"released": True})
            elif self.command == "DELETE" and re.fullmatch(r"/v1/camera/sessions/[0-9A-Fa-f-]{36}", self.path):
                self.length(0, required=False)
                self.camera_call("release", self.path.split("/")[4])
                self.respond(200, {"released": True})
            elif self.command == "POST" and self.path == "/v1/print-reviews":
                count = self.length(MAX_JSON)
                if self.headers.get_content_type() != "application/json":
                    raise ControllerError("unsupported_content_type", 415)
                prepare = self.server.prepare_existing_print_review or service.issue_print_review
                prepared = prepare(self.read_json(count))
                # The trusted approved-reference callback returns the full
                # refresh envelope; legacy creation still returns one DTO.
                envelope = {"review", "supervised_print", "readiness_blocker"}
                self.respond(201, prepared if isinstance(prepared, dict) and set(prepared) == envelope else {"review": prepared})
            elif self.command == "POST" and self.path == "/v1/print-authorizations":
                count = self.length(MAX_JSON)
                if self.headers.get_content_type() != "application/json":
                    raise ControllerError("unsupported_content_type", 415)
                authorize = self.server.authorize_existing_print_review
                if authorize is None or not service.supervised_dispatch_authorize:
                    raise ControllerError("capability_unavailable",409)
                self.respond(201, authorize(self.read_json(count)))
            elif self.command == "POST" and self.path == "/v1/print-confirmations":
                count = self.length(MAX_JSON)
                if self.headers.get_content_type() != "application/json":
                    raise ControllerError("unsupported_content_type",415)
                confirm = self.server.confirm_existing_print_review
                if confirm is None or not service.paired_print_confirmation:
                    raise ControllerError("capability_unavailable",409)
                self.respond(201,confirm(self.read_json(count)))
            elif self.command == "POST" and re.fullmatch(r"/v1/jobs/[0-9A-Fa-f-]{36}/chamber-light-acknowledgment", self.path):
                count = self.length(MAX_JSON)
                if self.headers.get_content_type() != "application/json":
                    raise ControllerError("unsupported_content_type", 415)
                acknowledge = self.server.acknowledge_chamber_light
                if acknowledge is None:
                    raise ControllerError("capability_unavailable", 409)
                self.respond(200, acknowledge(self.path.split("/")[3], self.read_json(count)))
            elif self.command == "POST" and re.fullmatch(r"/v1/jobs/[0-9A-Fa-f-]{36}/print-acknowledgment", self.path):
                count = self.length(MAX_JSON)
                if self.headers.get_content_type() != "application/json":
                    raise ControllerError("unsupported_content_type", 415)
                if self.server.acknowledge_print is None:
                    raise ControllerError("capability_unavailable", 409)
                self.respond(200, self.server.acknowledge_print(self.path.split("/")[3], self.read_json(count)))
            elif self.command == "POST" and re.fullmatch(r"/v1/jobs/[0-9A-Fa-f-]{36}/motion-acknowledgment", self.path):
                count = self.length(MAX_JSON)
                if self.headers.get_content_type() != "application/json":
                    raise ControllerError("unsupported_content_type", 415)
                self.respond(200, service.acknowledge_motion(self.path.split("/")[3], self.read_json(count)))
            elif self.command == "POST" and re.fullmatch(r"/v1/jobs/[0-9A-Fa-f-]{36}/reconcile", self.path):
                count = self.length(MAX_JSON)
                if self.headers.get_content_type() != "application/json":
                    raise ControllerError("unsupported_content_type", 415)
                job, pending = service.request_reconciliation(self.path.split("/")[3], self.read_json(count))
                self.respond(202 if pending else 200, {"job": job})
            elif self.command == "POST" and self.path == "/v1/task-controls":
                count=self.length(MAX_JSON)
                if self.headers.get_content_type() != "application/json": raise ControllerError("unsupported_content_type",415)
                if service.task_controls is None: raise ControllerError("capability_unavailable",409)
                control,created=service.task_controls.submit(self.read_json(count))
                self.respond(201 if created else 200,{"control":control})
            elif self.command == "POST" and self.path == "/v1/bridge-prints":
                count = self.length(MAX_JSON)
                if self.headers.get_content_type() != "application/json":
                    raise ControllerError("unsupported_content_type", 415)
                from .service import parse_json
                body = parse_json(self.read_json(count))
                job, created = self.bridge_print_call(lambda jobs: jobs.submit(body))
                self.respond(201 if created else 200, {"job": job})
            elif self.command == "POST" and re.fullmatch(r"/v1/bridge-prints/[0-9a-f-]{36}/acknowledge", self.path):
                self.length(0, required=False)
                self.respond(200, {"job": self.bridge_print_call(lambda jobs: jobs.acknowledge(self.path.split("/")[3]))})
            elif self.command == "POST" and self.path == "/v1/bridge-prints/nozzle-mapping":
                count = self.length(MAX_JSON)
                if self.headers.get_content_type() != "application/json":
                    raise ControllerError("unsupported_content_type", 415)
                from .service import parse_json
                body = parse_json(self.read_json(count))
                self.respond(200, {"mapping": self.bridge_print_call(lambda jobs: jobs.nozzle_mapping(body))})
            elif self.command == "POST" and self.path == "/v1/printer-storage/operations":
                body = self.lan_print_body()
                operation, created = self.storage_call(lambda provider: provider.submit(body, **scope))
                self.respond(201 if created else 200, {"operation": operation})
            elif self.command == "POST" and re.fullmatch(r"/v1/printer-storage/operations/[0-9a-f-]{36}/void", self.path):
                body = self.lan_print_body()
                self.respond(200, self.storage_call(lambda provider: provider.void(self.path.split("/")[4], body, **scope)))
            elif self.command == "POST" and re.fullmatch(r"/v1/printer-storage/operations/[0-9a-f-]{36}/acknowledge", self.path):
                body = self.lan_print_body()
                self.respond(200, {"operation": self.storage_call(lambda provider: provider.acknowledge(self.path.split("/")[4], body))})
            elif self.command == "POST" and self.path == "/v1/lan-prints":
                # Writes the durable record, hands the job to the helper and
                # returns; it never waits for the printer.
                body = self.lan_print_body()
                job, created = self.lan_print_call(lambda jobs: jobs.submit(body, **scope))
                self.respond(202 if created else 200, {"job": job, "created": created})
            elif self.command == "POST" and self.path == "/v1/lan-prints/nozzle-mapping":
                body = self.lan_print_body()
                self.respond(200, {"mapping": self.lan_print_call(lambda jobs: jobs.nozzle_mapping(body))})
            elif self.command == "POST" and re.fullmatch(r"/v1/lan-prints/[0-9a-f-]{36}/void", self.path):
                body = self.lan_print_body(required=False)
                if body is not None and body not in ({}, {"checked": True}):
                    raise ControllerError("invalid_request")
                self.respond(200, self.lan_print_call(lambda jobs: jobs.void(self.path.split("/")[3], **scope)))
            elif self.command == "POST" and re.fullmatch(r"/v1/lan-prints/[0-9a-f-]{36}/acknowledge", self.path):
                body = self.lan_print_body()
                self.respond(200, {"job": self.lan_print_call(lambda jobs: jobs.acknowledge(self.path.split("/")[3], body))})
            elif self.command == "POST" and self.path == "/v1/jobs":
                count = self.length(MAX_JSON)
                if self.headers.get_content_type() != "application/json":
                    raise ControllerError("unsupported_content_type", 415)
                job, created = service.submit(self.read_json(count))
                self.respond(201 if created else 200, {"job": job})
            elif self.command == "POST" and re.fullmatch(r"/v1/artifact-transfers/[0-9a-f-]{36}", self.path):
                self.respond(200, service.transfers().begin(self.path.rsplit("/", 1)[1], self.lan_print_body()))
            elif self.command == "POST" and re.fullmatch(r"/v1/artifact-transfers/[0-9a-f-]{36}/(?:complete|cancel)", self.path):
                self.length(0, required=False)
                identifier, action = self.path.split("/")[3:5]
                result = service.transfers().complete(identifier) if action == "complete" else service.transfers().cancel(identifier)
                self.respond(200, result)
            elif self.command == "PUT" and self.path == "/v1/remote/fleet":
                from controller.further_printers import FleetConflict
                fleet = getattr(service, "printer_fleet", None)
                if fleet is None:
                    raise ControllerError("capability_unavailable", 409)
                count = self.length(16384)
                if self.headers.get_content_type() != "application/json":
                    raise ControllerError("unsupported_content_type", 415)
                from .service import parse_json
                body = parse_json(self.read_json(count))
                try:
                    with service.lock:
                        result = fleet.publish(body)
                except FleetConflict as error:
                    raise ControllerError(str(error), 409) from None
                except (ValueError, TypeError):
                    raise ControllerError("invalid_printer_list") from None
                except OSError:
                    raise ControllerError("printer_list_unavailable", 503) from None
                self.server.mobile_connections.observe(body["device_class"], body["session_id"])
                self.respond(200, result)
            elif self.command == "PUT" and self.path == "/v1/remote/printers":
                count = self.length(4096)
                if self.headers.get_content_type() != "application/json":
                    raise ControllerError("unsupported_content_type", 415)
                from .service import parse_json
                body = parse_json(self.read_json(count))
                self.respond(200, self.further_printers_call(replacement=body))
            elif self.command == "PUT" and re.fullmatch(r"/v1/artifact-transfers/[0-9a-f-]{36}/chunks/[0-9]{1,10}", self.path):
                from .artifact_transfers import CHUNK_BYTES
                count = self.length(CHUNK_BYTES)
                hashes = self.headers.get_all("X-Chunk-SHA256", [])
                if self.headers.get_content_type() != "application/octet-stream" or len(hashes) != 1:
                    raise ControllerError("transfer_chunk_headers", 400)
                parts = self.path.split("/")
                self.respond(200, service.transfers().put(parts[3], int(parts[5]), hashes[0], count, self.rfile))
            elif self.command == "PUT" and re.fullmatch(r"/v1/artifacts/[0-9A-Fa-f-]{36}", self.path):
                count = self.length(MAX_ARTIFACT)
                if self.headers.get_content_type() != "application/octet-stream":
                    raise ControllerError("unsupported_content_type", 415)
                hashes = self.headers.get_all("X-Artifact-SHA256", [])
                if len(hashes) != 1:
                    raise ControllerError("artifact_digest_required")
                artifact, created = service.upload(self.path.rsplit("/", 1)[1], hashes[0], count, self.rfile)
                self.respond(201 if created else 200, artifact)
            else:
                raise ControllerError("not_found", 404)
        except ControllerError as error:
            self.respond(error.status, {"error": {"code": error.code, "message": "Request rejected."}})
        except (TimeoutError, socket.timeout):
            self.respond(408, {"error": {"code": "request_timeout", "message": "Request timed out."}})
        except (ConnectionError, ssl.SSLError):
            self.close_connection = True
        except Exception:
            self.respond(500, {"error": {"code": "internal_error", "message": "Request failed."}})
        finally:
            lease.close()

    do_GET = dispatch
    do_POST = dispatch
    do_PUT = dispatch
    do_DELETE = dispatch
    do_PATCH = dispatch
    do_OPTIONS = dispatch
    do_HEAD = dispatch
