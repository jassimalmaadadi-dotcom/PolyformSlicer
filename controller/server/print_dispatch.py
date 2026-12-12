"""One-owner supervised authorization and correlated outcomes; no IO to a printer."""
import hashlib
import json
import math
import os
import stat
from pathlib import Path
from . import print_review as review

AUTH_KEYS = {'schema_version','readiness_id','client_instance_id','controller_id','session_id','printer_id','stage_request_id','print_review','authorization_receipt_id','confirmed_at','expires_at','human_readiness_confirmed','cloud_handy_ready_confirmed'}
DETAIL_KEYS = {'schema_version','job_id','readiness_id','client_instance_id','controller_id','session_id','stage_request_id','print_review','artifact','printer_id','serial_sha256','adapter','process_id','process_started_at','send_attempted','send_attempted_at','observed_at','outcome'}
ALLOWED_BLOCKERS = {'component_observations_only','material_mapping_unqualified','physical_hardware_acceptance_pending','review_observation_unqualified','paired_client_unqualified'}


def reference(value):
    review.exact(value, {'schema_version','review_id','review_sha256'})
    if type(value['schema_version']) is not int or value['schema_version'] != 1: raise review.ReviewInvalid()
    review.identifier(value['review_id'])
    if not isinstance(value['review_sha256'], str) or len(value['review_sha256']) != 64 or any(c not in '0123456789abcdef' for c in value['review_sha256']): raise review.ReviewInvalid()


def authorization(value):
    review.exact(value, AUTH_KEYS)
    if type(value['schema_version']) is not int or value['schema_version'] != 1 or value['human_readiness_confirmed'] is not True or value['cloud_handy_ready_confirmed'] is not True: raise review.ReviewInvalid()
    for key in ('readiness_id','client_instance_id','controller_id','session_id','stage_request_id'): review.identifier(value[key])
    for key in ('printer_id','authorization_receipt_id'): review.text(value[key])
    reference(value['print_review'])
    start,end=review.moment(value['confirmed_at']),review.moment(value['expires_at'])
    if not start < end <= start+120: raise review.ReviewInvalid()
    return json.loads(review.canonical(value))


def read_authorization(path):
    """Exact owner-private file only; no HTTP setter or arbitrary path in requests."""
    path=Path(path)
    if not path.is_absolute() or path.resolve(strict=True)!=path: raise review.ReviewInvalid()
    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK|os.O_CLOEXEC)
    with os.fdopen(fd,'rb') as stream:
        before=os.fstat(stream.fileno())
        if not stat.S_ISREG(before.st_mode) or before.st_uid != os.geteuid() or stat.S_IMODE(before.st_mode)!=0o600 or before.st_nlink!=1 or not 0<before.st_size<=4096: raise review.ReviewInvalid()
        raw=stream.read(4097); after=os.fstat(stream.fileno())
        if (before.st_ino,before.st_size,before.st_mtime_ns,before.st_ctime_ns)!=(after.st_ino,after.st_size,after.st_mtime_ns,after.st_ctime_ns): raise review.ReviewInvalid()
    def pairs(items):
        result={}
        for k,v in items:
            if k in result: raise review.ReviewInvalid()
            result[k]=v
        return result
    return authorization(json.loads(raw,object_pairs_hook=pairs,parse_constant=lambda _: (_ for _ in ()).throw(review.ReviewInvalid())))


def supported_snapshot(value):
    # The local exception authorizes only the observed H2C/right Standard0.4,
    # one project PLA group/AMS-A A1. It does not modify the original blockers.
    if value['target']['model']!='H2C' or not value['target']['serial'] or value['artifact']['plate_index']!=1 or len(value['mapping'])!=1 or set(value['blockers'])-ALLOWED_BLOCKERS: raise review.ReviewInvalid()
    if (value['adapter']['id']!='com.bambulab.bambu-connect' or value['adapter']['version']!='2.5.0-beta.15' or any(v is None for v in value['adapter'].values()) or any(v is None for v in value['target'].values()) or value['observation']['source']!='connect_ui_controller_component_observations' or value['observation']['receipt_id'] != value['observation']['id']): raise review.ReviewInvalid()
    item=value['mapping'][0]
    fixed={'filament_index':0,'project_filament_group':1,'ams_id':'AMS-A','slot_id':'A1','material_type':'PLA','nozzle_side':'right','hotend_identifier':'R','rack_id':'Main','nozzle_diameter_um':400,'nozzle_type':'Standard'}
    if any(item.get(k)!=v or type(item.get(k)) is not type(v) for k,v in fixed.items()): raise review.ReviewInvalid()
    if item['slot_generation'] is None or item['nozzle_generation'] is None: raise review.ReviewInvalid()
    if value['options']['plate_surface']!='Textured PEI Plate' or value['options']['use_ams'] is not True: raise review.ReviewInvalid()


def validate_outcome(result, binding, job_id, dispatch_at, now):
    review.exact(result, {'evidence','details'});d=result['details'];review.exact(d, DETAIL_KEYS | ({'task_baseline'} if 'task_baseline' in d else set()))
    gate=binding['gate'];snapshot=binding['review'];process=binding['process']
    expected={'schema_version':1,'job_id':job_id,'readiness_id':gate['readiness_id'],'client_instance_id':gate['client_instance_id'],'controller_id':gate['controller_id'],'session_id':gate['session_id'],'stage_request_id':gate['stage_request_id'],'print_review':gate['print_review'],'artifact':gate['artifact'],'printer_id':gate['printer_id'],'serial_sha256':hashlib.sha256(snapshot['target']['serial'].encode()).hexdigest(),'adapter':{'id':snapshot['adapter']['id'],'version':snapshot['adapter']['version']},'process_id':process[0],'process_started_at':process[1]}
    for key,value in expected.items():
        if key=='process_started_at':
            if type(d[key]) not in (int,float) or not math.isfinite(d[key]) or d[key]!=value: raise review.ReviewInvalid()
        elif d[key]!=value or type(d[key]) is not type(value): raise review.ReviewInvalid()
    # Nested booleans cannot compare equal to the frozen integer fields.
    if review.canonical(d['artifact']) != review.canonical(gate['artifact']) or review.canonical(d['print_review']) != review.canonical(gate['print_review']): raise review.ReviewInvalid()
    if type(d['send_attempted']) is not bool: raise review.ReviewInvalid()
    observed=review.moment(d['observed_at'])
    if not -5 <= now-observed <= 30: raise review.ReviewInvalid()
    if 'task_baseline' in d:
        from .print_tracking import baseline
        baseline(d['task_baseline'], d)
    outcome=d['outcome'];review.exact(outcome, {'kind','staged_filename','task_state','correlation_id'})
    if outcome['staged_filename']!='stage-'+gate['stage_request_id']+'.gcode.3mf': raise review.ReviewInvalid()
    if outcome['correlation_id'] is not None: review.text(outcome['correlation_id'])
    if d['send_attempted']:
        sent=review.moment(d['send_attempted_at'])
        if sent<dispatch_at or observed<sent: raise review.ReviewInvalid()
        # AX delivery and a self-asserted correlation string cannot prove a start.
        # Read-only before/after evidence is recorded separately by PrintTracking.
        if outcome['kind']=='connect_unique_task_started': raise review.ReviewInvalid()
        if outcome['kind']=='send_outcome_unknown' and outcome['task_state'] is None and result['evidence']=='print_dispatch_observed': return 'uncertain'
    elif d['send_attempted_at'] is None and observed>=dispatch_at and outcome['kind']=='not_sent' and outcome['task_state'] is None and result['evidence']=='print_dispatch_observed': return 'failed'
    raise review.ReviewInvalid()
