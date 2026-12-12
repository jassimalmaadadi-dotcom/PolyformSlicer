"""Opt-in preparation, with a separate default-disabled owner-local Send gate."""
import argparse
import errno
import json
import os
from pathlib import Path
import re
import stat
import sys
import threading

from . import print_review
from .http_server import ControllerHTTPServer
from .motion_startup import MotionStartupError, ReportOnlyMotionStartup, report_options
from .service import ControllerError, ControllerService, load_config, parse_json
from .storage import DEFAULT_STORAGE_BUDGET, DEFAULT_FREE_SPACE_RESERVE, StorageError, validate_limits
from .supervisor import SupervisorError, WorkerProcess, WorkerSupervisor
from .bambu_bridge import BambuBridge, BambuBridgeConfigError, parse_config as parse_bambu_bridge_config
from .bridge_print import BridgePrintJobs
from .lan_print import LanPrintError, LanPrintJobs, RACK_REVIEW_HELPER_VERSION, FEED_REVIEW_HELPER_VERSION
from .printer_storage import PrinterStorageOperations, PrinterStorageError
from .printer_link import PrinterLink, PrinterLinkConfigError, launch_config as lan_print_launch_config, parse_config as parse_lan_print_config


def load_worker_config(path):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
        with os.fdopen(fd, "rb") as source:
            info = os.fstat(source.fileno())
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or
                    stat.S_IMODE(info.st_mode) != 0o600 or info.st_nlink != 1 or info.st_size > 4096):
                raise SupervisorError("private_worker_config_required")
            raw = source.read(4097)
            after = os.fstat(source.fileno())
            if (len(raw) > 4096 or (info.st_size, info.st_mtime_ns, info.st_ctime_ns) !=
                    (after.st_size, after.st_mtime_ns, after.st_ctime_ns)):
                raise SupervisorError("invalid_worker_configuration")
            result = parse_json(raw)
        required = {"executable", "application", "executable_sha256", "printer_id", "printer_label"}
        preparation = {"prepare_print_qualified", "stage_root"}
        storage = {"storage_budget_bytes", "free_space_reserve_bytes"}
        adapter_options = {"adapter", "expectedPrinterSerial"}
        review_options = {"review_observation_qualified", "device_recovery_qualified"}
        lamp_options = {"lamp_application", "lamp_control_qualified"}
        send_options = {"supervised_print_qualified", "enrolled_app_instance_id", "supervised_print_authorization_file", "supervised_dispatch_authorize", "paired_print_confirmation"}
        if not required <= set(result) or set(result) - required - preparation - storage - adapter_options - review_options - send_options - lamp_options - {"reports", "motion", "bambu_bridge", "bambu_bridge_print", "lan_print", "camera_h264_qualified_sha256"}:
            raise SupervisorError("invalid_worker_configuration")
        if "bambu_bridge" in result:
            try:
                result["bambu_bridge"] = parse_bambu_bridge_config(result["bambu_bridge"])
            except BambuBridgeConfigError:
                raise SupervisorError("invalid_worker_configuration") from None
        adapter = result.get("adapter", "studio")
        if adapter not in ("studio", "connect"):
            raise SupervisorError("invalid_worker_configuration")
        lamp_qualified = result.get("lamp_control_qualified", False)
        if type(lamp_qualified) is not bool or (lamp_qualified and "lamp_application" not in result):
            raise SupervisorError("invalid_worker_configuration")
        if "lamp_application" in result:
            app = result["lamp_application"]
            if (not isinstance(app, str) or not Path(app).is_absolute() or Path(app).resolve(strict=True) != Path(app) or
                    not Path(app).is_dir() or Path(app).suffix != ".app"):
                raise SupervisorError("invalid_worker_configuration")
        if adapter == "connect":
            if not isinstance(result.get("expectedPrinterSerial"), str) or re.fullmatch(r"[A-Z0-9]{10,32}", result["expectedPrinterSerial"]) is None:
                raise SupervisorError("invalid_worker_configuration")
        elif "expectedPrinterSerial" in result:
            raise SupervisorError("invalid_worker_configuration")
        if set(result) & preparation and not preparation <= set(result):
            raise SupervisorError("invalid_worker_configuration")
        if "prepare_print_qualified" in result and (result["prepare_print_qualified"] is not True or not isinstance(result["stage_root"], str)):
            raise SupervisorError("invalid_worker_configuration")
        recovery = result.get("device_recovery_qualified", False)
        if type(recovery) is not bool or (recovery and adapter != "connect"):
            raise SupervisorError("invalid_worker_configuration")
        review = result.get("review_observation_qualified", False)
        if type(review) is not bool or (review and (adapter != "connect" or result.get("prepare_print_qualified") is not True)):
            raise SupervisorError("invalid_worker_configuration")
        send = result.get("supervised_print_qualified", False)
        authorize = result.get("supervised_dispatch_authorize", False)
        paired = result.get("paired_print_confirmation", False)
        if type(paired) is not bool or (paired and not authorize): raise SupervisorError("invalid_worker_configuration")
        authority_fields = {"enrolled_app_instance_id"} | (set() if paired else {"supervised_print_authorization_file"})
        if (type(send) is not bool or type(authorize) is not bool or
                ((send or authorize) and (adapter != "connect" or not review or result.get("prepare_print_qualified") is not True or not authority_fields <= set(result))) or
                (not send and not authorize and "supervised_print_authorization_file" in result)):
            raise SupervisorError("invalid_worker_configuration")
        if "enrolled_app_instance_id" in result:
            if adapter != "connect" or not review:
                raise SupervisorError("invalid_worker_configuration")
            try: print_review.identifier(result["enrolled_app_instance_id"])
            except print_review.ReviewInvalid: raise SupervisorError("invalid_worker_configuration") from None
        if (send or authorize) and "supervised_print_authorization_file" in result:
            grant_path = result["supervised_print_authorization_file"]
            if not isinstance(grant_path,str) or not Path(grant_path).is_absolute() or Path(grant_path).resolve(strict=True) != Path(grant_path):
                raise SupervisorError("invalid_worker_configuration")
        validate_limits(result.get("storage_budget_bytes", DEFAULT_STORAGE_BUDGET),
                        result.get("free_space_reserve_bytes", DEFAULT_FREE_SPACE_RESERVE))
        report_options(result)
        if "lan_print" in result:
            # Optional LAN printing through the pinned printer-link helper.
            # Absent or enabled=false: nothing is launched and no print can start.
            try:
                result["lan_print"] = parse_lan_print_config(result["lan_print"])
                if result["lan_print"]["enabled"]:
                    reports = result.get("reports")
                    if type(reports) is not dict or reports.get("enabled") is not True:
                        raise PrinterLinkConfigError("invalid_lan_print_printer")
                    lan_print_launch_config(reports.get("host"), result.get("expectedPrinterSerial"), "/")
            except PrinterLinkConfigError:
                raise SupervisorError("invalid_worker_configuration") from None
        if "camera_h264_qualified_sha256" in result:
            pin = result["camera_h264_qualified_sha256"]
            link = result.get("lan_print", {})
            if (adapter != "connect" or type(pin) is not str or re.fullmatch(r"[0-9a-f]{64}", pin) is None or
                    link.get("enabled") is not True or pin != link.get("executable_sha256")):
                raise SupervisorError("invalid_worker_configuration")
        return result
    except MotionStartupError:
        raise SupervisorError("invalid_worker_configuration") from None
    except (OSError, ControllerError, StorageError):
        raise SupervisorError("invalid_worker_configuration") from None


def prepare_camera_registry(service, worker, *, registry_factory=None):
    """Compose idle camera state from the existing report and owner helper.

    This starts no subscriber, helper, credential read or camera connection.
    ReportOnlyMotionStartup owns the sole report stream and feeds this registry
    only after its existing motion sink accepts the authenticated delivery.
    """
    reports = report_options(worker)
    link = worker.get("lan_print")
    if reports is None or type(link) is not dict or link.get("enabled") is not True:
        return None
    # Both pins remain the already configured ones. Camera access belongs to
    # the credential-owning LAN helper, never the separate report-reader binary.
    parse_lan_print_config(link)
    lan_print_launch_config(reports["host"], worker["expectedPrinterSerial"], "/")
    if registry_factory is None:
        from .native_camera import NativeCameraRegistry
        registry_factory = NativeCameraRegistry
    return registry_factory(service, worker, monotonic=service.clock)


def start_lan_print(service, worker):
    """Wire the LAN print ledger and, when enabled, its pinned helper.

    The ledger lives in state/lan-prints.sqlite3, separate from jobs.sqlite3.
    With enabled=false the ledger is kept (GET, void and acknowledge work) but
    every new print and hotend query is refused with lan_print_disabled and no
    helper is launched. The helper never receives a secret from this process.
    """
    import hashlib
    config = worker["lan_print"]
    link = None
    if config["enabled"]:
        link = PrinterLink(config, printer_host=worker["reports"]["host"], serial=worker["expectedPrinterSerial"],
                           artifacts_root=service.artifacts.resolve())
    serial_sha256 = (hashlib.sha256(worker["expectedPrinterSerial"].encode()).hexdigest()
                     if isinstance(worker.get("expectedPrinterSerial"), str) else None)

    def versioned_helper():
        return link is not None and getattr(link, "snapshot", lambda: {})().get("version") in (RACK_REVIEW_HELPER_VERSION, FEED_REVIEW_HELPER_VERSION)

    def a1_version_model():
        if versioned_helper():
            return service.lan_a1_version_printer_type(serial_sha256)
        return None

    def print_model_block():
        if versioned_helper():
            return service.model_write_block(serial_sha256, a1_project=True)
        return service.model_write_block(serial_sha256)

    try:
        jobs = LanPrintJobs(service.root / "lan-prints.sqlite3", link, enabled=config["enabled"],
                            artifact_lookup=service.lan_print_artifact,
                            fence=lambda: print_model_block() or service.lan_print_fence(serial_sha256),
                            controller_id=service.controller_id, session_id=service.session_id,
                            printer_serial_sha256=serial_sha256,
                            mutation_fence=print_model_block,
                            rack_printer_model=lambda: service.lan_rack_printer_model(serial_sha256),
                            rack_fence=lambda: service.lan_print_fence(serial_sha256),
                            feed_identity=lambda: service.lan_feed_identity(serial_sha256),
                            a1_version_printer_type=a1_version_model)
    except LanPrintError:
        raise ControllerError("private_database_required") from None
    service.lan_print = jobs
    try:
        storage = PrinterStorageOperations(service.root / "printer-storage.sqlite3", link, enabled=config["enabled"],
            artifact_lookup=service.lan_print_artifact, artifacts_root=service.artifacts.resolve(),
            controller_id=service.controller_id, session_id=service.session_id, printer_serial_sha256=serial_sha256,
            storage_budget=service.storage, fence=lambda: service.lan_print_fence(serial_sha256) or jobs.fence_code(),
            mutation_fence=lambda: service.model_write_block(serial_sha256))
    except (PrinterStorageError, LanPrintError):
        jobs.close()
        raise ControllerError("private_database_required") from None
    service.printer_storage = storage
    if link is not None:
        link.storage_listener = storage
        link.listener = jobs
        link.start()
    return jobs, link


def supervise(supervisor, stop):
    next_refresh = 0
    while not stop.is_set():
        try:
            if supervisor.service.clock() >= next_refresh:
                supervisor.refresh()
                next_refresh = supervisor.service.clock() + 5
            if not stop.is_set():
                supervisor.reconcile_next()
            if not stop.is_set():
                supervisor.run_next()
            if not stop.is_set():
                supervisor.run_task_control()
        except (ControllerError, SupervisorError):
            supervisor.unavailable("worker_adapter_failed")
        stop.wait(0.2)


def startup_diagnostic(stage, error):
    """Fixed categories only: no token, serial, path or exception text."""
    stages = {"config", "worker_config", "database", "worker", "connect_startup", "lan_print", "report_thread", "https_bind", "worker_thread", "serve"}
    code = "startup_failed"
    if isinstance(error, ControllerError):
        allowed = {"controller_already_running", "private_config_required", "invalid_config",
                   "private_database_required", "private_directory_required", "invalid_json"}
        code = error.code if error.code in allowed else "controller_configuration_failed"
    elif isinstance(error, SupervisorError):
        code = "worker_configuration_failed"
    elif isinstance(error, MotionStartupError):
        code = "report_configuration_failed"
    elif isinstance(error, OSError):
        code = {errno.EADDRINUSE: "address_in_use", errno.EADDRNOTAVAIL: "bind_address_unavailable",
                errno.EACCES: "permission_denied", errno.EPERM: "permission_denied"}.get(error.errno, "os_startup_failed")
    return {"event": "controller_startup_failed", "stage": stage if stage in stages else "unknown", "code": code}


def main():
    parser = argparse.ArgumentParser(description="HTTPS controller with explicit genuine preparation and a separate owner-local supervised Send gate.")
    for name in ("config", "worker-config", "state", "cert", "key"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=9443)
    parser.add_argument("--notifications-config", type=Path)
    args = parser.parse_args()
    service = server = thread = reports = bambu = printer_link = lan_jobs = camera_registry = None
    startup_stage = "config"
    stop = threading.Event()
    try:
        config = load_config(args.config)
        startup_stage = "worker_config"
        worker = load_worker_config(args.worker_config)
        adapter = worker.get("adapter", "studio")
        prepare = worker.get("prepare_print_qualified") is True
        send = worker.get("supervised_print_qualified") is True
        storage_options = {"storage_budget_bytes": worker.get("storage_budget_bytes", DEFAULT_STORAGE_BUDGET),
                           "free_space_reserve_bytes": worker.get("free_space_reserve_bytes", DEFAULT_FREE_SPACE_RESERVE)}
        startup_stage = "database"
        service = ControllerService(args.state, config["controller_id"],
                                    stage_root=worker["stage_root"] if prepare else None, **storage_options)
        if args.notifications_config:
            startup_stage = "print_notifications"
            from .notification_runtime import prepare_notification_runtime
            service.print_notifications = prepare_notification_runtime(service, args.notifications_config,
                expected_serial=worker.get("expectedPrinterSerial"))
            service.print_notifications.start()
        stage_options = {"artifact_root": service.artifacts.resolve(), "stage_root": worker["stage_root"],
                         **storage_options} if prepare else {}
        startup_stage = "worker"
        process = WorkerProcess(worker["executable"], worker["application"], worker["executable_sha256"], adapter=adapter, supervised_send=send, **stage_options)
        lamp_qualified = worker.get("lamp_control_qualified", False)
        lamp_process = WorkerProcess(worker["executable"], worker["lamp_application"], worker["executable_sha256"],
                                     adapter="studio", lamp_control=lamp_qualified) if "lamp_application" in worker else None
        supervisor = WorkerSupervisor(service, process, printer_id=worker["printer_id"],
                                      printer_label=worker["printer_label"], qualified_commands=("refresh_status", "prepare_print", "print") if send else (("refresh_status", "prepare_print") if prepare else ("refresh_status",)), cancel=stop,
                                      adapter=adapter, expected_printer_serial=worker.get("expectedPrinterSerial"),
                                      review_observation_qualified=worker.get("review_observation_qualified", False),
                                      enrolled_app_instance_id=worker.get("enrolled_app_instance_id"),
                                      supervised_print_authorization_file=worker.get("supervised_print_authorization_file"),
                                      supervised_dispatch_authorize=worker.get("supervised_dispatch_authorize", False),
                                      paired_print_confirmation=worker.get("paired_print_confirmation",False),
                                      lamp_process=lamp_process, lamp_control_qualified=lamp_qualified,
                                      device_recovery_qualified=worker.get("device_recovery_qualified", False))
        if adapter == "connect" and prepare:
            startup_stage = "connect_startup"
            supervisor.initialize_connect_session()
        if "bambu_bridge" in worker:
            # Status through Bambu's own library. Print jobs only when the owner
            # enabled bambu_bridge_print; they go through the durable ledger.
            bambu = BambuBridge(worker["bambu_bridge"])
            service.bambu_bridge = bambu
            if worker.get("bambu_bridge_print") is True:
                # The reverse LAN fence reads service.lan_print when called, so it
                # also covers the LAN ledger wired after this one.
                jobs = BridgePrintJobs(service.root / "bridge-prints.sqlite3", bambu, service.artifact_file,
                                       controller_id=service.controller_id, session_id=service.session_id,
                                       fence=service.lan_print_block)
                bambu.print_listener = jobs
                service.bridge_print = jobs
            bambu.start()
        if "lan_print" in worker:
            startup_stage = "lan_print"
            lan_jobs, printer_link = start_lan_print(service, worker)
        startup_stage = "report_thread"
        camera_registry = prepare_camera_registry(service, worker)
        camera_options = {"camera_registry": camera_registry} if camera_registry is not None else {}
        reports = ReportOnlyMotionStartup(service, worker, stop,
            diagnostic=lambda value: print(json.dumps(value, sort_keys=True), file=sys.stderr, flush=True), **camera_options)
        reports.start()
        startup_stage = "https_bind"
        server = ControllerHTTPServer((args.bind, args.port), service, config["bearer_token"], args.cert, args.key,
                                      prepare_existing_print_review=supervisor.prepare_existing_print_review if supervisor.review_observation_qualified else None,
                                      authorize_existing_print_review=supervisor.authorize_existing_print_review if supervisor.supervised_dispatch_authorize else None,
                                      acknowledge_print=supervisor.acknowledge_print, acknowledge_chamber_light=supervisor.acknowledge_chamber_light if lamp_qualified else None,
                                      confirm_existing_print_review=supervisor.confirm_existing_print_review if supervisor.paired_print_confirmation else None)
        startup_stage = "worker_thread"
        thread = threading.Thread(target=supervise, args=(supervisor, stop), name="studio-read-only-worker", daemon=True)
        thread.start()
        motion_enabled = worker.get("motion", {}).get("enabled", False)
        print("HTTPS controller started. Qualified motion is configured; Send requires its separate print authorization." if motion_enabled and send else
              "HTTPS controller started. Qualified motion is configured; Send remains disabled." if motion_enabled else
              "HTTPS controller started. Send requires separate owner-local one-use authorization." if send else
              "HTTPS controller started. Chamber-light control is separately qualified; Send remains disabled." if lamp_qualified else
              "HTTPS controller started. Printer actuation and Send remain disabled.", flush=True)
        startup_stage = "serve"
        server.serve_forever(poll_interval=0.2)
    except KeyboardInterrupt:
        return 0
    except (ControllerError, SupervisorError, OSError, ValueError, TypeError) as error:
        print(json.dumps(startup_diagnostic(startup_stage, error), sort_keys=True), file=sys.stderr, flush=True)
        print("Controller startup failed; verify private configuration and qualified worker build.", file=sys.stderr)
        return 1
    finally:
        stop.set()
        reports_stopped = reports.shutdown() if reports is not None else True
        # Also owns cleanup if report startup failed before returning a manager.
        if camera_registry is not None:
            camera_registry.close()
        if bambu is not None:
            bambu.shutdown()
        if printer_link is not None:
            printer_link.shutdown()
        if thread:
            thread.join(timeout=3)
        if server:
            server.server_close()
        if service and reports_stopped and (thread is None or not thread.is_alive()):
            service.close()
        if lan_jobs is not None and (printer_link is None or printer_link.thread is None or not printer_link.thread.is_alive()):
            lan_jobs.close()
            if service is not None and service.printer_storage is not None:
                service.printer_storage.close()


if __name__ == "__main__":
    raise SystemExit(main())
