"""Best-effort, allowlisted count-only diagnostics to the inherited stderr."""
import datetime
import re
import sys
import uuid

SESSION_ID = uuid.uuid4().hex[:12]
_SIMPLE = re.compile(r'(?:relay_stream_window=\d+|direct_disabled|direct_unavailable(?: reason=(?:OSError|ModuleNotFoundError|other))?|remote_connector_runtime_failed|remote_connector_configuration_or_authorization_failed|remote_target_unreachable(?: errno=\d+)?|direct_closed code=\d+|direct_started family=(?:dual|v4)|direct_connection family=(?:v4|v6)|direct_untrusted reason=(?:refused|timeout)|direct_ready candidates=\d+|direct_offer candidates=\d+ answer=\d+)\Z', re.ASCII)
_KIND = r'(?:initial_token|initial|retry|vn|handshake|long|short|stun|other|punch)'
_RX = rf'(?:exact|ip_port_differs|same64_other_addr|unrelated)\.[46]\.{_KIND}=\d+'
_TX = rf'(?:4|6)\.(?:{_KIND}|dropped|unpinned)=\d+'
_LIFE = r'[46]\.(?:created|handshake|closed|early_close|pending)=\d+'
_DIAG = re.compile(rf'direct_diag offered\[v4pub=\d+ v4priv=\d+ v6=\d+\] links=\d+ rx\[(?:none|{_RX}(?: {_RX})*)\] tx\[(?:none|{_TX}(?: {_TX})*)\] life\[(?:none|{_LIFE}(?: {_LIFE})*)\]\Z', re.ASCII)

def report(message):
    """Drop invalid records and all logging failures; never affect callers."""
    try:
        if not isinstance(message, str) or len(message) > 8192 or not (_SIMPLE.fullmatch(message) or _DIAG.fullmatch(message)):
            return
        stamp = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec='milliseconds').replace('+00:00', 'Z')
        print(f'{stamp} session={SESSION_ID} {message}', file=sys.stderr, flush=True)
    except Exception:
        pass
