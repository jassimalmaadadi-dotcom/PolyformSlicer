"""Typed, at-most-once active-task controls. No adapter is enabled by this module.

An adapter must supply independently qualified exact task identities and public
controls. Online/filename-only observations cannot enable this path.
"""
import hashlib
import json
import math
from . import print_review as review

ACTIONS = {"pause":({"RUNNING"},"PAUSE"), "resume":({"PAUSE"},"RUNNING"),
           "stop":({"PREPARE","RUNNING","PAUSE"},"FAILED")}
IDENTITY = {"printer_id","serial_sha256","adapter_session_id","job_id","task_id","filename"}
OBSERVATION = IDENTITY | {"schema_version","observation_id","state","observed_at"}
REQUEST = {"schema_version","id","controller_id","session_id","client_instance_id","action","task",
           "confirmed_at","stop_confirmed"}


def task_identity(value):
    review.exact(value,IDENTITY)
    for key in ("printer_id","filename"): review.text(value[key])
    digest = value["serial_sha256"]
    if not isinstance(digest,str) or len(digest)!=64 or any(c not in "0123456789abcdef" for c in digest): raise review.ReviewInvalid()
    review.identifier(value["adapter_session_id"])
    job,task = value["job_id"],value["task_id"]
    if job is not None and (not isinstance(job,str) or not job.isascii() or not job.isdecimal() or len(job)>19 or
                            not 0 < int(job) < 2**63 or str(int(job)) != job): raise review.ReviewInvalid()
    if task is not None:
        review.text(task)
        if task.strip()!=task or task.casefold() in {"unknown","null","none"}: raise review.ReviewInvalid()
        try: number=float(task)
        except ValueError: pass
        else:
            if not math.isfinite(number) or number <= 0: raise review.ReviewInvalid()
    if job is None and task is None: raise review.ReviewInvalid()
    return json.loads(review.canonical(value))


def observation(value):
    review.exact(value,OBSERVATION)
    if type(value["schema_version"]) is not int or value["schema_version"]!=1: raise review.ReviewInvalid()
    review.identifier(value["observation_id"])
    if value["state"] not in {"IDLE","PREPARE","RUNNING","PAUSE","FINISH","FAILED"}: raise review.ReviewInvalid()
    review.moment(value["observed_at"])
    task_identity({key:value[key] for key in IDENTITY})
    return json.loads(review.canonical(value))


class TaskControls:
    """Trusted adapter integration point. Never constructed by an HTTP request."""
    def __init__(self, service, *, client_id, printer_id, serial_sha256, adapter_session_id, adapter):
        review.identifier(client_id);review.identifier(adapter_session_id)
        if not callable(adapter): raise ValueError("qualified_adapter_required")
        self.service,self.client_id,self.printer_id = service,client_id,printer_id
        self.serial_sha256,self.adapter_session_id,self.adapter = serial_sha256,adapter_session_id,adapter
        self.current = None
        self.seen_ids = {}
        self.deadlines = {}
        self.service.db.execute("CREATE TABLE IF NOT EXISTS task_control_requests(id TEXT PRIMARY KEY, sha TEXT NOT NULL, request TEXT NOT NULL, state TEXT NOT NULL, created REAL NOT NULL, input_started REAL, result TEXT, error TEXT)")
        self.service.db.execute("CREATE TABLE IF NOT EXISTS task_control_reconciliations(id INTEGER PRIMARY KEY, request_id TEXT NOT NULL, previous_error TEXT, observed_at REAL NOT NULL, result TEXT NOT NULL)")
        with service.transaction():
            service.db.execute("UPDATE task_control_requests SET state='uncertain',error='controller_restarted' WHERE state='running'")
            service.db.execute("UPDATE task_control_requests SET state='failed',error='controller_restarted_before_execution' WHERE state='accepted'")

    def _error(self, code):
        from .service import ControllerError
        raise ControllerError(code,409)

    def retire(self):
        with self.service.lock: self.current = None

    def publish(self, snapshot):
        """Only a complete new source observation renews task freshness."""
        try: value = observation(snapshot)
        except (review.ReviewInvalid,TypeError,KeyError):
            self.retire();self._error("task_identity_unqualified")
        with self.service.lock:
            now,mono = self.service.wall(),self.service.clock()
            age = now-review.moment(value["observed_at"])
            if (value["printer_id"]!=self.printer_id or value["serial_sha256"]!=self.serial_sha256 or
                    value["adapter_session_id"]!=self.adapter_session_id or not 0 <= age < 15 or
                    not math.isfinite(mono) or mono < 0):
                self.current=None;self._error("task_identity_unqualified")
            key=value["observation_id"]
            self.seen_ids={key:seen for key,seen in self.seen_ids.items() if mono-seen < 30}
            if key in self.seen_ids:
                # A repeated source ID cannot renew the clock or change identity.
                if self.current is None or review.canonical(self.current["value"])!=review.canonical(value): self.current=None
                return
            if self.current and review.moment(value["observed_at"]) < review.moment(self.current["value"]["observed_at"]):
                self.current=None;self._error("task_observation_stale")
            if len(self.seen_ids)>=4096:
                self.current=None;self._error("task_observation_rate_exceeded")
            self.seen_ids[key]=mono
            self.current={"value":value,"received_at":now,"received_uptime":mono,"deadline":mono+15-age}
            self._reconcile_observed_state(value)

    def _reconcile_observed_state(self, value):
        """A later exact-task observation can settle an unknown outcome without input.

        This proves the requested state is now reported, not who caused it. The
        previous unknown error remains in an append-only reconciliation record.
        Call only after admitting a new qualified source observation under lock.
        """
        rows=self.service.db.execute("SELECT * FROM task_control_requests WHERE state='uncertain' AND input_started IS NOT NULL").fetchall()
        for row in rows:
            request=json.loads(row["request"])
            if ({key:value[key] for key in IDENTITY} != request["task"] or
                    value["state"] != ACTIONS[request["action"]][1] or
                    review.moment(value["observed_at"]) <= row["input_started"]):
                continue
            result=review.canonical(value).decode()
            self.service.db.execute("INSERT INTO task_control_reconciliations(request_id,previous_error,observed_at,result) VALUES(?,?,?,?)",
                (row["id"],row["error"],self.service.wall(),result))
            self.service.db.execute("UPDATE task_control_requests SET state='succeeded',result=?,error=NULL WHERE id=? AND state='uncertain'",
                (result,row["id"]))

    def _expire_pending(self):
        """No worker is needed to retire a consent that expired before input."""
        for row in self.service.db.execute("SELECT id,created FROM task_control_requests WHERE state='accepted'").fetchall():
            if not self._consent_fresh(row):
                self.service.db.execute("UPDATE task_control_requests SET state='failed',error='task_control_expired' WHERE id=? AND state='accepted'",
                    (row["id"],))

    def _consent_fresh(self, row):
        now,mono=self.service.wall(),self.service.clock()
        received,deadline=self.deadlines.get(row["id"],(float('inf'),float('-inf')))
        return row["created"] <= now < row["created"]+10 and math.isfinite(mono) and received <= mono < deadline

    def _fresh(self):
        c=self.current;s=self.service
        if (c is None or not c["received_at"] <= s.wall() or not c["received_uptime"] <= s.clock() < c["deadline"] or
                not 0 <= s.wall()-review.moment(c["value"]["observed_at"]) < 15):
            self._error("task_observation_stale")
        return c["value"]

    def status(self):
        with self.service.lock:
            self._expire_pending()
            try: value=self._fresh()
            except Exception as error:
                from .service import ControllerError
                if not isinstance(error,ControllerError): raise
                return None
            unresolved=self.service.db.execute("SELECT 1 FROM task_control_requests WHERE state IN ('accepted','running','uncertain') LIMIT 1").fetchone()
            from .service import PHYSICAL_START_KINDS
            starts=self.service.db.execute("SELECT 1 FROM jobs WHERE kind IN (?,?,?,?) AND state IN ('accepted','awaiting_execution','running','uncertain') LIMIT 1",
                                           PHYSICAL_START_KINDS).fetchone()
            model_block=self.service.model_write_block(self.serial_sha256)
            return {"schema_version":1,"task":value,"capabilities":{
                action: not unresolved and value["state"] in states and not (action=="resume" and (starts or model_block is not None)) for action,(states,_) in ACTIONS.items()}}

    def _ready(self, request):
        current=self._fresh()
        if task_identity(request["task"]) != {k:current[k] for k in IDENTITY}: self._error("task_changed")
        if current["state"] not in ACTIONS[request["action"]][0]: self._error("task_state_changed")
        # Resume never becomes a workaround for an unresolved physical start.
        if request["action"]=="resume":
            if self.service.model_write_block(self.serial_sha256) is not None:
                self._error("printer_identity_unavailable")
            from .service import PHYSICAL_START_KINDS
            if self.service.db.execute("SELECT 1 FROM jobs WHERE kind IN (?,?,?,?) AND state IN ('accepted','awaiting_execution','running','uncertain') LIMIT 1",
                                       PHYSICAL_START_KINDS).fetchone(): self._error("printer_action_unresolved")
        return current

    def submit(self, raw):
        from .service import parse_json
        request=parse_json(raw)
        try:
            review.exact(request,REQUEST)
            if type(request["schema_version"]) is not int or request["schema_version"]!=1: raise review.ReviewInvalid()
            for key in ("id","controller_id","session_id","client_instance_id"): review.identifier(request[key])
            if request["action"] not in ACTIONS or type(request["stop_confirmed"]) is not bool: raise review.ReviewInvalid()
            if request["stop_confirmed"] != (request["action"]=="stop"): raise review.ReviewInvalid()
            task_identity(request["task"]);review.moment(request["confirmed_at"])
        except (review.ReviewInvalid,TypeError,KeyError): self._error("invalid_task_control")
        digest=hashlib.sha256(review.canonical(request)).hexdigest()
        with self.service.transaction():
            self._expire_pending()
            old=self.service.db.execute("SELECT * FROM task_control_requests WHERE id=?",(request["id"],)).fetchone()
            if old:
                if old["sha"]!=digest: self._error("task_control_changed")
                return self._row(old),False
            if self.service.device_recovery_in_progress:
                self._error("task_control_busy")
            if (request["controller_id"]!=self.service.controller_id or request["session_id"]!=self.service.session_id or
                    request["client_instance_id"]!=self.client_id): self._error("task_control_context_changed")
            age=self.service.wall()-review.moment(request["confirmed_at"])
            if not 0 <= age < 10: self._error("task_control_expired")
            self._ready(request)
            if self.service.db.execute("SELECT 1 FROM task_control_requests WHERE state IN ('accepted','running','uncertain') LIMIT 1").fetchone(): self._error("task_control_unresolved")
            self.service.db.execute("INSERT INTO task_control_requests VALUES(?,?,?,'accepted',?,NULL,NULL,NULL)",
                                    (request["id"],digest,review.canonical(request).decode(),self.service.wall()))
            mono=self.service.clock()
            self.deadlines[request["id"]]=(mono,mono+10-age)
            return self.get(request["id"]),True

    @staticmethod
    def _row(row):
        return {"request":json.loads(row["request"]),"state":row["state"],"input_started_at":row["input_started"],
                "result":json.loads(row["result"]) if row["result"] else None,"error":row["error"]}

    def get(self, request_id):
        review.identifier(request_id)
        with self.service.lock:
            self._expire_pending()
            row=self.service.db.execute("SELECT * FROM task_control_requests WHERE id=?",(request_id,)).fetchone()
            if row is None: self._error("task_control_not_found")
            return self._row(row)

    def execute_next(self):
        """Called under the qualified adapter's operation lock, never by HTTP."""
        with self.service.transaction():
            row=self.service.db.execute("SELECT * FROM task_control_requests WHERE state='accepted' ORDER BY created,id LIMIT 1").fetchone()
            if row is None: return None
            request=json.loads(row["request"])
            try:
                self._ready(request)
                if not self._consent_fresh(row): self._error("task_control_expired")
            except Exception as error:
                from .service import ControllerError
                if not isinstance(error,ControllerError): raise
                self.service.db.execute("UPDATE task_control_requests SET state='failed',error=? WHERE id=?",(error.code,row["id"]))
                return self.get(row["id"])
            started=self.service.wall()
            # The durable point of no replay precedes every external input.
            self.service.db.execute("UPDATE task_control_requests SET state='running',input_started=? WHERE id=?",(started,row["id"]))
        try:
            reported=observation(self.adapter(request))
            match = ({k:reported[k] for k in IDENTITY}==request["task"] and
                     reported["state"]==ACTIONS[request["action"]][1] and
                     reported["observation_id"] not in self.seen_ids and
                     started < review.moment(reported["observed_at"]) <= self.service.wall() and
                     0 <= self.service.wall()-review.moment(reported["observed_at"]) < 15)
        except Exception:
            reported=None;match=False
        with self.service.transaction():
            if match:
                try: self.publish(reported)
                except Exception: match=False
            state='succeeded' if match else 'uncertain' 
            self.service.db.execute("UPDATE task_control_requests SET state=?,result=?,error=? WHERE id=?",
                (state,review.canonical(reported).decode() if match else None,None if match else 'task_control_outcome_unknown',row["id"]))
            return self.get(row["id"])
