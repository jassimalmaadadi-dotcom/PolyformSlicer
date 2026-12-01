"""Paired HTTPS camera routes; synthetic media only, no decoder or printer."""
import http.client
import json
import unittest
import uuid
from types import SimpleNamespace
import test_controller
from controller.server.camera import CameraError


class SyntheticCamera:
    printer_id = "synthetic-printer"
    def __init__(self):
        self.session = str(uuid.uuid4()); self.calls = []; self.error = None
    def subscribe(self):
        self.calls.append("subscribe")
        return {"session_id": self.session, "printer_id": self.printer_id, "state": "awaiting_frame"}
    def latest(self, session):
        self.calls.append("latest")
        if session != self.session: raise CameraError("camera_session_expired")
        if self.error: raise CameraError(self.error)
        return SimpleNamespace(jpeg=b"\xff\xd8synthetic\xff\xd9", session_id=session,
                               printer_id=self.printer_id, sequence=2, age_ms=100)
    def release(self, session):
        self.calls.append("release"); return session == self.session
    def close(self): pass


class CameraHTTPTests(test_controller.HTTPTests):
    setUp = test_controller.HTTPTests.setUp
    stop = test_controller.HTTPTests.stop
    request = test_controller.HTTPTests.request

    def intent(self, **updates):
        return json.dumps({"controller_id": self.controller_id, "session_id": self.service.session_id,
                           "printer_id": "synthetic-printer", **updates}).encode()

    def test_no_camera_adapter_does_not_enable_a_route_or_actuator(self):
        self.assertFalse(self.service.status()["capabilities"]["camera"])
        self.assertEqual(self.request("POST", "/v1/camera/sessions", self.intent(), {"Content-Type":"application/json"})[0], 409)
        self.assertFalse(any(self.service.status()["capabilities"].values()))

    def test_source_and_authentication_are_checked_before_media_subscription(self):
        media = SyntheticCamera(); self.service.camera = media
        path = "/v1/camera/sessions"; headers = {"Content-Type":"application/json"}
        self.assertEqual(self.request("POST", path, self.intent(), headers, token=False)[0], 401)
        for intent in [self.intent(controller_id=str(uuid.uuid4())), self.intent(session_id=str(uuid.uuid4())),
                       self.intent(printer_id="other"), self.intent(descriptor="/arbitrary/file")]:
            self.assertEqual(self.request("POST", path, intent, headers)[0], 409)
        self.assertEqual(media.calls, [])
        code, body = self.request("POST", path, self.intent(), headers)
        self.assertEqual(code, 201); self.assertEqual(body["session_id"], media.session)
        self.assertEqual(media.calls, ["subscribe"])

    def test_jpeg_is_private_bound_and_stale_media_never_returns_pixels(self):
        media = SyntheticCamera(); self.service.camera = media
        path = "/v1/camera/sessions/" + media.session + "/frame"
        self.assertEqual(self.request("GET", path, token=False)[0], 401)
        self.assertEqual(media.calls, [])
        connection = http.client.HTTPSConnection("127.0.0.1", self.server.server_port, context=self.context, timeout=3)
        connection.request("GET", path, headers={"Authorization":"Bearer " + self.token})
        response = connection.getresponse(); data = response.read(); connection.close()
        self.assertEqual(response.status, 200); self.assertEqual(response.getheader("Content-Type"), "image/jpeg")
        self.assertEqual(response.getheader("Cache-Control"), "no-store")
        self.assertEqual(response.getheader("X-Camera-Session"), media.session)
        self.assertEqual(response.getheader("X-Camera-Printer"), media.printer_id)
        self.assertEqual(response.getheader("X-Camera-Sequence"), "2")
        self.assertTrue(data.startswith(b"\xff\xd8"))
        media.error = "camera_source_changed"
        code, error = self.request("GET", path)
        self.assertEqual(code, 409); self.assertEqual(error["error"]["code"], "camera_source_changed")
        self.assertEqual(self.request("DELETE", path.removesuffix("/frame"))[0], 200)
        self.assertEqual(media.calls, ["latest", "latest", "release"])
        self.assertEqual(self.service.db.execute("SELECT COUNT(*) FROM jobs").fetchone()[0], 0)

if __name__ == "__main__": unittest.main()
