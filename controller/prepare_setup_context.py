"""Prepare one private, sealed setup descriptor for an explicitly selected installation.

No discovery, Keychain access, network, service, database, private TLS key or
printer operation. Existing configuration/remote credentials are read only to
validate their relationship. Only the explicitly selected remote pairing is copied
byte-for-byte into the new private context directory, never into its metadata
descriptor or the app bundle.
"""
import argparse
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import ssl
import stat
import uuid
import unicodedata
from urllib.parse import urlsplit


class SetupContextError(ValueError):
    pass


def reject(code):
    raise SetupContextError(code)


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False, allow_nan=False).encode()


def object_from(raw):
    def pairs(items):
        result = {}
        for key, value in items:
            if key in result:
                reject("duplicate_json_key")
            result[key] = value
        return result
    try:
        value = json.loads(raw, object_pairs_hook=pairs, parse_constant=lambda _: reject("invalid_json"))
        if type(value) is not dict:
            reject("invalid_json")
        return value
    except (UnicodeError, ValueError, TypeError, RecursionError):
        reject("invalid_json")


def exact_path(value):
    if not isinstance(value, (str, Path)):
        reject("invalid_path")
    value = str(value)
    path = Path(value)
    if not path.is_absolute() or os.path.normpath(value) != value or len(value.encode()) > 4096 or "\x00" in value:
        reject("invalid_path")
    try:
        if path.resolve(strict=True) != path:
            reject("path_alias")
    except OSError:
        reject("missing_selected_file")
    return path


def private_directory(path):
    path = exact_path(path)
    info = path.stat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
        reject("private_directory_required")
    return path


def opened_file(path, maximum, private):
    path = exact_path(path)
    if private:
        private_directory(path.parent)
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK)
    try:
        info = os.fstat(descriptor)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or
                info.st_mode & (0o077 if private else 0o022) or not 0 < info.st_size <= maximum):
            reject("unqualified_selected_file")
        return descriptor
    except BaseException:
        os.close(descriptor)
        raise


def read_file(path, maximum=1048576, private=True):
    descriptor = opened_file(path, maximum, private)
    with os.fdopen(descriptor, "rb") as stream:
        raw = stream.read(maximum + 1)
    if not raw or len(raw) > maximum:
        reject("selected_file_limit")
    return raw


def digest_file(path):
    descriptor = opened_file(path, 256 * 1024 * 1024, False)
    value = hashlib.sha256()
    with os.fdopen(descriptor, "rb") as stream:
        total = 0
        while True:
            block = stream.read(65536)
            if not block:
                break
            total += len(block)
            if total > 256 * 1024 * 1024:
                reject("selected_file_limit")
            value.update(block)
    return value.hexdigest()


def sha(raw):
    return hashlib.sha256(raw).hexdigest()


def valid_sha(value):
    return type(value) is str and re.fullmatch(r"[0-9a-f]{64}", value) is not None


def private_ipv4(value):
    if type(value) is not str:
        return False
    try:
        address = ipaddress.IPv4Address(value)
        return str(address) == value and any(address in network for network in
            map(ipaddress.IPv4Network, ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")))
    except ValueError:
        return False


def remote_pairing(value, address, pin, host, serial):
    keys = {"schema_version", "proxy_host", "proxy_port", "username", "secret", "controller_address",
            "controller_certificate_sha256", "printer_host", "printer_serial_sha256"}
    if value.get("schema_version") == 3: keys |= {"relay_username", "relay_secret", "gateway_certificate_pem"}
    if (set(value) != keys or type(value["schema_version"]) is not int or value["schema_version"] not in (1, 2, 3) or
            type(value["proxy_port"]) is not int or value["proxy_port"] not in (443, 8443, 10000) or
            not isinstance(value["username"], str) or re.fullmatch(r"[a-z0-9-]{16,64}", value["username"]) is None or
            not valid_sha(value["secret"]) or value["controller_address"] != address or
            value["controller_certificate_sha256"] != pin or value["printer_host"] != host or
            value["printer_serial_sha256"] != sha(serial.encode())):
        reject("remote_pairing_mismatch")
    if value["schema_version"] == 3:
        if (not isinstance(value['relay_username'],str) or re.fullmatch(r'[a-z0-9-]{16,64}',value['relay_username']) is None or
                not valid_sha(value['relay_secret']) or value['relay_secret']==value['secret'] or value['relay_username']==value['username']):
            reject('independent_relay_credential_required')
        try:
            if 'PRIVATE KEY' in value['gateway_certificate_pem'] or sha(ssl.PEM_cert_to_DER_cert(value['gateway_certificate_pem'])) != pin:
                reject('gateway_certificate_mismatch')
        except (TypeError,ValueError): reject('gateway_certificate_mismatch')
    proxy = value["proxy_host"]
    if (type(proxy) is not str or not 1 <= len(proxy) <= 253 or len(proxy.split(".")) < 2 or
            any(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", item) is None for item in proxy.split(".")) or
            re.search(r"[a-z]", proxy.split(".")[-1]) is None):
        reject("invalid_remote_pairing")
    origin = urlsplit(address)
    try:
        loopback = ipaddress.IPv4Address(origin.hostname or "")
        loopback_ok = str(loopback) == origin.hostname and loopback in ipaddress.IPv4Network("127.0.0.0/8")
    except ValueError:
        loopback_ok = False
    target_ok = private_ipv4(origin.hostname) or loopback_ok
    if (origin.scheme != "https" or origin.username is not None or origin.password is not None or
            origin.path or origin.query or origin.fragment or origin.port is None or not 1024 <= origin.port <= 65535):
        reject("invalid_controller_address")
    if value["schema_version"] >= 2:
        target_ok = target_ok or re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.local", origin.hostname or "") is not None
    if not target_ok:
        reject("unsupported_controller_address")


def prepare(manifest_path, remote_path, output, printer_name=None):
    manifest_path, remote_path = exact_path(manifest_path), exact_path(remote_path)
    manifest_raw = read_file(manifest_path)
    manifest = object_from(manifest_raw)
    if type(manifest.get("schema_version")) is not int or manifest["schema_version"] not in (1, 2, 3, 4):
        reject("unsupported_managed_installation")
    references = {"manifest": {"path": str(manifest_path), "sha256": sha(manifest_raw)}}
    loaded = {}
    for key, name, maximum in (("config", "config", 65536), ("worker", "worker_config", 65536), ("certificate", "cert", 16384)):
        path = exact_path(manifest[name])
        seal = manifest.get("files", {}).get(str(path), {})
        raw = read_file(path, maximum)
        if seal.get("private") is not True or not valid_sha(seal.get("sha256")) or seal["sha256"] != sha(raw):
            reject("managed_seal_changed")
        references[key] = {"path": str(path), "sha256": sha(raw)}
        loaded[key] = raw
    config, worker = object_from(loaded["config"]), object_from(loaded["worker"])
    controller_id = manifest["controller_id"]
    if (type(controller_id) is not str or str(uuid.UUID(controller_id)) != controller_id or
            config.get("controller_id") != controller_id or config.get("api_version") != 1 or
            type(config.get("api_version")) is not int or
            re.fullmatch(r"[A-Za-z0-9_-]{43}", config.get("bearer_token", "")) is None):
        reject("invalid_managed_configuration")
    serial = worker.get("expectedPrinterSerial")
    reports, link = worker.get("reports", {}), worker.get("lan_print", {})
    host = reports.get("host")
    if (type(serial) is not str or re.fullmatch(r"[A-Z0-9]{10,32}", serial) is None or not private_ipv4(host) or
            reports.get("enabled") is not True or link.get("enabled") is not True or
            set(link) != {"enabled", "executable", "executable_sha256", "root"}):
        reject("managed_sender_setup_required")
    helper = exact_path(link["executable"])
    if not helper.is_relative_to(private_directory(link["root"])):
        reject("managed_sender_setup_required")
    helper_sha = digest_file(helper)
    if helper_sha != link["executable_sha256"] or manifest.get("files", {}).get(str(helper), {}).get("sha256") != helper_sha:
        reject("managed_helper_changed")
    references["helper"] = {"path": str(helper), "sha256": helper_sha}
    certificate = loaded["certificate"].decode("ascii")
    if certificate.count("-----BEGIN CERTIFICATE-----") != 1 or certificate.count("-----END CERTIFICATE-----") != 1 or "PRIVATE KEY" in certificate:
        reject("invalid_certificate")
    pin = sha(ssl.PEM_cert_to_DER_cert(certificate))
    if pin != manifest.get("certificate_pin"):
        reject("certificate_pin_changed")
    name = printer_name if printer_name is not None else worker.get("printer_label", "Studio printer")
    if type(name) is not str or not 1 <= len(name) <= 80 or name != name.strip() or any(unicodedata.category(c) in ("Cc", "Cf") for c in name):
        reject("invalid_printer_name")
    port, tls_host = manifest.get("port"), manifest.get("tls_host")
    if type(port) is not int or not 1024 <= port <= 65535 or type(tls_host) is not str:
        reject("invalid_controller_address")
    address = "https://" + tls_host + ":" + str(port)
    remote_raw = read_file(remote_path, 8192)
    remote_pairing(object_from(remote_raw), address, pin, host, serial)
    # Validate the entire selection before creating a private output. The GUI
    # must not depend on a removable-volume staging file at pairing time.
    output = Path(output)
    if not output.is_absolute() or output.exists() or output.is_symlink():
        reject("fresh_output_required")
    if output.parent.resolve(strict=True) != output.parent or os.path.normpath(str(output)) != str(output):
        reject("invalid_output_path")
    remote_copy = output / "Studio Remote Pairing.json"
    references["remote"] = {"path": str(remote_copy), "sha256": sha(remote_raw)}
    context = {"schema_version": 1, "kind": "studio_companion_setup_context", **references,
               "printer": {"name": name, "host": host, "serial": serial}, "controller_address": address,
               "controller_id": controller_id, "certificate_sha256": pin}
    raw = canonical(context)
    if len(raw) > 65536:
        reject("context_limit")
    output.mkdir(mode=0o700)
    # The descriptor is the ready marker: create it only after its sealed copy.
    # Failed partial output remains private evidence; nothing is overwritten.
    def write_new(destination, contents):
        descriptor = os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
        with os.fdopen(descriptor, "wb") as stream:
            stream.write(contents)
            stream.flush()
            os.fsync(stream.fileno())
    write_new(remote_copy, remote_raw)
    destination = output / "Studio Companion Setup.json"
    write_new(destination, raw)
    descriptor = os.open(output, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)
    return destination


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", type=Path, required=True)
    parser.add_argument("--remote-pairing", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--printer-name")
    args = parser.parse_args()
    try:
        result = prepare(args.manifest, args.remote_pairing, args.output, args.printer_name)
        print(json.dumps({"prepared": True, "context": str(result), "network_created": False,
                          "credentials_exported": False, "service_changed": False, "printer_commands": 0}))
    except (OSError, ValueError, TypeError, KeyError, AttributeError, UnicodeError):
        raise SystemExit("setup_context_preparation_failed") from None
