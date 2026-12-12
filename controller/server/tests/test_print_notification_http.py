"""Paired localhost HTTPS only; fake push provider, no printer or Apple calls."""
import json
import uuid
import test_controller

from controller.server.print_notifications import PrintNotifications, PushResult


class FakePush:
    def __init__(self): self.calls = []
    def send(self, *args): self.calls.append(args); return PushResult("accepted")


class NotificationHTTPTests(test_controller.HTTPTests):
    def intent(self, **changes):
        return json.dumps({"controller_id": self.controller_id, "session_id": self.service.session_id,
            "installation_id": "11111111-1111-4111-8111-111111111111", "device_token": "a" * 64,
            "enabled": True, **changes}).encode()

    def test_push_routes_are_unavailable_without_explicit_setup(self):
        self.assertFalse(self.service.status()["capabilities"]["print_notifications"])
        self.assertEqual(self.request("GET", "/v1/print-notifications")[0], 409)
        self.assertEqual(self.request("POST", "/v1/print-notifications/installations", self.intent(), {"Content-Type": "application/json"})[0], 409)

    def test_registration_requires_pairing_and_current_controller_session(self):
        fake = FakePush()
        self.service.print_notifications = PrintNotifications(self.service.root / "push.sqlite3", printer_key="b" * 64, provider=fake)
        path = "/v1/print-notifications/installations"
        headers = {"Content-Type": "application/json"}
        self.assertEqual(self.request("POST", path, self.intent(), headers, token=False)[0], 401)
        for body in [self.intent(controller_id=str(uuid.uuid4())), self.intent(session_id=str(uuid.uuid4())), self.intent(observation={})]:
            self.assertEqual(self.request("POST", path, body, headers)[0], 409)
        self.assertEqual(self.request("POST", path, self.intent(device_token="bad"), headers)[0], 400)
        code, response = self.request("POST", path, self.intent(), headers)
        self.assertEqual(code, 200); self.assertTrue(response["enabled"])
        code, status = self.request("GET", "/v1/print-notifications")
        self.assertEqual(code, 200); self.assertNotIn("device_token", json.dumps(status)); self.assertNotIn("a" * 64, json.dumps(status))
        self.assertEqual(fake.calls, [], "Registration cannot send a notification")
        self.assertEqual(self.request("DELETE", path + "/11111111-1111-4111-8111-111111111111")[0], 200)
        self.assertEqual(self.service.db.execute("SELECT count(*) FROM jobs").fetchone()[0], 0)

    def test_no_http_route_can_inject_a_print_completion(self):
        self.assertEqual(self.request("POST", "/v1/print-notifications/events", b"{}", {"Content-Type": "application/json"})[0], 404)
