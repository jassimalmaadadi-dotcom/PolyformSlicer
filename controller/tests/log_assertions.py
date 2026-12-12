import datetime
import re
from controller import diagnostic_log


def logged_events(test, value):
    """Validate every UTC/session envelope before comparing original events."""
    result = []
    for line in value.splitlines():
        match = re.fullmatch(r'(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z) session=([0-9a-f]{12}) (.+)', line)
        test.assertIsNotNone(match, 'Every record must have a bounded UTC/session envelope')
        datetime.datetime.strptime(match[1], '%Y-%m-%dT%H:%M:%S.%fZ')
        test.assertEqual(match[2], diagnostic_log.SESSION_ID)
        result.append(match[3] + '\n')
    return ''.join(result)


