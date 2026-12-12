"""Append a reviewed motion no-input evidence audit to a stopped controller."""
import fcntl
import os
from pathlib import Path
import sqlite3
import stat
import threading
import time

from . import motion_resolution as resolution
from .service import ControllerService


def require(ok, code):
    if not ok:
        raise ValueError(code)


def import_offline(state, job_id, evidence, *, apply=False, wall=time.time):
    """No ControllerService constructor/startup recovery, DDL or command path."""
    state=Path(state)
    require(state.is_absolute() and state.resolve(strict=True)==state,"noncanonical_state")
    directory=state.stat(); require(directory.st_uid==os.geteuid() and stat.S_IMODE(directory.st_mode)==0o700,"unsafe_state")
    lock_path=state/".controller.lock"
    fd=os.open(lock_path,os.O_RDWR|os.O_NOFOLLOW|os.O_NONBLOCK|os.O_CLOEXEC)
    connection=None
    try:
        info=os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_uid==os.geteuid() and stat.S_IMODE(info.st_mode)==0o600,"unsafe_lock")
        fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
        database=state/"jobs.sqlite3"; before=database.lstat()
        require(stat.S_ISREG(before.st_mode) and before.st_uid==os.geteuid() and stat.S_IMODE(before.st_mode)==0o600,"unsafe_database")
        connection=sqlite3.connect(database.as_uri()+"?mode="+("rw" if apply else "ro"),uri=True,isolation_level=None)
        connection.row_factory=sqlite3.Row
        require(not connection.execute("SELECT 1 FROM jobs WHERE state IN ('accepted','awaiting_execution','running')").fetchone(),"pending_work")
        if apply:
            # The deployed source must already have created only the empty audit
            # table and its immutable triggers. This tool never migrates schemas.
            required={"job_motion_resolutions","motion_resolution_no_update","motion_resolution_no_delete"}
            names={r[0] for r in connection.execute("SELECT name FROM sqlite_master WHERE type IN ('table','trigger')")}
            require(required<=names,"resolution_schema_unavailable")
            service=ControllerService.__new__(ControllerService)
            service.db=connection; service.lock=threading.RLock(); service.wall=wall; service.claims={}
            receipt=service.import_motion_no_input_resolution(job_id,evidence,
                evidence_sha256=resolution.digest(resolution.canonical(evidence)))
        else:
            connection.execute("PRAGMA query_only=ON"); connection.execute("BEGIN")
            row=connection.execute("SELECT * FROM jobs WHERE id=?",(job_id,)).fetchone()
            held=connection.execute("SELECT * FROM job_motion_bindings WHERE job=?",(job_id,)).fetchone()
            require(row is not None and held is not None,"legacy_job_missing")
            receipt=resolution.make_audit(evidence,row,held,wall())["receipt"]
            connection.execute("ROLLBACK")
        named=database.lstat()
        require((before.st_dev,before.st_ino)==(named.st_dev,named.st_ino),"database_path_changed")
        return {"imported":apply,"job_id":job_id,"motion_resolution":receipt,"original_job_unchanged":True,
                "new_jobs":0,"worker_invocations":0,"physical_outcome_established":False,"replay_permitted":False}
    finally:
        if connection is not None: connection.close()
        os.close(fd)
