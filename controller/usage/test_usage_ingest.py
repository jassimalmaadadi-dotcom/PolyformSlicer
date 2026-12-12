from contextlib import closing
import email.message
import io
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest
import uuid

from controller.usage.usage_ingest import FLAGS, MAX_BYTES, UsageDatabase, make_handler


class UsageIngestTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.day = 20_000
        self.path = Path(work.name) / "usage.sqlite"
        self.database = UsageDatabase(self.path, today=lambda: self.day)
        self.receipt = str(uuid.uuid4())

    def payload(self, **changes):
        return {"schema": 3, "receipt": self.receipt.upper(), "platform": "ipad", "cohortDay": 20_000,
                **dict.fromkeys(FLAGS, False), **changes}

    def request(self, verb, data, path="/v1/usage"):
        handler_class = make_handler(self.database)
        handler = object.__new__(handler_class)
        handler.path = path
        handler.headers = email.message.Message()
        handler.headers["Content-Type"] = "application/json"
        handler.headers["Content-Length"] = str(len(data))
        handler.rfile = io.BytesIO(data)
        statuses = []
        handler.send_response = statuses.append
        handler.end_headers = lambda: None
        getattr(handler, "do_" + verb)()
        return statuses

    def post(self, data):
        return self.request("POST", json.dumps(data).encode())

    def test_cumulative_submit_dedupes_and_counts_only_eligible_opt_ins(self):
        self.assertEqual(self.post(self.payload(slice=True, sliceAttempt=True)), [204])
        self.assertEqual(self.database.summary()["ipad"]["optedIn"], 1)
        self.assertEqual(self.database.summary()["ipad"]["eligible7"], 0)
        self.day += 7
        self.assertEqual(self.post(self.payload(active7=True, repeatUse=True)), [204])
        self.assertEqual(self.post(self.payload()), [204])
        totals = self.database.summary()["ipad"]
        self.assertEqual((totals["optedIn"], totals["eligible7"], totals["eligible30"]), (1, 1, 0))
        self.assertEqual((totals["slice"], totals["active7"], totals["active30"]), (1, 1, 0))
        self.day += 23
        self.assertEqual(self.post(self.payload(active30=True, repeatUse=True)), [204])
        self.assertEqual(self.database.summary()["ipad"]["eligible30"], 1)
        self.assertEqual(self.database.summary()["ipad"]["active30"], 1)
        with closing(sqlite3.connect(self.path)) as db:
            report = db.execute("SELECT report FROM windows_v3").fetchone()[0]
        self.assertNotIn(self.receipt, report.lower())
        self.assertNotIn("receipt", report)

    def test_unknown_fields_duplicate_keys_invalid_values_and_cohorts_are_rejected(self):
        for changes in ({"address": "synthetic"}, {"slice": 1}, {"schema": True}, {"receipt": "old"},
                        {"cohortDay": 20_001}, {"platform": "iphone", "slice": True}, {"active7": True}):
            with self.subTest(changes=changes):
                self.assertEqual(self.post(self.payload(**changes)), [400])
        self.assertEqual(self.request("POST", b'{"schema":1,"schema":1}'), [400])
        self.assertEqual(self.request("POST", b"x" * (MAX_BYTES + 1)), [400])
        self.assertEqual(self.request("POST", b"{}", "/summary"), [404])
        self.assertEqual(self.database.summary()["ipad"]["optedIn"], 0)

    def test_no_old_local_records_or_impossible_events(self):
        for changes in ({"schema": 1}, {"schema": 2}, {"platform": "iphone", "sliceAttempt": True},
                        {"printStarted": True}, {"slice": True}, {"file": "never"}, {"jobID": 42}):
            with self.subTest(changes=changes):
                self.assertEqual(self.post(self.payload(**changes)), [400])
        self.assertEqual(self.database.summary()["ipad"]["optedIn"], 0)

    def test_separate_funnel_and_closed_day_denominators(self):
        self.assertEqual(self.post(self.payload(computerConnection=True, printAttempt=True)), [204])
        self.day += 7
        self.assertEqual(self.post(self.payload(active7=True, repeatUse=True)), [204])
        d = self.database.summary()["ipad"]
        self.assertEqual([d[k] for k in ("computerConnection","companionConnection","printAttempt","printStarted","closed7")], [1,0,1,0,0])
        self.day += 1
        d = self.database.summary()["ipad"]
        self.assertEqual((d["closed7"], d["returned7"], d["closed30"]), (1,1,0))

    def test_delete_replay_rotation_and_expiry(self):
        self.assertEqual(self.post(self.payload(printStarted=True, printAttempt=True)), [204])
        body = json.dumps({"receipt": self.receipt}).encode()
        self.assertEqual(self.request("DELETE", body), [204])
        self.assertEqual(self.request("DELETE", body), [204])
        self.assertEqual(self.post(self.payload(printStarted=True, printAttempt=True)), [204])
        self.assertEqual(self.database.summary()["ipad"]["optedIn"], 0)
        self.assertEqual(self.post(self.payload(receipt=str(uuid.uuid4()), platform="iphone")), [204])
        self.assertEqual(self.database.summary()["iphone"]["optedIn"], 1)
        self.day += 90
        self.database.purge()
        self.assertEqual(self.database.summary()["iphone"]["optedIn"], 0)
        self.assertEqual(self.post(self.payload()), [400])
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM windows_v3").fetchone()[0], 0)


if __name__ == "__main__":
    unittest.main()
