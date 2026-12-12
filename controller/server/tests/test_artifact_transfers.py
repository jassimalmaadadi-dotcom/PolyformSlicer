"""Offline byte/ledger tests: no sockets, helper, printer or credentials."""
import hashlib
import io
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
import uuid
import zipfile
from controller.server.service import ControllerService, ControllerError
from controller.server.artifact_transfers import CHUNK_BYTES


class ArtifactTransferTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name); self.root.chmod(0o700)
        self.controller = str(uuid.uuid4())
        self.service = ControllerService(self.root, self.controller, free_space_reserve_bytes=0)
        self.addCleanup(lambda: self.service.close())
        self.transfers = self.service.transfers(); self.id = str(uuid.uuid4())
        output = io.BytesIO()
        with zipfile.ZipFile(output, 'w', compression=zipfile.ZIP_STORED) as z:
            z.writestr('[Content_Types].xml', b'<Types/>')
            z.writestr('Metadata/plate_1.gcode', b'G1 X1 Y1\n' * 150000)
        self.data = output.getvalue()
        self.manifest = {'sha256': hashlib.sha256(self.data).hexdigest(), 'byte_count': len(self.data)}

    def begin(self): return self.transfers.begin(self.id, self.manifest)
    def put(self, start, count=CHUNK_BYTES):
        block = self.data[start:start+count]
        return self.transfers.put(self.id, start, hashlib.sha256(block).hexdigest(), len(block), io.BytesIO(block))
    def fill(self):
        for start in range(0, len(self.data), CHUNK_BYTES): self.put(start)

    def test_duplicate_chunks_and_complete_are_idempotent_and_do_not_create_jobs(self):
        self.assertEqual(self.begin()['committed_bytes'], 0)
        self.assertEqual(self.put(0)['committed_bytes'], CHUNK_BYTES)
        self.assertEqual(self.put(0)['committed_bytes'], CHUNK_BYTES)
        self.assertEqual(self.begin()['committed_bytes'], CHUNK_BYTES)
        self.put(CHUNK_BYTES)
        result = self.transfers.complete(self.id)
        self.assertEqual(result['state'], 'completed')
        self.assertEqual(result['artifact']['sha256'], self.manifest['sha256'])
        self.assertEqual(self.transfers.complete(self.id), result)
        self.assertEqual(self.service.db.execute('SELECT COUNT(*) FROM jobs').fetchone()[0], 0)
        self.assertFalse(self.transfers._path(self.id).exists())

    def test_resume_preserves_full_windows_file_id(self):
        from unittest.mock import patch

        original_info = self.transfers._file_info
        device = (1 << 64) + 17
        inode = (1 << 107) + 39

        def wide_identity(fd):
            return SimpleNamespace(st_dev=device, st_ino=inode, st_size=original_info(fd).st_size)

        with patch.object(self.transfers, "_file_info", side_effect=wide_identity):
            self.assertEqual(self.begin()["committed_bytes"], 0)
            self.assertEqual(self.put(0)["committed_bytes"], CHUNK_BYTES)
            row = self.transfers._row(self.id)
            self.assertEqual((row["device"], row["inode"]), (str(device).encode("ascii"), str(inode).encode("ascii")))

            inode += 1
            with self.assertRaises(ControllerError) as failure:
                self.put(CHUNK_BYTES)
            self.assertEqual(failure.exception.code, "transfer_file_changed")
            self.assertEqual(self.transfers.get(self.id)["committed_bytes"], CHUNK_BYTES)

    def test_restart_resumes_committed_offset_and_discards_uncommitted_tail(self):
        self.begin(); self.put(0)
        with open(self.transfers._path(self.id), 'ab') as stream: stream.write(b'crash-tail'); stream.flush(); os.fsync(stream.fileno())
        self.service.close()
        self.service = ControllerService(self.root, self.controller, free_space_reserve_bytes=0)
        self.transfers = self.service.transfers()
        self.assertEqual(self.transfers.get(self.id)['committed_bytes'], CHUNK_BYTES)
        self.put(CHUNK_BYTES)
        self.assertEqual(self.transfers.complete(self.id)['state'], 'completed')

    def test_offset_hash_size_and_manifest_conflicts_leave_committed_offset(self):
        self.begin(); self.put(0)
        for action in [lambda: self.transfers.begin(self.id, {**self.manifest, 'sha256': 'a'*64}),
                       lambda: self.put(CHUNK_BYTES+1),
                       lambda: self.transfers.put(self.id, 0, hashlib.sha256(b'x').hexdigest(), 1, io.BytesIO(b'x')),
                       lambda: self.transfers.put(self.id, CHUNK_BYTES, 'a'*64, 1, io.BytesIO(b'x')),
                       lambda: self.transfers.put(self.id, CHUNK_BYTES, 'a'*64, CHUNK_BYTES+1, io.BytesIO())]:
            with self.assertRaises(ControllerError): action()
        self.assertEqual(self.transfers.get(self.id)['committed_bytes'], CHUNK_BYTES)

    def test_short_body_and_cancel_never_publish_artifact(self):
        self.begin()
        with self.assertRaises(ControllerError): self.transfers.put(self.id, 0, 'a'*64, 2, io.BytesIO(b'x'))
        self.assertEqual(self.transfers.get(self.id)['committed_bytes'], 0)
        self.transfers.cancel(self.id)
        self.assertEqual(self.begin()['state'], 'cancelled')
        with self.assertRaises(ControllerError): self.put(0)
        self.assertEqual(self.service.db.execute('SELECT COUNT(*) FROM artifacts').fetchone()[0], 0)

    def test_symlink_or_replaced_inode_is_rejected_without_touching_target(self):
        self.begin(); path = self.transfers._path(self.id)
        target = self.root/'unrelated'; target.write_bytes(b'kept'); target.chmod(0o600)
        path.unlink(); path.symlink_to(target)
        with self.assertRaises((OSError, ControllerError)): self.put(0)
        self.assertEqual(target.read_bytes(), b'kept')

    def test_final_hash_and_archive_validation_still_run(self):
        self.begin(); self.fill()
        with open(self.transfers._path(self.id), 'r+b') as stream: stream.write(b'bad')
        with self.assertRaises(ControllerError): self.transfers.complete(self.id)
        self.assertEqual(self.service.db.execute('SELECT COUNT(*) FROM artifacts').fetchone()[0], 0)
        other = str(uuid.uuid4()); raw = b'not a sliced archive'
        self.transfers.begin(other, {'sha256': hashlib.sha256(raw).hexdigest(), 'byte_count': len(raw)})
        self.transfers.put(other, 0, hashlib.sha256(raw).hexdigest(), len(raw), io.BytesIO(raw))
        with self.assertRaises(ControllerError): self.transfers.complete(other)

    def test_budget_is_checked_before_large_allocation(self):
        self.service.storage.storage_budget_bytes = 1024
        with self.assertRaises(ControllerError): self.begin()
        self.assertFalse(self.transfers._path(self.id).exists())

    def test_slow_chunk_deadline_does_not_commit_partial_bytes(self):
        from unittest.mock import patch
        self.begin()
        with patch('controller.server.artifact_transfers.time.monotonic',side_effect=[0,0,61]):
            with self.assertRaises(ControllerError) as raised:self.put(0)
        self.assertEqual(raised.exception.code,'transfer_chunk_deadline')
        self.assertEqual(self.transfers.get(self.id)['committed_bytes'],0)

    def test_four_cancelled_or_crashed_sessions_free_capacity_without_printer_history_mutation(self):
        from controller.server.artifact_transfers import IDLE_SECONDS
        ids=[str(uuid.uuid4()) for _ in range(4)]
        for identifier in ids:
            self.transfers.begin(identifier,self.manifest)
            self.transfers.put(identifier,0,hashlib.sha256(self.data[:1]).hexdigest(),1,io.BytesIO(self.data[:1]))
        with self.assertRaises(ControllerError):self.begin()
        self.transfers.cancel(ids[0]);self.begin()
        self.service.close()
        self.service=ControllerService(self.root,self.controller,free_space_reserve_bytes=0)
        self.transfers=self.service.transfers()
        self.service.wall=lambda:__import__('time').time()+IDLE_SECONDS+1
        fresh=str(uuid.uuid4());self.transfers.begin(fresh,self.manifest)
        for identifier in ids+[self.id]:
            self.assertEqual(self.transfers.get(identifier)['state'],'cancelled')
            self.assertFalse(self.transfers._path(identifier).exists())
        self.assertEqual(self.transfers.db.execute('SELECT COUNT(*) FROM artifact_transfers').fetchone()[0],6)
        self.assertEqual(self.service.db.execute('SELECT COUNT(*) FROM jobs').fetchone()[0],0)
        self.assertEqual(self.service.db.execute('SELECT COUNT(*) FROM artifacts').fetchone()[0],0)

    def test_expiry_never_removes_admitted_artifacts_or_recent_chunks(self):
        from controller.server.artifact_transfers import IDLE_SECONDS
        self.begin();self.fill();admitted=self.transfers.complete(self.id)
        started=self.service.wall();self.service.wall=lambda:started+IDLE_SECONDS+1
        self.assertEqual(self.transfers.get(self.id),admitted)
        self.assertEqual(self.service.db.execute('SELECT COUNT(*) FROM artifacts').fetchone()[0],1)
        fresh=str(uuid.uuid4());self.transfers.begin(fresh,self.manifest)
        self.service.wall=lambda:started+IDLE_SECONDS*2
        self.transfers.put(fresh,0,hashlib.sha256(self.data[:1]).hexdigest(),1,io.BytesIO(self.data[:1]))
        self.service.wall=lambda:started+IDLE_SECONDS*2+2
        self.assertEqual(self.transfers.get(fresh)['state'],'uploading')
