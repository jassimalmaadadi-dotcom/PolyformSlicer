"""Implicit FTPS bound to the selected printer's authenticated MQTT identity."""
from contextlib import contextmanager
import ftplib
import socket
import ssl
import threading
import time


class FTPFailure(OSError):
    def __init__(self, code):
        self.code = code
        super().__init__(code)


class PrinterFTPS(ftplib.FTP):
    """Use one verified control connection and require resumption on every data socket."""

    def __init__(self, host, serial, context, mqtt_leaf, *, dial=socket.create_connection,
                 cancelled=lambda: False, timeout=600):
        super().__init__(encoding="utf-8")
        if not mqtt_leaf or context.verify_mode != ssl.CERT_REQUIRED:
            raise FTPFailure("certificate_rejected")
        self.host, self.serial = host, serial
        self.context, self.leaf = context, mqtt_leaf
        self.dial, self.cancelled = dial, cancelled
        self.deadline = time.monotonic() + timeout
        self.control_lines = 0
        self.aborted = threading.Event()

    def remaining(self):
        budget = self.deadline - time.monotonic()
        if self.cancelled() or self.aborted.is_set():
            raise FTPFailure("cancelled")
        if budget <= 0:
            raise FTPFailure("timeout")
        return min(8, budget)

    def putline(self, line):
        self.sock.settimeout(self.remaining())
        super().putline(line)

    def getline(self):
        self.sock.settimeout(self.remaining())
        self.control_lines += 1
        if self.control_lines > 64:
            raise FTPFailure("protocol_rejected")
        return super().getline()

    def getresp(self):
        self.control_lines = 0
        return super().getresp()

    def secure(self, raw, *, session=None):
        raw.settimeout(self.remaining())
        secured = self.context.wrap_socket(raw, server_hostname=self.serial,
                                           suppress_ragged_eofs=False, session=session)
        if secured.getpeercert(binary_form=True) != self.leaf:
            secured.close()
            raise FTPFailure("certificate_rejected")
        if secured.session_reused != (session is not None):
            secured.close()
            raise FTPFailure("session_not_resumed")
        return secured

    @contextmanager
    def connect_printer(self, access_code):
        try:
            with self.dial((self.host, 990), self.remaining()) as raw:
                self.sock = self.secure(raw)
                self.af = self.sock.family
                self.file = self.sock.makefile("r", encoding=self.encoding)
                try:
                    self.expect(self.getresp(), "220")
                    self.expect(self.sendcmd("USER bblp"), "331")
                    self.expect(self.sendcmd("PASS " + access_code), "230")
                    self.expect(self.sendcmd("PBSZ 0"), "200")
                    self.expect(self.sendcmd("PROT P"), "200")
                    self.expect(self.sendcmd("TYPE I"), "200")
                    yield self
                finally:
                    self.close()
        except ssl.SSLCertVerificationError:
            raise FTPFailure("certificate_rejected") from None

    @staticmethod
    def expect(reply, *codes):
        if reply[:3] not in codes:
            raise FTPFailure("protocol_rejected")
        return reply

    def passive_port(self):
        try:
            reply = self.sendcmd("EPSV")
        except ftplib.error_perm as error:
            if str(error)[:3] not in ("500", "501", "502", "522"):
                raise FTPFailure("protocol_rejected") from None
            _, port = ftplib.parse227(self.sendcmd("PASV"))
        else:
            _, port = ftplib.parse229(reply, self.sock.getpeername())
        if not 1 <= port <= 65535:
            raise FTPFailure("protocol_rejected")
        return port

    @contextmanager
    def protected_data(self, command):
        # Ignore the address encoded by PASV. The only permitted destination
        # is the already selected control peer and the declared passive port.
        port = self.passive_port()
        with self.dial((self.host, port), self.remaining()) as raw:
            self.expect(self.sendcmd(command), "125", "150")
            session = self.sock.session
            if session is None or (not session.id and not session.has_ticket):
                raise FTPFailure("session_not_resumed")
            with self.secure(raw, session=session) as stream:
                yield stream
                stream.settimeout(self.remaining())
                plain = stream.unwrap()  # Both peers must exchange TLS close_notify.
                plain.close()
        self.expect(self.getresp(), "226", "250")

    def receive(self, command, consume, *, maximum):
        count = 0
        with self.protected_data(command) as stream:
            while True:
                stream.settimeout(self.remaining())
                block = stream.recv(65536)
                if not block:
                    break
                count += len(block)
                if count > maximum:
                    raise FTPFailure("integrity_mismatch")
                consume(block)
        return count

    def upload(self, filename, source, count, progress):
        remaining = count
        with self.protected_data("STOR " + filename) as stream:
            while remaining:
                block = source.read(min(65536, remaining))
                if not block:
                    raise FTPFailure("integrity_mismatch")
                stream.settimeout(self.remaining())
                stream.sendall(block)
                remaining -= len(block)
                progress(count - remaining)
        if self.content_size(filename) != count:
            raise FTPFailure("integrity_mismatch")

    def content_size(self, path):
        reply = self.expect(self.sendcmd("SIZE " + path), "213")
        raw = reply[4:]
        if not raw.isascii() or not raw.isdecimal() or len(raw) > 19:
            raise FTPFailure("protocol_rejected")
        return int(raw)

    def require_absent(self, path):
        try:
            self.content_size(path)
        except ftplib.error_perm as error:
            if str(error)[:3] == "550":
                return
            raise FTPFailure("protocol_rejected") from None
        raise FTPFailure("remote_file_exists")

    def delete(self, path):
        self.expect(self.sendcmd("DELE " + path), "250")
