import os
from pathlib import Path
import tempfile
import unittest
from controller.server.model_restrictions import ModelRestrictions

class ModelRestrictionsTests(unittest.TestCase):
    def test_restriction_survives_reopen_and_does_not_affect_other_serial(self):
        with tempfile.TemporaryDirectory() as root:
            os.chmod(root, 0o700)
            first = ModelRestrictions(root)
            self.assertFalse(first.restricted('a' * 64))
            self.assertTrue(first.remember('a' * 64)); first.close()
            second = ModelRestrictions(root)
            self.assertTrue(second.restricted('a' * 64))
            self.assertFalse(second.restricted('b' * 64))
            marker = Path(root) / 'model-restrictions' / ('a' * 64)
            self.assertEqual(marker.stat().st_mode & 0o777, 0o600)
            self.assertEqual(marker.stat().st_size, 0)
            second.close()

    def test_nonprivate_or_symlink_marker_fails_closed(self):
        with tempfile.TemporaryDirectory() as root:
            os.chmod(root, 0o700)
            registry = ModelRestrictions(root)
            os.symlink('/does-not-exist', Path(root) / 'model-restrictions' / ('c' * 64))
            self.assertTrue(registry.restricted('c' * 64))
            self.assertTrue(registry.failed)
            self.assertTrue(registry.restricted('d' * 64))
            registry.close()
