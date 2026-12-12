"""Release identity served over paired TLS; never inferred from marketing version."""
import hashlib
import json
from pathlib import Path
import re

CLIENT_CONTRACT = 2

def identity(path=None):
    path = Path(path) if path is not None else Path(__file__).with_name('companion-build.json')
    try:
        value = json.loads(path.read_bytes())
        required = {'build_id', 'version', 'client_min', 'client_max', 'remote_protocol', 'data_read_min', 'data_read_max', 'data_write'}
        if set(value) != required or re.fullmatch(r'[0-9a-f]{64}', value['build_id']) is None:
            raise ValueError()
        if not isinstance(value['version'], str) or not 1 <= len(value['version']) <= 64: raise ValueError()
        if any(type(value[k]) is not int or value[k] < 1 for k in required - {'build_id','version'}): raise ValueError()
        if not value['client_min'] <= value['client_max'] or not value['data_read_min'] <= value['data_write'] <= value['data_read_max']: raise ValueError()
        return value
    except FileNotFoundError:
        # Source checkouts are identifiable, but are never claimed as releases.
        return {'build_id': hashlib.sha256(Path(__file__).read_bytes()).hexdigest(), 'version': 'development',
                'client_min': 1, 'client_max': CLIENT_CONTRACT, 'remote_protocol': 3,
                'data_read_min': 1, 'data_read_max': 1, 'data_write': 1}
