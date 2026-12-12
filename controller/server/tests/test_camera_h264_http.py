"""Direct handler dispatch with in-memory files; no socket/server or helper."""
from email.message import Message
import io
import json
from types import SimpleNamespace
import unittest
import uuid

from controller.server.camera import CameraError
from controller.server.http_server import ControllerHandler


class Media:
    printer_id = 'synthetic-printer'
    h264_live_available = True
    def __init__(self):
        self.session = str(uuid.uuid4()); self.calls = []; self.stream_reads = 0
    def h264_subscribe(self):
        self.calls.append('subscribe')
        return dict(session_id=self.session, printer_id=self.printer_id, state='awaiting_frame')
    def h264_heartbeat(self, session, nonce):
        self.calls.append(('heartbeat', session, nonce))
        return dict(session_id=session, printer_id=self.printer_id, nonce=nonce, server_monotonic=100.)
    def h264_open_stream(self, session):
        if session != self.session: raise CameraError('camera_session_expired')
        self.calls.append(('open', session)); return 'synthetic-stream'
    def h264_next(self, session, stream):
        self.stream_reads += 1
        if self.stream_reads > 1: raise CameraError('camera_source_changed')
        return b'synthetic-framed-record'
    def h264_close_stream(self, session, stream): self.calls.append(('close', session))
    def h264_release(self, session): self.calls.append(('release', session))


class Handler(ControllerHandler):
    def send_response(self, code): self.code = code
    def send_header(self, key, value): self.response_headers[key] = value
    def end_headers(self): pass


class H264HTTPTests(unittest.TestCase):
    def setUp(self):
        self.media = Media()
        self.service = SimpleNamespace(camera=self.media, controller_id=str(uuid.uuid4()), session_id=str(uuid.uuid4()))
    def request(self, method, path, body=None, *, authorized=True, origin=None, writer=None):
        handler = object.__new__(Handler)
        handler.command, handler.path = method, path
        handler.server = SimpleNamespace(service=self.service, token='synthetic-token')
        handler.headers = Message()
        if authorized: handler.headers['Authorization'] = 'Bearer synthetic-token'
        if origin: handler.headers['Origin'] = origin
        data = json.dumps(body).encode() if body is not None else b''
        if body is not None:
            handler.headers['Content-Type'] = 'application/json'
            handler.headers['Content-Length'] = str(len(data))
        handler.rfile = io.BytesIO(data); handler.wfile = writer or io.BytesIO()
        handler.response_headers = {}; handler.code = None; handler.close_connection = False
        handler.dispatch()
        return handler
    def intent(self, **updates):
        return dict(controller_id=self.service.controller_id, session_id=self.service.session_id,
                    printer_id=self.media.printer_id, **updates)

    def test_auth_origin_controller_and_printer_are_checked_before_start(self):
        route = '/v1/camera/h264/sessions'
        self.assertEqual(self.request('POST', route, self.intent(), authorized=False).code, 401)
        self.assertEqual(self.request('POST', route, self.intent(), origin='https://example.invalid').code, 403)
        for key in ('controller_id', 'session_id', 'printer_id'):
            intent = self.intent(); intent[key] = 'other'
            self.assertEqual(self.request('POST', route, intent).code, 409)
        self.assertEqual(self.media.calls, [])
        handler = self.request('POST', route, self.intent())
        self.assertEqual(handler.code, 201)
        self.assertEqual(json.loads(handler.wfile.getvalue())['session_id'], self.media.session)

    def test_unqualified_helper_and_arbitrary_fields_cannot_start(self):
        self.media.h264_live_available = False
        self.assertEqual(self.request('POST', '/v1/camera/h264/sessions', self.intent()).code, 409)
        self.media.h264_live_available = True
        intent = self.intent(); intent['camera_url'] = 'ignored-unsafe-input'
        self.assertEqual(self.request('POST', '/v1/camera/h264/sessions', intent).code, 409)
        self.assertEqual(self.media.calls, [])

    def test_exact_nonce_body_and_no_get_or_heartbeat_subscription(self):
        route = '/v1/camera/h264/sessions/' + self.media.session + '/heartbeat'
        nonce = str(uuid.uuid4())
        self.assertEqual(self.request('POST', route, {'nonce': nonce}, authorized=False).code, 401)
        self.assertEqual(self.request('POST', route, {'nonce': nonce, 'extra': 1}).code, 400)
        handler = self.request('POST', route, {'nonce': nonce})
        self.assertEqual(handler.code, 200)
        self.assertEqual(json.loads(handler.wfile.getvalue())['nonce'], nonce)
        self.assertNotIn('subscribe', self.media.calls)

    def test_stream_is_private_incremental_and_closes_only_this_reader(self):
        route = '/v1/camera/h264/sessions/' + self.media.session + '/stream'
        self.assertEqual(self.request('GET', route, authorized=False).code, 401)
        handler = self.request('GET', route)
        self.assertEqual(handler.code, 200)
        self.assertEqual(handler.response_headers['Content-Type'], 'application/vnd.polyform.camera-h264')
        self.assertEqual(handler.response_headers['Cache-Control'], 'no-store')
        self.assertNotIn('Content-Length', handler.response_headers)
        self.assertEqual(handler.wfile.getvalue(), b'synthetic-framed-record')
        self.assertEqual(self.media.calls[-1], ('close', self.media.session))
        self.assertNotIn('subscribe', self.media.calls)
        self.assertTrue(handler.close_connection)

    def test_broken_reader_still_releases_its_lease_and_delete_is_authenticated(self):
        class Broken(io.BytesIO):
            def write(self, data): raise BrokenPipeError()
        path = '/v1/camera/h264/sessions/' + self.media.session
        self.request('GET', path + '/stream', writer=Broken())
        self.assertEqual(self.media.calls[-1], ('close', self.media.session))
        self.assertEqual(self.request('DELETE', path, authorized=False).code, 401)
        self.assertEqual(self.request('DELETE', path).code, 200)
        self.assertEqual(self.media.calls[-1], ('release', self.media.session))


if __name__ == '__main__': unittest.main()
