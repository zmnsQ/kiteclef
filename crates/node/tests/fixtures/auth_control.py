"""Loopback-only control fixture for rd-node's account RPC and WebSocket tests."""
import base64
import hashlib
import json
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ACCOUNT = "029b680d-7f3b-4d13-80af-bb90127ba0b5"
TRUST_ID = "00e5384a-6f16-418f-86da-c628b9d6882a"
CHALLENGE = "5ab32893-199c-4e98-be36-642282104c99"
EMAIL = "owner@example.test"
EXPIRY = "2099-01-01T00:00:00Z"
state = dict(devices={}, issued_access=[], refresh=None, trust=None, access=None, rotations=0,
             resends=0, logouts=[], sockets=0, ttl=900, revoke=False, trust_used=False,
             idem={}, refresh_keys=[])


def issued(legacy=False):
    state['access'] = uuid.uuid4().hex
    state['issued_access'].append('Bearer ' + state['access'])
    if legacy:
        return dict(access_token=state['access'], expires_in=900,
                    account_id=ACCOUNT, token_type='Bearer')
    state['refresh'] = uuid.uuid4().hex
    return dict(token=state['access'], expires_in=state['ttl'],
                refresh_token=state['refresh'], refresh_expires_at=EXPIRY,
                user=dict(id=ACCOUNT, email=EMAIL))


class Control(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *_):
        pass

    def reply(self, status, payload=None):
        raw = json.dumps(payload).encode() if payload is not None else b''
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def handle_rpc(self):
        raw = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        body = json.loads(raw) if raw else {}
        base, _, path = self.path.lstrip('/').partition('/')
        legacy = base == 'legacy'
        if path == 'signal':
            if self.headers.get('Authorization') != 'Bearer fixture-ticket':
                return self.reply(401)
            key = self.headers['Sec-WebSocket-Key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'
            self.send_response(101)
            self.send_header('Upgrade', 'websocket')
            self.send_header('Connection', 'Upgrade')
            self.send_header('Sec-WebSocket-Protocol', 'rd.v1')
            self.send_header('Sec-WebSocket-Accept', base64.b64encode(hashlib.sha1(key.encode()).digest()).decode())
            self.end_headers()
            state['sockets'] += 1
            self.close_connection = True
            while self.rfile.read(1):
                pass
            return
        if path == 'state':
            state.update(body)
            return self.reply(200, state)
        if path == 'instance':
            return self.reply(200, {} if legacy else dict(login_email_2fa=True, latest_release={'version': 'test'}))
        if path == 'auth/register':
            tokens = issued()
            del tokens['token']  # Registration may give only a renewable session.
            return self.reply(201, tokens)
        if path == 'auth/login':
            if base == 'other':
                return self.reply(401, dict(code='UNAUTHENTICATED')) if 'trust_token' not in body else self.reply(500)
            if legacy:
                if 'device_name' in body:
                    return self.reply(400, dict(code='INVALID_MESSAGE'))
                return self.reply(200, issued(True))
            if body.get('password') != 'fixture-password' or not body.get('device_name'):
                return self.reply(401)
            if body.get('trust_token') is not None and body['trust_token'] == state['trust'] and body['email'] == EMAIL:
                state['trust_used'] = True
                return self.reply(200, issued())
            state['resends'] = 0
            return self.reply(202, dict(mfa_required=True, challenge_id=CHALLENGE,
                                        masked_email='o***@example.test', expires_in=600, retry_after=60))
        if path in ('auth/login/email-code', 'auth/login/verify'):
            if body.get('challenge_id') != CHALLENGE:
                return self.reply(400)
            if path.endswith('email-code'):
                state['resends'] += 1
                if state['resends'] == 2:
                    return self.reply(429, dict(code='RATE_LIMITED', retry_after=59))
                return self.reply(202, dict(expires_in=600, retry_after=60))
            if body.get('email_code') != '012345':
                return self.reply(401, dict(code='UNAUTHENTICATED'))
            result = issued()
            if body.get('remember_device'):
                state['trust'] = uuid.uuid4().hex
                result['trust_token'] = state['trust']
            return self.reply(200, result)
        if path == 'auth/guest':
            if self.command == 'DELETE':
                return self.reply(204)
            return self.reply(200, dict(access_token='guest-access', refresh_token='guest-refresh',
                account_id=ACCOUNT, token_type='Bearer', expires_in=900, device_id=str(uuid.uuid4())))
        if path == 'auth/refresh':
            key = self.headers.get('Idempotency-Key')
            if key:
                state['refresh_keys'].append(key)
                cached = state['idem'].get(key)
                if cached is not None and state['refresh'] == cached['refresh_token']:
                    state['resends'] += 1
                    return self.reply(200, cached)
            if state.get('unavailable'):
                return self.reply(503, dict(code='UNAVAILABLE'))
            if state.get('hold_refresh'):
                state['refresh_waiting'] = True
                until = time.monotonic() + 5
                while state['hold_refresh'] and time.monotonic() < until:
                    time.sleep(.01)
            if state['revoke'] or not state['refresh'] or state['refresh'] != body.get('refresh_token'):
                return self.reply(401, dict(code='UNAUTHENTICATED'))
            state['rotations'] += 1
            result = issued()
            if key:
                state['idem'][key] = result
            if state.get('lose_refresh_response'):
                state['lose_refresh_response'] = False
                return self.reply(503, dict(code='UNAVAILABLE'))
            return self.reply(200, result)
        if path == 'auth/logout':
            state['logouts'].append(dict(forget=body['forget_device'],
                current_refresh=bool(state['refresh'] and body.get('refresh_token') == state['refresh']),
                current_trust=bool(state['trust'] and body.get('trust_token') == state['trust'])))
            if body['forget_device'] and body.get('trust_token') == state['trust']:
                state['trust'] = None
            state['refresh'] = None
            return self.reply(204)
        if self.headers.get('Authorization') not in ['Bearer guest-access', *state['issued_access']]:
            return self.reply(401, dict(code='UNAUTHENTICATED'))
        if path == 'auth/trusted-devices':
            return self.reply(200, dict(devices=[dict(id=TRUST_ID,name='fixture',current=True)] if state['trust'] else []))
        if self.command == 'DELETE' and path == 'auth/trusted-devices/' + TRUST_ID:
            state['trust'] = None
            return self.reply(204)
        if path == 'devices/challenges':
            return self.reply(200, dict(**body,account_id=ACCOUNT,challenge_id=str(uuid.uuid4()),nonce='fixture',expires_at=EXPIRY))
        if self.command == 'POST' and path == 'devices':
            assert body['proof'] and body['challenge_id']
            device = dict(device_id=body['device_id'],account_id=ACCOUNT,display_name=body['display_name'],
                          platform=body['platform'],public_key=body['public_key'],key_version=1,presence='online',revoked=False)
            state['devices'][body['device_id']] = device
            return self.reply(201, device)
        if path.endswith('/signal-tickets'):
            assert body['proof']
            return self.reply(200, dict(ticket='fixture-ticket',expires_at=EXPIRY))
        if path.startswith('devices/'):
            device = state['devices'].get(path.split('/')[1])
            return self.reply(200, device) if device else self.reply(404, dict(code='NOT_FOUND'))
        return self.reply(404, dict(code='NOT_FOUND'))

    do_GET = do_POST = do_DELETE = handle_rpc


server = ThreadingHTTPServer(('127.0.0.1', 0), Control)
print(server.server_address[1], flush=True)
server.serve_forever()
