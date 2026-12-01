"""Synthetic exact-job audit imports; no app, network, credentials or input."""
import copy
import hashlib
import json
import sqlite3
import unittest
from controller.server import motion_resolution as resolution
from controller.server.service import ControllerError, utc
from controller.server.tests import test_motion_service_integration as fixture

def uid(): return fixture.uid()


class MotionNoInputResolutionTests(unittest.TestCase):
    def setUp(self):
        self.h = fixture.MotionServiceIntegrationTests(methodName="runTest")
        self.h.setUp(); self.addCleanup(self.h.doCleanups)
        self.s = self.h.service
        self.raw = self.h.raw("home")
        self.job, _ = self.s.submit(self.raw)
        claim = self.s.claim_next(self.h.supervisor.worker_id)
        self.s.mark_running(self.job["id"], claim["claim_token"])
        self.s.complete(self.job["id"], claim["claim_token"], "uncertain", error="motion_worker_result_invalid")
        self.original = dict(self.s.db.execute("SELECT * FROM jobs WHERE id=?", (self.job["id"],)).fetchone())
        self.binding = dict(self.s.db.execute("SELECT * FROM job_motion_bindings WHERE job=?", (self.job["id"],)).fetchone())
        self.h.advance(1)
        self.evidence = self.evidence_for(self.original, self.binding)
        self.h.advance(1)

    def evidence_for(self, row, held):
        meta = json.loads(held["binding"])
        admitted = min(row["created"], meta["admitted_at"])
        att = {"schema_version":1,"kind":"motion_claim_absence_evidence","job_id":row["id"],
            "historical_state":"uncertain","historical_error":"motion_worker_result_invalid",
            "job_sha256":resolution.digest(resolution.canonical(row)),"binding_sha256":resolution.digest(held["binding"].encode()),
            "parameters_sha256":resolution.digest(held["parameters"]),"context_sha256":resolution.digest(held["context"]),
            "controller_session_id":meta["controller_session_id"],"serial_sha256":meta["serial_sha256"],
            "qualification_id":meta["qualification_id"],"manifest_sha256":"b"*64,"worker_sha256":"c"*64,
            "qualification_sha256":"d"*64,"database_device":1,"database_inode":2,"fresh_job_snapshot_rechecked":True,
            "admitted_at":admitted,"completed_at":row["updated"],"observed_at":self.h.wall,
            "claim_absent":True,"ledger_empty":True,"lineage_predates_admission":True,
            "lineage":[{"relative_to_host":p,"device":1,"inode":i+10,"uid":501,"mode":0o700,"links":2,
                "mtime_ns":int((admitted-20)*1e9),"ctime_ns":int((admitted-20)*1e9)}
                for i,p in enumerate((".","private","private/motion-state"))],
            "claim_filename":row["id"]+".json","automatic_resolution":False,"replay_permitted":False,
            "physical_outcome_established":False,"limits":["Synthetic evidence for software testing only."]}
        acceptance={"schema_version":1,"kind":"operator_accepted_motion_no_input_evidence","job_id":row["id"],
            "original_attestation_sha256":resolution.digest(resolution.canonical(att)),
            **{k:att[k] for k in ("manifest_sha256","worker_sha256","qualification_sha256","controller_session_id")},
            "continuity_receipt_sha256":"e"*64,"code_ordering_receipt_sha256":"f"*64,"accepted_at":self.h.wall,
            "runtime_continuity_verified":True,"durable_claim_before_actuator_verified":True,
            "no_claim_deletion_verified":True,"ordinary_filesystem_and_clock_assumptions_accepted":True,"no_replay":True}
        files=[{"path":"/synthetic/"+role,"role":role,"sha256":pin,
                "ctime_ns":int((admitted-10)*1e9),"mtime_ns":int((admitted-10)*1e9)}
                for role,pin in (("manifest","b"*64),("config","9"*64),("helper","c"*64),
                                 ("qualification","d"*64),("source","8"*64))]
        return {"schema_version":1,"kind":"operator_verified_motion_no_input","original_attestation":att,
                "revalidated_attestation":copy.deepcopy(att),"operator_acceptance":acceptance,"sealed_files":files}

    def apply(self, evidence=None):
        evidence = self.evidence if evidence is None else evidence
        return self.s.import_motion_no_input_resolution(self.job["id"], evidence,
            evidence_sha256=resolution.digest(resolution.canonical(evidence)))

    def unchanged(self):
        self.assertEqual(dict(self.s.db.execute("SELECT * FROM jobs WHERE id=?", (self.job["id"],)).fetchone()), self.original)
        self.assertEqual(dict(self.s.db.execute("SELECT * FROM job_motion_bindings WHERE job=?", (self.job["id"],)).fetchone()), self.binding)
        self.assertEqual(self.h.worker.calls, [])

    def fresh(self):
        self.h.advance(1); self.h.publish_worker(); self.h.receive()

    def assert_blocked(self):
        self.assertFalse(self.s.status()["capabilities"]["home"])
        with self.assertRaisesRegex(ControllerError,"printer_action_unresolved"):
            self.s.submit(self.h.raw("home"))

    def test_audit_exposes_only_receipt_preserves_original_and_never_replays(self):
        self.assertTrue(self.s.startup_navigation_blocked())
        self.assert_blocked()
        receipt=self.apply()
        self.assertEqual(set(receipt),set("schema_version kind job_id printer_id serial_sha256 resolved_at original_error evidence_sha256".split()))
        self.assertEqual(self.s.get_job(self.job["id"])["motion_resolution"],receipt)
        self.assertEqual(self.s.get_job(self.job["id"])["state"],"uncertain")
        self.assertFalse(self.s.startup_navigation_blocked())
        self.assert_blocked()  # Original report still predates resolution.
        prior,created=self.s.submit(self.raw)
        self.assertFalse(created); self.assertEqual(prior["motion_resolution"],receipt)
        changed=json.loads(self.raw); changed["parameters"]={"axes":["x"]}
        with self.assertRaisesRegex(ControllerError,"idempotency_conflict"): self.s.submit(json.dumps(changed).encode())
        self.assertIsNone(self.s.claim_next(self.h.supervisor.worker_id))
        self.fresh(); self.assertTrue(self.s.status()["capabilities"]["home"])
        self.unchanged()

    def test_only_later_review_and_new_job_can_be_claimed(self):
        old=self.h.raw("home")
        self.apply(); self.fresh()
        with self.assertRaisesRegex(ControllerError,"printer_action_unresolved"): self.s.submit(old)
        new,created=self.s.submit(self.h.raw("home")); self.assertTrue(created)
        claimed=self.s.claim_next(self.h.supervisor.worker_id)
        self.assertEqual(claimed["job"]["id"],new["id"])
        self.assertNotEqual(new["id"],self.job["id"]); self.unchanged()

    def test_same_import_is_idempotent_conflict_rejected_and_audit_is_append_only(self):
        first=self.apply(); self.h.advance(1); self.assertEqual(self.apply(),first)
        altered=copy.deepcopy(self.evidence); altered["operator_acceptance"]["continuity_receipt_sha256"]="7"*64
        with self.assertRaisesRegex(ControllerError,"motion_resolution_invalid"): self.apply(altered)
        for sql in ("UPDATE job_motion_resolutions SET body=body", "DELETE FROM job_motion_resolutions"):
            with self.assertRaisesRegex(sqlite3.IntegrityError,"motion_resolution_immutable"): self.s.db.execute(sql)
        self.unchanged()

    def test_wrong_digest_and_no_http_import_fields_rejected(self):
        with self.assertRaisesRegex(ControllerError,"motion_resolution_invalid"):
            self.s.import_motion_no_input_resolution(self.job["id"],self.evidence,evidence_sha256="0"*64)
        body=json.loads(self.h.raw("home")); body["motion_resolution"]=self.evidence
        with self.assertRaisesRegex(ControllerError,"invalid_job"): self.s.submit(json.dumps(body).encode())
        self.assertEqual(self.s.db.execute("SELECT count(*) FROM job_motion_resolutions").fetchone()[0],0)
        self.unchanged()

    def test_attestation_tampering_never_clears_fence(self):
        mutations=[lambda e:e["original_attestation"].update(claim_absent=False),
            lambda e:e["revalidated_attestation"].update(job_id=uid()),
            lambda e:e["revalidated_attestation"].update(binding_sha256="0"*64),
            lambda e:e["revalidated_attestation"].update(serial_sha256="0"*64),
            lambda e:e["revalidated_attestation"].update(observed_at=self.h.wall+1),
            lambda e:e["revalidated_attestation"]["lineage"][-1].update(ctime_ns=int(self.h.wall*1e9)),
            lambda e:e["operator_acceptance"].update(runtime_continuity_verified=False),
            lambda e:e["operator_acceptance"].update(no_replay=False),
            lambda e:e["sealed_files"][-1].update(ctime_ns=int(self.h.wall*1e9)),
            lambda e:e["sealed_files"].pop(0)]
        for mutate in mutations:
            with self.subTest(mutation=mutate):
                bad=copy.deepcopy(self.evidence); mutate(bad)
                with self.assertRaisesRegex(ControllerError,"motion_resolution_invalid"): self.apply(bad)
                self.assert_blocked()
        self.unchanged()

    def test_missing_or_changed_binding_blocks_import(self):
        self.s.db.execute("DELETE FROM job_motion_bindings WHERE job=?",(self.job["id"],))
        with self.assertRaisesRegex(ControllerError,"motion_resolution_invalid"): self.apply()
        self.s.db.execute("INSERT INTO job_motion_bindings VALUES(?,?,?,?)",tuple(self.binding.values()))
        self.s.db.execute("UPDATE job_motion_bindings SET context=? WHERE job=?",(b'{}',self.job["id"]))
        with self.assertRaisesRegex(ControllerError,"motion_resolution_invalid"): self.apply()

    def test_changed_historical_row_or_binding_invalidates_saved_resolution(self):
        self.apply(); self.fresh()
        self.s.db.execute("UPDATE jobs SET updated=updated+1 WHERE id=?",(self.job["id"],))
        self.assertNotIn("motion_resolution",self.s.get_job(self.job["id"]))
        self.assert_blocked(); self.assertTrue(self.s.startup_navigation_blocked())
        self.s.db.execute("UPDATE jobs SET updated=? WHERE id=?",(self.original["updated"],self.job["id"]))
        self.s.db.execute("UPDATE job_motion_bindings SET context=? WHERE job=?",(b'{}',self.job["id"]))
        self.assertNotIn("motion_resolution",self.s.get_job(self.job["id"])); self.assert_blocked()

    def test_future_resolution_and_wrong_selected_serial_remain_blocked(self):
        self.apply(); self.fresh()
        self.h.publish_worker(serial="b"*64)
        self.assertFalse(self.s.status()["capabilities"]["home"])
        self.h.wall-=10; self.h.now-=10
        self.assertNotIn("motion_resolution",self.s.get_job(self.job["id"]))
        self.assertTrue(self.s.startup_navigation_blocked()); self.unchanged()

    def test_import_refuses_any_pending_work_without_changing_history(self):
        # A read-only queued command is enough to require offline quiescence.
        row=dict(self.original); row.update(id=uid(),kind="refresh_status",state="accepted",error=None)
        self.s.db.execute("INSERT INTO jobs VALUES("+",".join("?"*len(row))+")",tuple(row.values()))
        with self.assertRaisesRegex(ControllerError,"motion_resolution_pending_work"): self.apply()
        self.assertEqual(self.s.db.execute("SELECT count(*) FROM job_motion_resolutions").fetchone()[0],0)
        self.unchanged()

    def test_other_unknown_motion_and_print_remain_fenced(self):
        self.apply(); self.fresh()
        for kind in ("home","jog","print","ams_dry_start"):
            with self.subTest(kind=kind):
                row=dict(self.original); row.update(id=uid(),kind=kind)
                self.s.db.execute("INSERT INTO jobs VALUES("+",".join("?"*len(row))+")",tuple(row.values()))
                self.assert_blocked(); self.assertTrue(self.s.startup_navigation_blocked())
                self.assertEqual(dict(self.s.db.execute("SELECT * FROM jobs WHERE id=?",(row["id"],)).fetchone()),row)
                self.s.db.execute("DELETE FROM jobs WHERE id=?",(row["id"],))
        self.unchanged()

    def test_corrupt_saved_audit_is_not_a_resolution(self):
        audit=resolution.make_audit(self.evidence,self.original,self.binding,self.h.wall)
        audit["receipt"]["evidence_sha256"]="0"*64
        self.s.db.execute("INSERT INTO job_motion_resolutions VALUES(?,?)",(self.job["id"],json.dumps(audit)))
        self.fresh(); self.assert_blocked()
        self.assertNotIn("motion_resolution",self.s.get_job(self.job["id"]))
        self.assertTrue(self.s.startup_navigation_blocked()); self.unchanged()

    def test_old_queued_creation_or_bound_context_cannot_be_revived_at_claim(self):
        receipt=self.apply(); self.fresh()
        for changed in ("created","context"):
            with self.subTest(changed=changed):
                new,_=self.s.submit(self.h.raw("home"))
                if changed=="created":
                    self.s.db.execute("UPDATE jobs SET created=? WHERE id=?",(self.original["created"],new["id"]))
                else:
                    held=self.s.db.execute("SELECT context FROM job_motion_bindings WHERE job=?",(new["id"],)).fetchone()
                    context=json.loads(held["context"]); context["observedAt"]=receipt["resolved_at"]
                    self.s.db.execute("UPDATE job_motion_bindings SET context=? WHERE job=?",
                        (json.dumps(context,sort_keys=True,separators=(",",":")).encode(),new["id"]))
                self.assertIsNone(self.s.claim_next(self.h.supervisor.worker_id))
                self.s.db.execute("UPDATE jobs SET state='failed',error='synthetic_cleanup' WHERE id=?",(new["id"],))
        self.unchanged()

    def test_generic_cloud_and_idle_gates_remain_required_after_resolution(self):
        self.apply(); self.fresh()
        self.h.publish_worker(cloud=False)
        with self.assertRaisesRegex(ControllerError,"cloud_state_unverified"):
            self.s._ready("home",self.job["printer_id"])
        self.h.publish_worker(state="printing")
        with self.assertRaisesRegex(ControllerError,"printer_not_idle"):
            self.s._ready("home",self.job["printer_id"])
        self.h.publish_worker()
        self.s._ready("home",self.job["printer_id"])
        self.unchanged()

    def test_guarded_print_requires_later_stage_review_and_exact_serial(self):
        self.apply(); self.fresh()
        # This fixture's serial hash is synthetic; choose a real string and
        # assert mismatch cannot be converted into a Print exception.
        review={"target":{"serial":"SYNTHETIC12345"},"observation":{"observed_at":utc(self.h.wall)}}
        stage={"id":uid(),"created_at":utc(self.h.wall)}
        self.assertTrue(self.s.print_tracking.blocked(self.job["printer_id"],stage=stage,review_value=review))
        self.assertTrue(self.s.print_tracking.blocked(self.job["printer_id"]))
        self.unchanged()

    def test_insert_failure_rolls_back_without_job_or_binding_changes(self):
        self.s.db.execute("CREATE TRIGGER synthetic_reject_resolution BEFORE INSERT ON job_motion_resolutions BEGIN SELECT RAISE(ABORT,'synthetic_failure'); END")
        with self.assertRaisesRegex(sqlite3.IntegrityError,"synthetic_failure"): self.apply()
        self.assertEqual(self.s.db.execute("SELECT count(*) FROM job_motion_resolutions").fetchone()[0],0)
        self.assertTrue(self.s.startup_navigation_blocked()); self.assert_blocked(); self.unchanged()

    def test_receipt_does_not_override_missing_stale_or_busy_current_reports(self):
        self.apply(); self.fresh()
        self.h.receive(gcode_state="RUNNING")
        self.assertFalse(self.s.status()["capabilities"]["home"])
        self.h.receive(gcode_state="IDLE",upgrade_state={"dis_state":2})
        self.assertFalse(self.s.status()["capabilities"]["home"])
        self.h.receive(upgrade_state={"dis_state":0}); self.h.advance(16); self.h.publish_worker()
        self.assertFalse(self.s.status()["capabilities"]["home"])
        self.assertEqual(self.s.get_job(self.job["id"])["motion_resolution"]["kind"],"verified_no_input")
        self.unchanged()

    def test_print_guard_only_ignores_exact_motion_resolution_for_later_review(self):
        # A second isolated fixture serial uses a real digest so the Print
        # review-to-reported-serial comparison is exercised without mocking it.
        serial="SYNTHETIC12345"; meta=json.loads(self.binding["binding"])
        meta["serial_sha256"]=hashlib.sha256(serial.encode()).hexdigest()
        self.binding["binding"]=json.dumps(meta,sort_keys=True,separators=(",",":"))
        self.s.db.execute("UPDATE job_motion_bindings SET binding=? WHERE job=?",(self.binding["binding"],self.job["id"]))
        self.evidence=self.evidence_for(self.original,self.binding); self.h.advance(1)
        receipt=self.apply(); self.fresh()
        stage={"id":uid(),"created_at":utc(self.h.wall)}
        review={"target":{"serial":serial},"observation":{"observed_at":utc(self.h.wall)}}
        self.assertFalse(self.s.print_tracking.blocked(self.job["printer_id"],stage=stage,review_value=review))
        for changed in ("stage","review","serial"):
            with self.subTest(changed=changed):
                st,rv=copy.deepcopy(stage),copy.deepcopy(review)
                if changed=="stage":st["created_at"]=receipt["resolved_at"]
                elif changed=="review":rv["observation"]["observed_at"]=receipt["resolved_at"]
                else:rv["target"]["serial"]="ANOTHER12345"
                self.assertTrue(self.s.print_tracking.blocked(self.job["printer_id"],stage=st,review_value=rv))
        self.unchanged()

    def test_offline_import_requires_stopped_controller_and_changes_only_audit(self):
        from controller.server.motion_resolution_import import import_offline

        job_id = self.job["id"]
        with self.assertRaises(BlockingIOError):
            import_offline(self.s.root.resolve(), job_id, self.evidence, wall=lambda: self.h.wall)
        state = self.s.root.resolve()
        self.s.close()
        dry = import_offline(state, job_id, self.evidence, wall=lambda: self.h.wall)
        self.assertFalse(dry["imported"])
        result = import_offline(state, job_id, self.evidence, apply=True, wall=lambda: self.h.wall)
        self.assertTrue(result["imported"])
        self.h.service = self.h.new_service()
        self.s = self.h.service
        self.assertEqual(self.s.db.execute("SELECT count(*) FROM jobs").fetchone()[0], 1)
        self.assertEqual(self.s.db.execute("SELECT count(*) FROM job_motion_resolutions").fetchone()[0], 1)
        self.assertEqual(self.s.get_job(job_id)["motion_resolution"], result["motion_resolution"])
        self.unchanged()

    def test_resolution_survives_restart_without_new_job_or_receipt_timestamp(self):
        receipt=self.apply(); self.s.close(); self.h.service=self.h.new_service(); self.s=self.h.service
        self.assertEqual(self.s.get_job(self.job["id"])["motion_resolution"],receipt)
        self.assertEqual(self.s.db.execute("SELECT count(*) FROM jobs").fetchone()[0],1)
        self.assertFalse(self.s.startup_navigation_blocked()); self.unchanged()
