import argparse
from pathlib import Path
import sys

from .http_server import ControllerHTTPServer
from .service import ControllerError, ControllerService, create_config, load_config


def main():
    parser = argparse.ArgumentParser(description="Private HTTPS controller; no worker actions enabled by default.")
    parser.add_argument("--config", type=Path, required=True)
    parser.add_argument("--init-config", action="store_true")
    parser.add_argument("--state", type=Path)
    parser.add_argument("--cert", type=Path)
    parser.add_argument("--key", type=Path)
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=9443)
    parser.add_argument("--notifications-config", type=Path)
    args = parser.parse_args()
    service = server = None
    try:
        if args.init_config:
            create_config(args.config)
            print("Private controller configuration created; token not displayed.")
            return 0
        if not args.state or not args.cert or not args.key:
            parser.error("--state, --cert and --key are required to serve")
        config = load_config(args.config)
        service = ControllerService(args.state, config["controller_id"])
        if args.notifications_config:
            from .notification_runtime import prepare_notification_runtime
            service.print_notifications = prepare_notification_runtime(service, args.notifications_config)
            service.print_notifications.start()
        server = ControllerHTTPServer((args.bind, args.port), service, config["bearer_token"], args.cert, args.key)
        print("HTTPS controller started. Worker capabilities unavailable until a qualified adapter is attached.", flush=True)
        server.serve_forever(poll_interval=0.2)
    except KeyboardInterrupt:
        return 0
    except (ControllerError, OSError, ValueError):
        print("Controller startup failed; verify private configuration, state, certificate, key and bind settings.", file=sys.stderr)
        return 1
    finally:
        if server:
            server.server_close()
        if service:
            service.close()


if __name__ == "__main__":
    raise SystemExit(main())
