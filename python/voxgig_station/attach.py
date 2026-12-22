# The library's half of the wire (design station.md 8,
# docs/design/station-attach.md): discovery, the proof-of-token handshake,
# one session per instance, event batches, and the /v1/forward envelope.
#
# A port of typescript/src/attach.ts, which is canonical. The decisions in
# this module are pure, so the corpus's `degrade`, `envelope` and `redact`
# sections run them as they are; proxylink.py holds the link itself.

import base64
import hashlib
import hmac
import json
import os
import re
import sys
from urllib.parse import urlsplit

from .descriptor import number_text
from .error import is_known_code
from .secrets import encode_query_value, substitute

PROTOCOL = '1'
DEFAULT_URL = 'http://127.0.0.1:8299'

# Milliseconds, as the canonical's are.
PROBE_TIMEOUT = 1000
ATTACH_WAIT = 3000
CALL_TIMEOUT = 5000
# The proxy's own upstream timeout is 30s; a relayed body may run past this.
FORWARD_TIMEOUT = 35000
FLUSH_DELAY = 250
QUEUE_MAX = 1000
CLOSE_WAIT = 1000
BACKOFF_MIN = 1000
BACKOFF_MAX = 30000
# The proxy holds a long-poll for 25s by default.
POLL_TIMEOUT = 35000

_PROOF = re.compile('[0-9a-f]{64}')
_DIGITS = re.compile('[0-9]+')


def token_path():
    return os.path.join(os.path.expanduser('~'), '.voxgig', 'station', 'token')


def proof(token, nonce):
    return hmac.new(token.encode('utf-8'), nonce.encode('utf-8'),
                    hashlib.sha256).hexdigest()


def app_name(root, main=None):
    """The `app` a registration names: the project name in the nearest
    pyproject.toml up from the application root, within its repository,
    else the main script's file name."""
    if main is None:
        main = sys.argv[0] if sys.argv else ''
    folder = os.path.abspath(root)
    while True:
        name = _project_name(os.path.join(folder, 'pyproject.toml'))
        if name is not None:
            return name
        parent = os.path.dirname(folder)
        if os.path.exists(os.path.join(folder, '.git')) or parent == folder:
            break
        folder = parent
    return os.path.basename(main or '')


def discover(proxy, env):
    """Design 8.1: an explicit URL, else VOXGIG_STATION_URL, else loopback."""
    if 'auto' != proxy and 'require' != proxy:
        return proxy
    return env if env is not None and '' != env else DEFAULT_URL


def opening(proxy, env, token):
    """station-attach.md 1: where the link starts, before any probe answers."""
    if 'off' == proxy:
        return {'link': 'off'}
    url = discover(proxy, env)
    if _http_base(url) is None:
        return {'link': 'solo', 'url': url,
                'cause': 'not found: "' + url + '" is not an http(s) URL'}
    if token:
        return {'link': 'probing', 'url': url}
    return {'link': 'solo', 'url': url, 'cause': 'not found'}


def probe_request(token, nonce):
    """station-attach.md 1: the probe carries a nonce for the proof, and
    no token."""
    path = '/v1/health?nonce=' + nonce
    return {'method': 'GET', 'path': path, 'headers': wire_headers(token, path, {})}


def verdict(token, nonce, health):
    """station-attach.md 1: the link after the probe's answer, or after none."""
    if health is None:
        return {'link': 'solo', 'cause': 'not found'}
    if health.get('status') in (401, 403):
        return {'link': 'solo', 'cause': 'auth failed'}
    failure = _wire_error(health.get('body'))
    if failure is not None and 'station_protocol' == failure['code']:
        return {'link': 'solo', 'cause': 'protocol ' + PROTOCOL + ' not accepted'}
    got = health.get('proof')
    got = got if isinstance(got, str) else ''
    if _PROOF.fullmatch(got) is None or \
            not hmac.compare_digest(got, proof(token, nonce)):
        return {'link': 'solo', 'cause': 'proof-of-token failed'}
    return {'link': 'attached'}


def route(proxy, link, rung, live):
    """station-attach.md 1 and 4: how one operation goes, by the link's state."""
    if 'attached' == link:
        return {'then': 'forward' if live else 'direct'}
    if 'require' != proxy and not (live and 'R2' == rung):
        return {'then': 'direct'}
    return {'then': 'wait'} if 'probing' == link else {'raise': 'station_no_proxy'}


def aside(proxy, rung):
    """station-attach.md 7: an operation the envelope cannot carry."""
    if _strict(proxy, rung):
        return {'raise': 'station_no_proxy'}
    return {'then': 'direct', 'warn': True}


def after(proxy, rung, attempt, outcome):
    """station-attach.md 5 and 6: what is left to do after a forward that
    did not answer. The outcome is {'refused': code} or
    {'lost': {'delivered': bool}}."""
    strictly = _strict(proxy, rung)
    lost = outcome.get('lost')
    if lost is not None:
        if strictly:
            return {'detach': True, 'raise': 'station_no_proxy'}
        return {'detach': True,
                'then': 'transport' if lost.get('delivered') else 'direct'}
    code = outcome.get('refused')
    if 0 == attempt and code in ('station_no_session', 'station_grant_expired'):
        return {'then': 'renew'}
    if 'station_upstream' == code:
        return {'then': 'transport'}
    if is_known_code(code):
        return {'raise': code}
    if code in ('station_forward_invalid', 'station_register_invalid'):
        return {'raise': 'station_protocol'}
    if strictly:
        return {'detach': True, 'raise': 'station_no_proxy'}
    return {'detach': True, 'then': 'direct'}


def reprobes(proxy, ever):
    """station-attach.md 6: under auto, a link that never attached is not
    probed again."""
    return bool(ever) or 'require' == proxy


def next_backoff(wait):
    """The reprobe backoff of station-attach.md 6."""
    return min(wait * 2, BACKOFF_MAX)


def placed(rung, url, headers, placeholder, value, carries=None):
    """station-attach.md 4 and 7: an attached operation's headers, and what
    Station-Redact and Station-Credential carry."""
    headers = headers or {}
    urls = carried(carries, 'url')
    if 'R1' == rung:
        sent = substitute(url, headers, placeholder, value)
        query = sent['url'] != url
        if query and not urls:
            return {'gap': 'url'}
        names = _redact_names([name for name, text in sent['headers'].items()
                               if text != headers.get(name)])
        if query:
            return {'headers': sent['headers'], 'redact': names, 'credential': value}
        return {'headers': sent['headers'], 'redact': names}
    if 'R2' == rung and not urls and \
            substitute(url, None, placeholder, '\u0000')['url'] != url:
        return {'gap': 'url'}
    return {'headers': dict(headers), 'redact': []}


def envelope_of(url, method, headers, body, carries=None):
    """station-attach.md 4: protocol 1's envelope, or None for a body it
    cannot carry."""
    sent = _envelope_body(body, carried(carries, 'body'))
    if sent is None:
        return None
    return {
        'url': url,
        'method': str(method or 'GET').upper(),
        'headers': _envelope_headers(headers or {}),
        'body': sent,
    }


def carried(carries, what):
    """station-attach.md 2: does the binding say the proxy carries this?"""
    return isinstance(carries, (list, tuple)) and what in carries


def forward_headers(session, instance, corr, grant, redact, credential=None):
    """station-attach.md 4: the headers one POST /v1/forward adds."""
    headers = {
        'station-session': session,
        'station-plugin': instance,
        'content-type': 'application/json',
    }
    if corr is not None and '' != corr:
        headers['station-corr'] = corr
    if grant is not None:
        headers['station-grant'] = grant
    names = _redact_names(redact or [])
    if names:
        headers['station-redact'] = ', '.join(names)
    if credential is not None:
        headers['station-credential'] = encode_query_value(credential)
    return headers


def wire_headers(token, path, headers):
    """Design 8.1: every call names the protocol, and every call but the
    probe carries the token."""
    out = dict(headers or {})
    out['station-protocol'] = PROTOCOL
    if not path.startswith('/v1/health'):
        out['authorization'] = 'Bearer ' + token
    return out


def answer_of(raw, body):
    """station-attach.md 4 and 5: the proxy's answer to a forward, from its
    raw header pairs, flattened."""
    status_text = _header(raw, 'station-status')
    if status_text is None:
        failure = _wire_error(body)
        if failure is None:
            return {'lost': {'delivered': True}}
        return {'refused': failure['code'], 'message': failure['message']}
    status = int(status_text) if _DIGITS.fullmatch(status_text) else 0
    if not 200 <= status <= 599:
        return {'refused': 'station_upstream',
                'message': 'upstream status ' + status_text + ' cannot be carried'}
    headers = []
    for i in range(0, len(raw) - 1, 2):
        name = raw[i].lower()
        if name.startswith('station-up-'):
            headers.append([name[len('station-up-'):], raw[i + 1]])
    return {'response': {'status': status, 'headers': headers,
                         'empty': status in (204, 205, 304)}}


def read_token():
    try:
        with open(token_path(), encoding='utf-8') as handle:
            text = handle.read().strip()
    except (OSError, UnicodeDecodeError):
        return None
    return text or None


def _strict(proxy, rung):
    # R2 and `require` never send around the proxy.
    return 'require' == proxy or 'R2' == rung


def _http_base(url):
    try:
        base = urlsplit(url)
        base.port
    except (TypeError, ValueError):
        return None
    if base.scheme not in ('http', 'https') or not base.hostname:
        return None
    return base


def _redact_names(names):
    # The proxy reads the names case-insensitively; one spelling and order
    # keeps ports alike.
    return sorted(set(name.lower() for name in names))


def _envelope_body(body, bytes_carried):
    # Text travels as a JSON string when it encodes as UTF-8, as the SDK's
    # own send needs, and so do bytes that are UTF-8, byte order mark
    # included; other bytes only as base64.
    if body is None:
        return ''
    if isinstance(body, str):
        try:
            body.encode('utf-8')
        except UnicodeEncodeError:
            return None
        return body
    if isinstance(body, (bytes, bytearray, memoryview)):
        raw = bytes(body)
        try:
            return raw.decode('utf-8')
        except UnicodeDecodeError:
            if bytes_carried:
                return {'base64': base64.b64encode(raw).decode('ascii')}
    return None


def _envelope_headers(headers):
    # The proxy's client negotiates compression itself and hands back plain
    # bytes.
    out = {}
    for name, value in headers.items():
        if value is None or 'accept-encoding' == name.lower():
            continue
        if isinstance(value, (list, tuple)):
            out[name] = [_header_text(item) for item in value]
        else:
            out[name] = _header_text(value)
    return out


def _header_text(value):
    # What String(value) gives in the canonical, for the values a header holds.
    if isinstance(value, str):
        return value
    if isinstance(value, bool):
        return 'true' if value else 'false'
    if value is None:
        return 'null'
    if isinstance(value, (int, float)):
        return number_text(value)
    return str(value)


def _project_name(file):
    try:
        with open(file, encoding='utf-8') as handle:
            lines = handle.read().splitlines()
    except (OSError, UnicodeDecodeError):
        return None
    table = None
    for line in lines:
        text = line.split('#', 1)[0].strip()
        if text.startswith('['):
            table = re.sub(r'\s', '', text)
            continue
        if '[project]' != table:
            continue
        found = re.fullmatch(r'name\s*=\s*(["\'])(.+?)\1', text)
        if found is not None:
            return found.group(2)
    return None


def _header(raw, name):
    for i in range(0, len(raw) - 1, 2):
        if raw[i].lower() == name:
            return raw[i + 1]
    return None


def _no_constant(name):
    raise ValueError('not JSON: ' + name)


def _wire_error(body):
    if body is None:
        return None
    text = body if isinstance(body, str) else bytes(body).decode('utf-8', 'replace')
    try:
        parsed = json.loads(text, parse_constant=_no_constant)
    except ValueError:
        return None
    failure = parsed.get('error') if isinstance(parsed, dict) else None
    if isinstance(failure, dict) and isinstance(failure.get('code'), str):
        message = failure.get('message')
        return {'code': failure['code'],
                'message': message if isinstance(message, str) else ''}
    return None
