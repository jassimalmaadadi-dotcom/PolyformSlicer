"""Staged usage aggregation. The listener binds to loopback and emits no access logs."""

import argparse
from contextlib import closing, contextmanager
import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import sqlite3
import time
import uuid

LIFETIME_DAYS = 90
MAX_BYTES = 2048
FLAGS = ("sliceAttempt", "computerConnection", "printAttempt", "slice", "localConnection", "companionConnection", "printStarted", "repeatUse", "active7", "active30")
PLATFORMS = ("ipad", "iphone")
FIELDS = {"schema", "receipt", "platform", "cohortDay", *FLAGS}


def utc_day():
    return int(time.time() // 86400)


def receipt_digest(value):
    if not isinstance(value, str) or len(value) != 36:
        raise ValueError("invalid receipt")
    receipt = uuid.UUID(value)
    if receipt.version != 4 or str(receipt) != value.lower():
        raise ValueError("invalid receipt")
    return hashlib.sha256(receipt.bytes).digest()


def unique_object(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate field")
    return result


class UsageDatabase:
    def __init__(self, path, today=utc_day):
        self.path = path
        self.today = today
        with self.connection() as db:
            db.execute("""CREATE TABLE IF NOT EXISTS windows_v3 (
                receipt BLOB PRIMARY KEY, expires INTEGER NOT NULL, report TEXT
            )""")

    @contextmanager
    def connection(self):
        with closing(sqlite3.connect(self.path, timeout=5)) as db, db:
            db.execute("PRAGMA secure_delete = ON")
            yield db

    def purge(self):
        with self.connection() as db:
            db.execute("DELETE FROM windows_v3 WHERE expires <= ?", (self.today(),))

    def accept(self, payload):
        if not isinstance(payload, dict) or payload.keys() != FIELDS:
            raise ValueError("invalid fields")
        if type(payload["schema"]) is not int or payload["schema"] != 3:
            raise ValueError("invalid schema")
        day = payload["cohortDay"]
        today = self.today()
        if type(day) is not int or not 0 <= today - day < LIFETIME_DAYS:
            raise ValueError("invalid cohort")
        platform = payload["platform"]
        if platform not in PLATFORMS or any(type(payload[flag]) is not bool for flag in FLAGS):
            raise ValueError("invalid values")
        if ((platform == "iphone" and (payload["slice"] or payload["sliceAttempt"]))
                or (payload["slice"] and not payload["sliceAttempt"])
                or (payload["printStarted"] and not payload["printAttempt"])
                or (payload["repeatUse"] and today <= day)
                or (payload["active7"] and (today < day + 7 or not payload["repeatUse"]))
                or (payload["active30"] and (today < day + 30 or not payload["repeatUse"]))):
            raise ValueError("invalid milestone")
        key = receipt_digest(payload["receipt"])
        report = {field: payload[field] for field in FIELDS - {"receipt", "schema"}}
        with self.connection() as db:
            db.execute("BEGIN IMMEDIATE")
            db.execute("DELETE FROM windows_v3 WHERE expires <= ?", (today,))
            existing = db.execute("SELECT report FROM windows_v3 WHERE receipt = ?", (key,)).fetchone()
            if existing:
                if existing[0] is None:
                    return
                previous = json.loads(existing[0])
                if previous["platform"] != platform or previous["cohortDay"] != day:
                    raise ValueError("receipt with conflicting cohort")
                for flag in FLAGS:
                    report[flag] |= previous[flag]
            db.execute("INSERT OR REPLACE INTO windows_v3 VALUES (?, ?, ?)",
                       (key, day + LIFETIME_DAYS, json.dumps(report, sort_keys=True)))

    def delete(self, payload):
        if not isinstance(payload, dict) or payload.keys() != {"receipt"}:
            raise ValueError("invalid delete fields")
        key = receipt_digest(payload["receipt"])
        with self.connection() as db:
            # The tombstone contains no cohort or metrics. It makes delete
            # idempotent and prevents an in-flight request from reviving it.
            db.execute("INSERT OR REPLACE INTO windows_v3 VALUES (?, ?, NULL)", (key, self.today() + LIFETIME_DAYS))

    def summary(self):
        today = self.today()
        totals = {platform: dict.fromkeys(("optedIn", "eligible7", "eligible30", "closed7", "closed30", "returned7", "returned30", *FLAGS), 0) for platform in PLATFORMS}
        with self.connection() as db:
            db.execute("DELETE FROM windows_v3 WHERE expires <= ?", (today,))
            for (encoded,) in db.execute("SELECT report FROM windows_v3 WHERE report IS NOT NULL"):
                row = json.loads(encoded)
                target = totals[row["platform"]]
                age = today - row["cohortDay"]
                target["optedIn"] += 1
                target["eligible7"] += age >= 7
                target["eligible30"] += age >= 30
                for offset in (7, 30):
                    # Exclude today from both parts of a completed-day return rate.
                    if age > offset:
                        target[f"closed{offset}"] += 1
                        target[f"returned{offset}"] += row[f"active{offset}"]
                for flag in FLAGS:
                    target[flag] += row[flag]
        return totals


def make_handler(database):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def finish_request(self, operation):
            if self.path != "/v1/usage":
                self.send_response(404)
                self.end_headers()
                return
            try:
                lengths = self.headers.get_all("Content-Length", [])
                if len(lengths) != 1 or self.headers.get("Transfer-Encoding") or not lengths[0].isascii() or not lengths[0].isdigit():
                    raise ValueError("invalid body length")
                length = int(lengths[0])
                if not 0 < length <= MAX_BYTES or self.headers.get_content_type() != "application/json":
                    raise ValueError("invalid body")
                raw = self.rfile.read(length)
                if len(raw) != length:
                    raise ValueError("partial body")
                operation(json.loads(raw, object_pairs_hook=unique_object))
            except (ValueError, RecursionError, TimeoutError):
                self.send_response(400)
            except sqlite3.Error:
                self.send_response(503)
            else:
                self.send_response(204)
            self.end_headers()

        def do_POST(self):
            self.finish_request(database.accept)

        def do_DELETE(self):
            self.finish_request(database.delete)

    return Handler


class PrivateUsageServer(HTTPServer):
    def get_request(self):
        sock, address = super().get_request()
        sock.settimeout(3)
        return sock, address

    def handle_error(self, *_):
        pass


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("serve", "summary", "purge"))
    parser.add_argument("--database", type=Path, required=True)
    parser.add_argument("--port", type=int, default=8735)
    args = parser.parse_args()
    os.umask(0o077)
    database = UsageDatabase(args.database)
    if args.operation == "serve":
        with PrivateUsageServer(("127.0.0.1", args.port), make_handler(database)) as server:
            server.serve_forever()
    elif args.operation == "summary":
        print(json.dumps(database.summary(), sort_keys=True))
    else:
        database.purge()


if __name__ == "__main__":
    main()
