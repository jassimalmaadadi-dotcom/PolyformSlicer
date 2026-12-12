"""Exercise the Windows FTPS implementation with real TLS on loopback only."""
import contextlib
import io
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
import threading
import unittest

from controller.windows.ftps import FTPFailure, PrinterFTPS


class LocalFTPS:
    def __init__(self, certificate, key, *, resume=True):
        self.control_context = self.context(certificate, key)
        self.data_context = self.control_context if resume else self.context(certificate, key)
        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(1)
        self.listener.settimeout(5)
        self.port = self.listener.getsockname()[1]
        self.commands = []
        self.resumed = []
        self.uploaded = bytearray()
        self.error = None
        self.thread = threading.Thread(target=self.serve, daemon=True)

    @staticmethod
    def context(certificate, key):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = context.maximum_version = ssl.TLSVersion.TLSv1_2
        context.load_cert_chain(certificate, key)
        return context

    def serve(self):
        try:
            with self.listener:
                accepted, _ = self.listener.accept()
                with accepted, self.control_context.wrap_socket(accepted, server_side=True) as channel:
                    channel.settimeout(5)
                    self._conversation(channel)
        except (OSError, EOFError) as error:
            self.error = error

    def _conversation(self, channel):
        passive = None
        responses = {"USER": b"331 password needed", "PASS": b"230 logged in",
                     "PBSZ": b"200 PBSZ accepted", "PROT": b"200 protected", "TYPE": b"200 binary"}
        try:
            channel.sendall(b"220 fixture ready\r\n")
            with channel.makefile("rb") as stream:
                for line in stream:
                    command = line.partition(b" ")[0].strip().decode()
                    self.commands.append(command)
                    if command == "EPSV":
                        passive = socket.socket()
                        passive.bind(("127.0.0.1", 0))
                        passive.listen(1)
                        passive.settimeout(5)
                        port = passive.getsockname()[1]
                        channel.sendall(f"229 extended (|||{port}|)\r\n".encode())
                    elif command in ("RETR", "STOR"):
                        channel.sendall(b"150 opening data\r\n")
                        raw, _ = passive.accept()
                        with raw, self.data_context.wrap_socket(raw, server_side=True) as data:
                            data.settimeout(5)
                            self.resumed.append(data.session_reused)
                            if command == "RETR":
                                data.sendall(b"qualified data")
                            else:
                                for block in iter(lambda: data.recv(65536), b""):
                                    self.uploaded.extend(block)
                            data.unwrap().close()
                        passive.close()
                        passive = None
                        channel.sendall(b"226 completed\r\n")
                    elif command == "SIZE":
                        channel.sendall(f"213 {len(self.uploaded)}\r\n".encode())
                    else:
                        channel.sendall(responses[command] + b"\r\n")
        finally:
            if passive is not None:
                passive.close()


class FTPSTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temporary = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.temporary.cleanup)
        path = Path(cls.temporary.name)
        cls.certificate, cls.key = path / "fixture.crt", path / "fixture.key"
        subprocess.run(["openssl", "req", "-new", "-newkey", "rsa:2048", "-x509", "-nodes", "-days", "1",
                        "-subj", "/CN=fixture", "-keyout", str(cls.key), "-out", str(cls.certificate)],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        cls.leaf = ssl.PEM_cert_to_DER_cert(cls.certificate.read_text())

    @contextlib.contextmanager
    def fixture(self, *, resume=True, leaf=None):
        host = LocalFTPS(self.certificate, self.key, resume=resume)
        host.thread.start()
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.check_hostname = False  # Fixture pins the exact leaf, like the printer selection.
        context.minimum_version = context.maximum_version = ssl.TLSVersion.TLSv1_2
        context.load_verify_locations(self.certificate)
        dials = []

        def dial(address, timeout):
            dials.append(address[0])
            self.assertEqual(address[0], "192.168.0.18")
            return socket.create_connection(("127.0.0.1", host.port if address[1] == 990 else address[1]), timeout)

        ftp = PrinterFTPS("192.168.0.18", "FIXTURE", context, self.leaf if leaf is None else leaf, dial=dial)
        try:
            yield host, ftp, dials
        finally:
            host.thread.join(timeout=7)
            self.assertFalse(host.thread.is_alive())

    def test_control_and_data_pin_same_certificate_and_reuse_tls_session(self):
        with self.fixture() as (host, ftp, dials):
            payload = bytearray()
            with ftp.connect_printer("synthetic"):
                size = ftp.receive("RETR demo", payload.extend, maximum=32)
            self.assertEqual((size, bytes(payload)), (14, b"qualified data"))
            self.assertEqual(dials, ["192.168.0.18", "192.168.0.18"])
        self.assertEqual(host.resumed, [True])
        self.assertIsNone(host.error)

    def test_upload_uses_reused_tls_and_verifies_remote_size(self):
        with self.fixture() as (host, ftp, _):
            progress = []
            payload = b"staged bytes"
            with ftp.connect_printer("synthetic"):
                ftp.upload("fixture.3mf", io.BytesIO(payload), len(payload), progress.append)
            self.assertEqual(progress, [len(payload)])
        self.assertEqual(host.resumed, [True])
        self.assertEqual(host.uploaded, payload)
        self.assertIsNone(host.error)

    def test_fresh_tls_on_data_socket_fails_even_with_same_certificate(self):
        with self.fixture(resume=False) as (host, ftp, _):
            payload = bytearray()
            with ftp.connect_printer("synthetic"):
                with self.assertRaisesRegex(FTPFailure, "session_not_resumed"):
                    ftp.receive("RETR demo", payload.extend, maximum=32)
            self.assertEqual(payload, b"")
        self.assertEqual(host.resumed, [False])

    def test_mqtt_leaf_mismatch_refuses_control_before_credentials(self):
        with self.fixture(leaf=b"different authenticated leaf") as (host, ftp, _):
            with self.assertRaisesRegex(FTPFailure, "certificate_rejected"):
                with ftp.connect_printer("synthetic"):
                    self.fail("wrong identity connected")
        self.assertEqual(host.commands, [])
