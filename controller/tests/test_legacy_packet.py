from pathlib import Path
import tempfile
import unittest
from controller.companion_legacy_migration import file_seal, verify
from controller.companion_update import canonical,digest,UpdateError
class LegacyPacketTests(unittest.TestCase):
    def setUp(self):self.tmp=tempfile.TemporaryDirectory();self.root=Path(self.tmp.name).resolve()
    def tearDown(self):self.tmp.cleanup()
    def packet(self,verified=True):
        source=self.root/'runtime.py';source.write_text('synthetic source');source.chmod(0o600)
        raw=canonical({'legacy_rollback_baseline_verified':verified,'files':{str(source):file_seal(source)},'jobs':{},'signatures':[]})
        (self.root/'baseline.json').write_bytes(raw);return source,digest(raw)
    def test_exact_attested_file_rechecks_without_any_service_action(self):
        source,seal=self.packet();result=verify(self.root,seal,runner=lambda *args,**kwargs:self.fail('unexpected service operation'))
        self.assertTrue(result['baseline_unchanged']);self.assertFalse(result['service_changes']);self.assertFalse(result['candidate_qualified'])
    def test_changed_source_and_unreviewed_baseline_refused(self):
        source,seal=self.packet();source.write_text('changed source')
        with self.assertRaisesRegex(UpdateError,'baseline_changed'):verify(self.root,seal)
        with self.assertRaisesRegex(UpdateError,'review_changed'):verify(self.root,'a'*64)
    def test_unqualified_rollback_requires_repair(self):
        source,seal=self.packet(verified=False)
        with self.assertRaisesRegex(UpdateError,'repair_required'):verify(self.root,seal)
if __name__=='__main__':unittest.main()
