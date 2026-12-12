"""Append-only, read-only Connect task tracking. Never submits or repeats Send.

Connect UI reports are not independent printer telemetry. A before/after exact
staged-file transition can report execution, not prove who initiated a task.
Historical acknowledgement records an owner's stopped-job check separately.
"""
import hashlib
import math
import json
import os
import stat
import re
import uuid
from . import print_review as review

PHASES = {'preparing', 'printing', 'paused', 'finished', 'failed', 'cancelled'}
TERMINAL = {'finished', 'failed', 'cancelled'}
SNAPSHOT_KEYS = {'schema_version', 'observation_id', 'serial_sha256', 'process_id',
                 'process_started_at', 'observed_at', 'staged_filename', 'phase'}


def snapshot(value, *, serial=None, process=None, now=None):
    review.exact(value, SNAPSHOT_KEYS)
    if type(value['schema_version']) is not int or value['schema_version'] != 1: raise review.ReviewInvalid()
    if str(uuid.UUID(value['observation_id'])) != value['observation_id']: raise review.ReviewInvalid()
    if not re.fullmatch('[0-9a-f]{64}', value['serial_sha256']): raise review.ReviewInvalid()
    if type(value['process_id']) is not int or value['process_id'] <= 0: raise review.ReviewInvalid()
    start = value['process_started_at']
    if type(start) not in (int, float) or not math.isfinite(start) or start <= 0: raise review.ReviewInvalid()
    name = value['staged_filename']
    if not isinstance(name,str) or not 1 <= len(name.encode()) <= 192 or '/' in name or '\\' in name or any(ord(c)<32 or ord(c)==127 for c in name): raise review.ReviewInvalid()
    if value['phase'] not in PHASES: raise review.ReviewInvalid()
    observed = review.moment(value['observed_at'])
    if serial is not None and value['serial_sha256'] != serial: raise review.ReviewInvalid()
    if process is not None and (value['process_id'], start) != tuple(process): raise review.ReviewInvalid()
    if now is not None and not 0 <= now - observed <= 15: raise review.ReviewInvalid()
    return observed


def baseline(value, details):
    t = snapshot(value, serial=details['serial_sha256'], process=(details['process_id'], details['process_started_at']))
    if value['phase'] not in TERMINAL or value['staged_filename'] == details['outcome']['staged_filename']:
        raise review.ReviewInvalid()
    if details['send_attempted'] is True:
        if not 0 <= review.moment(details['send_attempted_at']) - t <= 30: raise review.ReviewInvalid()
    return t


class PrintTracking:
    def __init__(self, service):
        self.service = service
        self.samples = {}
        self.sample_leases = {}
        self.owner_client_id = None
        service.db.executescript('''
            CREATE TABLE IF NOT EXISTS print_task_events(job TEXT NOT NULL, phase TEXT NOT NULL, recorded REAL NOT NULL, body TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS print_dispatch_recoveries(job TEXT PRIMARY KEY, fingerprint TEXT NOT NULL, body TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS print_resolutions(job TEXT PRIMARY KEY, receipt TEXT UNIQUE NOT NULL, request_sha TEXT NOT NULL, recorded REAL NOT NULL, body TEXT NOT NULL);
        ''')

    @staticmethod
    def fingerprint(row):
        return hashlib.sha256(review.canonical(dict(row))).hexdigest()

    def _result(self, row):
        if row['result'] is not None: return json.loads(row['result'])
        held = self.service.db.execute('SELECT * FROM print_dispatch_recoveries WHERE job=?',(row['id'],)).fetchone()
        if held and held['fingerprint'] == self.fingerprint(row): return json.loads(held['body'])
        return None

    def _acknowledgment_context(self, row):
        """Historical identity only, including when a Send outcome was lost.

        A durable dispatch binding is not proof of Send. It can bind an owner's
        stopped-job check but must never establish an automatic task transition.
        """
        result = self._result(row)
        if result is not None: return result['details']
        from . import dispatch_authorization
        from .service import ControllerError
        s = self.service
        record = s.db.execute('SELECT binding,dispatched,readiness FROM job_supervised_print WHERE job=?',(row['id'],)).fetchone()
        if not record or record['dispatched'] is None: raise review.ReviewInvalid()
        binding = json.loads(record['binding'])
        if binding['mode'] != dispatch_authorization.MODE: raise review.ReviewInvalid()
        auth, saved_review = binding['dispatch_authorization'], binding['review']
        dispatch_authorization.validate_authorization(auth)
        for key in ('controller_id','client_instance_id','stage_request_id','authorization_id'): review.identifier(auth[key])
        ref = s.db.execute('SELECT review,sha FROM job_print_reviews WHERE job=?',(row['id'],)).fetchone()
        if (auth['controller_id'] != s.controller_id or auth['printer_id'] != row['printer'] or
            auth.get('intended_request_id',row['id']) != row['id'] or auth['artifact']['artifact_id'] != row['artifact'] or
            saved_review['target']['printer_id'] != row['printer'] or saved_review['artifact'] != auth['artifact'] or
            not ref or auth['print_review'] != {'schema_version':1,'review_id':ref['review'],'review_sha256':ref['sha']}):
            raise review.ReviewInvalid()
        owner = dispatch_authorization.owner_authorization(binding['authorization'])
        if (owner['schema_version'] != auth['schema_version'] or record['readiness'] != auth['readiness_id'] or
            any(review.canonical(owner[k]) != review.canonical(auth[k]) for k in
                ('readiness_id','client_instance_id','controller_id','session_id','printer_id','stage_request_id','print_review')) or
            owner['expires_at'] != auth['owner_expires_at']): raise review.ReviewInvalid()
        if auth['schema_version'] == 2:
            paired = s.db.execute('SELECT authorization FROM paired_print_confirmations WHERE id=? AND request=?',(auth['readiness_id'],row['id'])).fetchone()
            if owner['intended_request_id'] != row['id'] or not paired or paired['authorization'] != review.canonical(auth).decode(): raise review.ReviewInvalid()
        try: retained = s._load_print_review(ref['review'])
        except ControllerError: raise review.ReviewInvalid() from None
        if (review.canonical(retained) != review.canonical(saved_review) or
            retained['controller_id'] != auth['controller_id'] or retained['session_id'] != auth['session_id'] or
            retained['paired_client_id'] not in (None,auth['client_instance_id']) or retained['expires_at'] != auth['review_expires_at']):
            raise review.ReviewInvalid()
        values = json.loads(row['parameters']); artifact = auth['artifact']
        expected = {'artifact_sha256':artifact['sha256'],'artifact_byte_count':artifact['byte_count'],
                    'plate_index':artifact['plate_index'],'project_revision':artifact['project_revision']}
        if review.canonical(values) != review.canonical(expected): raise review.ReviewInvalid()
        stage = s.db.execute('SELECT * FROM jobs WHERE id=?',(auth['stage_request_id'],)).fetchone()
        if (not stage or stage['kind'] != 'prepare_print' or stage['state'] != 'succeeded' or
            stage['printer'] != row['printer'] or stage['artifact'] != row['artifact'] or stage['result'] is None or
            review.canonical(json.loads(stage['parameters'])) != review.canonical({k:v for k,v in expected.items() if k!='project_revision'})):
            raise review.ReviewInvalid()
        try: s._validate_bound_result(stage,json.loads(stage['result']))
        except ControllerError: raise review.ReviewInvalid() from None
        review.text(saved_review['target']['serial'])
        return {**{k:auth[k] for k in ('controller_id','client_instance_id','printer_id','stage_request_id','artifact','print_review')},
            'job_id':row['id'], 'serial_sha256':hashlib.sha256(saved_review['target']['serial'].encode()).hexdigest()}

    def _valid_receipt(self, row, value):
        try:
            d = self._acknowledgment_context(row) if value.get('kind') == 'owner_acknowledged_unknown' else self._result(row)['details']
            common = {'schema_version','receipt_id','job_id','controller_id','printer_id','job_fingerprint','stage_request_id',
                      'artifact','print_review','client_instance_id','historical_outcome','source','recorded_at','first','last','kind'}
            kind = value['kind']
            extra = {'previous_job_stopped','no_retry_confirmed'} if kind == 'owner_acknowledged_unknown' else {'started_observation'} if kind == 'connect_terminal_after_start' else {'baseline'}
            if kind == 'connect_task_transition' and 'initial_start' in value: extra.add('initial_start')
            review.exact(value,common | extra)
            if (type(value['schema_version']) is not int or value['schema_version'] != 1 or value['job_id'] != row['id'] or
                value['job_fingerprint'] != self.fingerprint(row) or value['historical_outcome'] != 'unknown' or
                value['source'] != 'connect_device_ui' or value['printer_id'] != row['printer'] or
                any(review.canonical(value[k]) != review.canonical(d[k]) for k in ('controller_id','client_instance_id','stage_request_id','artifact','print_review'))): return False
            review.identifier(value['receipt_id'])
            first,last=value['first'],value['last']
            t1=snapshot(first,serial=d['serial_sha256']);t2=snapshot(last,serial=d['serial_sha256'])
            if (last['staged_filename'] != 'stage-'+d['stage_request_id']+'.gcode.3mf' or
                any(first[k] != last[k] for k in ('process_id','process_started_at','phase','staged_filename')) or
                not t1 <= t2 <= review.moment(value['recorded_at']) <= t2+15): return False
            if kind == 'owner_acknowledged_unknown':
                return value['previous_job_stopped'] is True and value['no_retry_confirmed'] is True and first == last and last['phase'] in TERMINAL
            if first['observation_id'] == last['observation_id'] or not 1 <= t2-t1 <= 15: return False
            if (first['process_id'],first['process_started_at']) != (d['process_id'],d['process_started_at']): return False
            if kind == 'connect_terminal_after_start':
                start=value['started_observation']
                return (last['phase'] in TERMINAL and start['kind']=='connect_task_transition' and start['last']['phase']=='printing'
                    and 'initial_start' not in start and self._valid_receipt(row,start) and review.moment(start['recorded_at']) < t1)
            if kind != 'connect_task_transition' or review.canonical(value['baseline']) != review.canonical(d['task_baseline']): return False
            baseline(value['baseline'],d)
            sent=review.moment(d['send_attempted_at'])
            if d['send_attempted'] is not True or not sent < t1 <= t2 <= sent+7*86400: return False
            if t2 <= sent+3600: return 'initial_start' not in value
            start=value['initial_start']
            return (start['kind']=='connect_task_transition' and start['last']['phase']=='printing' and 'initial_start' not in start
                and self._valid_receipt(row,start) and review.moment(start['recorded_at']) < t1)
        except (review.ReviewInvalid, ValueError, KeyError, TypeError, AttributeError): return False

    def additions(self, row):
        result = {}
        try:
            recovered = self._result(row)
            if row['result'] is None and recovered is not None: result['recovered_print_result'] = recovered
        except (ValueError,KeyError,TypeError): pass
        for table, key in [('print_task_events', 'print_observation'), ('print_resolutions', 'print_resolution')]:
            held = self.service.db.execute('SELECT body FROM '+table+' WHERE job=? ORDER BY recorded DESC LIMIT 1', (row['id'],)).fetchone()
            if held:
                try:
                    value = json.loads(held['body'])
                    if self._valid_receipt(row,value): result[key] = value
                except (ValueError,KeyError,TypeError): pass
        return result

    def recover_journals(self, stage_root):
        """Read retained worker outcomes only. No helper execution or authority."""
        if stage_root is None: return
        from . import dispatch_authorization
        from .service import parse_json, ControllerError
        s=self.service
        with s.transaction():
            for row in s.db.execute("SELECT * FROM jobs WHERE kind='print' AND state='uncertain' AND result IS NULL").fetchall():
                try:
                    if self._result(row) is not None: continue
                    record=s.db.execute('SELECT binding,dispatched FROM job_supervised_print WHERE job=?',(row['id'],)).fetchone()
                    if not record or record['dispatched'] is None: continue
                    binding=json.loads(record['binding']);auth=binding['dispatch_authorization']
                    review.identifier(auth['stage_request_id'])
                    directory=os.open(stage_root,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW|os.O_CLOEXEC)
                    try:
                        info=os.fstat(directory)
                        if info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode)!=0o700: continue
                        fd=os.open('stage-'+auth['stage_request_id']+'.connect-send-outcome.json',os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK|os.O_CLOEXEC,dir_fd=directory)
                        with os.fdopen(fd,'rb') as stream:
                            before=os.fstat(stream.fileno())
                            if not stat.S_ISREG(before.st_mode) or before.st_uid!=os.geteuid() or stat.S_IMODE(before.st_mode)!=0o600 or before.st_nlink!=1 or not 1<=before.st_size<=16384: continue
                            raw=stream.read(16385);after=os.fstat(stream.fileno())
                            if (before.st_dev,before.st_ino,before.st_size,before.st_mtime_ns,before.st_ctime_ns)!=(after.st_dev,after.st_ino,after.st_size,after.st_mtime_ns,after.st_ctime_ns): continue
                    finally: os.close(directory)
                    result=parse_json(raw);observed=review.moment(result['details']['observed_at'])
                    if observed>s.wall() or dispatch_authorization.validate_outcome(result,binding,row['id'],record['dispatched'],observed)!='uncertain': continue
                    s.db.execute('INSERT INTO print_dispatch_recoveries VALUES(?,?,?)',(row['id'],self.fingerprint(row),review.canonical(result).decode()))
                except (OSError,ValueError,KeyError,TypeError,review.ReviewInvalid,ControllerError): continue

    def blocked(self, printer, *, candidate_id=None, stage=None, review_value=None):
        """A resolution never revives an already accepted request or old stage."""
        s = self.service
        for old in s.db.execute("SELECT * FROM jobs WHERE printer=? AND state='uncertain' AND kind IN ('print','home','jog','ams_dry_start')", (printer,)).fetchall():
            if old['kind'] in ('home', 'jog'):
                if stage is None or review_value is None: return True
                serial = s._review_serial(review_value)
                if not s._motion_resolution_allows(old, serial, review_value['observation']['observed_at'],
                        reviewed_at=review.moment(stage['created_at']), job_id=candidate_id): return True
                continue
            receipt = self.additions(old).get('print_resolution') if old['kind'] == 'print' else None
            if receipt is None: return True
            resolved = review.moment(receipt['recorded_at'])
            candidate = s.db.execute('SELECT created FROM jobs WHERE id=?', (candidate_id,)).fetchone() if candidate_id else None
            if candidate is not None and candidate['created'] <= resolved: return True
            # Resolution applies to new print preparations only. Other uncertain
            # physical operations and generic old execution paths stay fenced.
            if stage is None or review_value is None: return True
            if (stage['id'] == receipt['stage_request_id'] or review.moment(stage['created_at']) <= resolved or
                    review_value['review_id'] == receipt['print_review']['review_id'] or
                    review.moment(review_value['observation']['observed_at']) <= resolved): return True
        return False

    def current_status(self, printer_id):
        """Fresh display only. A staged filename is never a vendor control ID."""
        s = self.service
        value, lease = self.samples.get(printer_id), self.sample_leases.get(printer_id)
        try:
            worker = s.worker
            if (not worker or not worker['printer'] or worker['printer']['id'] != printer_id or not lease or
                lease[0] != worker['id'] or not 0 <= s.clock()-lease[1] < 15 or s.wall() < lease[2]): return None
            snapshot(value, serial=worker['printer']['identity']['serial_sha256'], now=s.wall())
            matches = []
            for row in s.db.execute("SELECT * FROM jobs WHERE printer=? AND kind='print'",(printer_id,)).fetchall():
                try:
                    context = self._acknowledgment_context(row)
                    if (context['serial_sha256'] == value['serial_sha256'] and
                        value['staged_filename'] == 'stage-'+context['stage_request_id']+'.gcode.3mf'):
                        matches.append((row,context))
                except (review.ReviewInvalid,ValueError,KeyError,TypeError): continue
            if len(matches) != 1: return None
            row, context = matches[0]
            return {'schema_version':1, 'source':'connect_device_ui', 'controller_id':s.controller_id,
                    'session_id':s.session_id, 'printer_id':printer_id, 'controller_request_id':row['id'],
                    'stage_request_id':context['stage_request_id'], 'observation':value}
        except (review.ReviewInvalid,ValueError,KeyError,TypeError,AttributeError): return None

    def observe(self, worker_id, printer_id, value):
        s = self.service
        with s.transaction():
            worker = s.worker
            if not worker or worker['id'] != worker_id or not worker['printer'] or worker['printer']['id'] != printer_id:
                return
            try:
                snapshot(value, serial=worker['printer']['identity']['serial_sha256'], now=s.wall())
            except (review.ReviewInvalid, KeyError, TypeError, ValueError, AttributeError):
                self.samples.pop(printer_id, None); return
            previous = self.samples.get(printer_id)
            if previous and previous['observation_id'] == value['observation_id']:
                if previous != value:
                    self.samples.pop(printer_id,None);self.sample_leases.pop(printer_id,None)
                return
            self.samples[printer_id] = value
            self.sample_leases[printer_id] = (worker_id,s.clock(),s.wall())
            if previous is None: return
            same = ('serial_sha256','process_id','process_started_at','staged_filename','phase')
            delta = review.moment(value['observed_at']) - review.moment(previous['observed_at'])
            if (any(previous[k] != value[k] for k in same) or previous['observation_id'] == value['observation_id'] or not 1 <= delta <= 15): return
            for row in s.db.execute("SELECT * FROM jobs WHERE printer=? AND kind='print' AND state='uncertain'", (printer_id,)).fetchall():
                if self.additions(row).get('print_resolution'): continue
                try:
                    import json
                    d = self._result(row)['details']
                    if d['send_attempted'] is not True or value['staged_filename'] != 'stage-'+d['stage_request_id']+'.gcode.3mf': continue
                    before = d['task_baseline']
                    baseline(before, d)
                    snapshot(value, serial=d['serial_sha256'], process=(d['process_id'], d['process_started_at']))
                    sent = review.moment(d['send_attempted_at'])
                    if not sent < review.moment(previous['observed_at']) <= review.moment(value['observed_at']): continue
                    # A UI transition is useful only near this one-shot Send.
                    initial = s.db.execute("SELECT body FROM print_task_events WHERE job=? AND phase='printing' ORDER BY recorded LIMIT 1",(row['id'],)).fetchone()
                    age = review.moment(value['observed_at']) - sent
                    if age > 7*86400 or (age > 3600 and initial is None): continue
                    held = s.db.execute('SELECT phase FROM print_task_events WHERE job=? ORDER BY recorded DESC LIMIT 1',(row['id'],)).fetchone()
                    if held and held['phase'] == value['phase']: continue
                    receipt = self._receipt(row, d, value, previous)
                    receipt['baseline'] = before
                    receipt['kind'] = 'connect_task_transition'
                    if age > 3600: receipt['initial_start'] = json.loads(initial['body'])
                    s.db.execute('INSERT INTO print_task_events VALUES(?,?,?,?)',
                                 (row['id'], value['phase'], s.wall(), review.canonical(receipt).decode()))
                    if value['phase'] in TERMINAL and not self.additions(row).get('print_resolution'):
                        started = s.db.execute("SELECT body FROM print_task_events WHERE job=? AND phase='printing' ORDER BY recorded LIMIT 1",(row['id'],)).fetchone()
                        if started:
                            resolution = self._receipt(row,d,value,previous)
                            resolution.update(kind='connect_terminal_after_start', started_observation=json.loads(started['body']))
                            s.db.execute('INSERT INTO print_resolutions VALUES(?,?,?,?,?)',(row['id'],resolution['receipt_id'],
                                hashlib.sha256(review.canonical(resolution)).hexdigest(),s.wall(),review.canonical(resolution).decode()))
                except (review.ReviewInvalid, KeyError, TypeError, ValueError, AttributeError):
                    continue

    def _receipt(self, row, d, last, first):
        from .service import utc
        return {'schema_version':1, 'receipt_id':str(uuid.uuid4()), 'job_id':row['id'],
            'controller_id':self.service.controller_id, 'printer_id':row['printer'],
            'job_fingerprint':self.fingerprint(row), 'stage_request_id':d['stage_request_id'],
            'artifact':d['artifact'], 'print_review':d['print_review'], 'client_instance_id':d['client_instance_id'],
            'historical_outcome':'unknown', 'source':'connect_device_ui', 'recorded_at':utc(self.service.wall()),
            'first':first, 'last':last}

    def acknowledge(self, job_id, raw):
        """Owner's stopped-job confirmation, never inferred from a cached card."""
        from .service import ControllerError, identity, parse_json
        s = self.service; job_id = identity(job_id); request = parse_json(raw)
        keys = {'schema_version','acknowledgment_id','controller_id','session_id','client_instance_id','printer_id','previous_job_stopped','no_retry_confirmed'}
        if (set(request) != keys or type(request['schema_version']) is not int or request['schema_version'] != 1 or
                request['previous_job_stopped'] is not True or request['no_retry_confirmed'] is not True):
            raise ControllerError('invalid_print_acknowledgment')
        for key in ('acknowledgment_id','controller_id','session_id','client_instance_id'):
            request[key] = identity(request[key])
        receipt_id = request['acknowledgment_id']
        request_sha = hashlib.sha256(review.canonical(request)).hexdigest()
        with s.transaction():
            row = s.db.execute('SELECT * FROM jobs WHERE id=?',(job_id,)).fetchone()
            if not row or row['kind'] != 'print' or row['state'] != 'uncertain': raise ControllerError('print_acknowledgment_not_supported',409)
            if request['controller_id'] != s.controller_id or request['printer_id'] != row['printer'] or request['client_instance_id'] != (self.owner_client_id or s.paired_client_id):
                raise ControllerError('print_acknowledgment_binding_mismatch',409)
            saved = s.db.execute('SELECT * FROM print_resolutions WHERE job=? OR receipt=?',(job_id,receipt_id)).fetchone()
            if saved:
                if saved['job'] != job_id or saved['receipt'] != receipt_id or saved['request_sha'] != request_sha:
                    raise ControllerError('print_acknowledgment_changed',409)
                if not self.additions(row).get('print_resolution'): raise ControllerError('print_acknowledgment_binding_mismatch',409)
                return {'job':s._job(row)}
            # This non-actuating acknowledgement may cross a controller restart.
            # Exact paired identity, fresh current observation and owner check
            # are still required; no stale request can mint a Print grant.
            if s.device_recovery_in_progress or job_id in s.claims or s.db.execute("SELECT 1 FROM jobs WHERE state IN ('accepted','awaiting_execution','running') LIMIT 1").fetchone():
                raise ControllerError('print_acknowledgment_busy',409)
            try:
                d = self._acknowledgment_context(row)
                if d['job_id'] != job_id or d['printer_id'] != row['printer'] or d['client_instance_id'] != (self.owner_client_id or s.paired_client_id):
                    raise review.ReviewInvalid()
                sample = self.samples[row['printer']]
                snapshot(sample, serial=d['serial_sha256'], now=s.wall())
                if sample['phase'] not in TERMINAL or sample['staged_filename'] != 'stage-'+d['stage_request_id']+'.gcode.3mf':
                    raise review.ReviewInvalid()
            except (review.ReviewInvalid, KeyError, TypeError, ValueError, AttributeError):
                raise ControllerError('print_terminal_observation_unavailable',409) from None
            receipt = self._receipt(row,d,sample,sample)
            receipt.update(receipt_id=receipt_id,kind='owner_acknowledged_unknown',previous_job_stopped=True,no_retry_confirmed=True)
            s.db.execute('INSERT INTO print_resolutions VALUES(?,?,?,?,?)',(job_id,receipt_id,request_sha,s.wall(),review.canonical(receipt).decode()))
            return {'job':s._job(row)}
