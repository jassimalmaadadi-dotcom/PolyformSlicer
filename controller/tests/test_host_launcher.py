import hashlib
import os
from pathlib import Path
import shlex
import signal
import subprocess
import sys
import tempfile
import time
import unittest

from controller.host_launcher import checked_file


class HostLauncherTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.guardian = self.root / 'fake_guardian.py'
        self.manifest = self.root / 'manifest.json'
        self.manifest.write_text('{}'); self.manifest.chmod(0o600)
        self.launcher = Path(__file__).resolve().parents[1] / 'host_launcher.py'
        # The production launcher requires an owned, non-writable-by-others executable.
        # A CI toolcache may be owned by a different user. Use a private executable
        # that forwards the same arguments to the already-running test interpreter.
        test_python = shlex.quote(str(Path(sys.executable).resolve(strict=True)))
        self.interpreter = self.root / 'test-python'
        self.interpreter.write_text(f'#!/bin/sh\nexec {test_python} "$@"\n')
        self.interpreter.chmod(0o700)

    def command(self, content):
        self.guardian.write_text(content)
        return [sys.executable, '-I', '-B', str(self.launcher), '--interpreter', str(self.interpreter),
                '--guardian', str(self.guardian), '--manifest', str(self.manifest),
                '--guardian-sha256', hashlib.sha256(self.guardian.read_bytes()).hexdigest()]

    def test_child_exit_is_preserved(self):
        result = subprocess.run(self.command('raise SystemExit(7)'), capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 7)

    def test_child_runs_isolated_without_inherited_sensitive_environment(self):
        probe = ('import os, sys\n'
                 'assert "SYNTHETIC_TOKEN" not in os.environ\n'
                 'assert sys.flags.isolated\n'
                 'assert sys.dont_write_bytecode\n'
                 'print("isolated")')
        result = subprocess.run(self.command(probe),
            env={**os.environ, 'SYNTHETIC_TOKEN': 'not_a_real_secret'}, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 0); self.assertEqual(result.stdout.strip(), b'isolated')

    def test_stop_retires_only_owned_guardian(self):
        code = 'import signal,time; signal.signal(signal.SIGTERM, lambda *_: exit(0)); print("ready",flush=True); time.sleep(60)'
        child = subprocess.Popen(self.command(code), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.addCleanup(lambda: child.poll() is None and child.kill())
        self.assertEqual(child.stdout.readline().strip(), b'ready')
        child.send_signal(signal.SIGTERM)
        output, errors = child.communicate(timeout=5)
        self.assertEqual(child.returncode, 0); self.assertEqual(errors, b'')

    def test_changed_source_rejected_before_execution(self):
        command = self.command('raise SystemExit(99)')
        self.guardian.write_text('raise SystemExit(88)')
        result = subprocess.run(command, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 2); self.assertNotIn(b'88', result.stdout)

    def test_group_writable_interpreter_is_rejected_before_launch(self):
        command = self.command('raise SystemExit(99)')
        self.interpreter.chmod(0o770)
        result = subprocess.run(command, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 2)
        self.assertIn(b'sealed_runtime_unavailable', result.stdout)

    def test_symlink_and_writable_manifest_rejected(self):
        link = self.root / 'link'; link.symlink_to(self.manifest)
        with self.assertRaises(ValueError): checked_file(link)
        command = self.command('raise SystemExit(99)'); self.manifest.chmod(0o644)
        result = subprocess.run(command, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 2)


if __name__ == '__main__':
    unittest.main()
