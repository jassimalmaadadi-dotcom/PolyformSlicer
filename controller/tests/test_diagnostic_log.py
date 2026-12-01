import contextlib
import io
import unittest
from controller import diagnostic_log
from controller.tests.log_assertions import logged_events


class DiagnosticLogTests(unittest.TestCase):
    def test_known_records_have_utc_and_the_shared_session(self):
        events = ['direct_disabled', 'direct_unavailable reason=OSError',
                  'direct_unavailable reason=ModuleNotFoundError', 'direct_unavailable reason=other',
                  'direct_offer candidates=9 answer=33']
        with contextlib.redirect_stderr(io.StringIO()) as output:
            for event in events: diagnostic_log.report(event)
        self.assertEqual(logged_events(self, output.getvalue()), ''.join(x + '\n' for x in events))

    def test_invalid_records_and_private_values_are_not_emitted(self):
        with contextlib.redirect_stderr(io.StringIO()) as output:
            for event in [None, object(), 'direct_unavailable reason=secret',
                          'direct_unavailable reason=OSError\nsecret 192.0.2.1',
                          'direct_unavailable reason=192.0.2.1']:
                diagnostic_log.report(event)
        self.assertEqual(output.getvalue(), '')

    def test_broken_logging_does_not_interrupt_the_caller(self):
        class Broken:
            def write(self, value): raise OSError('private 192.0.2.1')
            def flush(self): raise OSError('private 192.0.2.1')
        with contextlib.redirect_stderr(Broken()):
            diagnostic_log.report('direct_disabled')
