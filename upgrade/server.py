#!/usr/bin/env python3
"""Local-only accounts UI and a metered TLS endpoint for Xray HTTPUpgrade."""
import asyncio
import collections
import datetime
import hashlib
import hmac
import http.cookies
import http.server
import ipaddress
import json
import os
import pathlib
import re
import secrets
import signal
import ssl
import subprocess
import sys
import threading
import time
import urllib.parse
import uuid

APP = pathlib.Path(__file__).resolve().parent
DATA = pathlib.Path('/var/lib/zen-upgrade')
RUN = pathlib.Path('/run/zen-upgrade')
PANEL, EXIT, RELAY = 51823, 8443, 8080
GB = 1_000_000_000
PRIVATE_DESTINATIONS = [
    "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
    "172.16.0.0/12", "192.0.0.0/24", "192.168.0.0/16", "198.18.0.0/15",
    "224.0.0.0/4", "240.0.0.0/4", "::/128", "::1/128", "fc00::/7",
    "fe80::/10", "ff00::/8", "64:ff9b::/96", "64:ff9b:1::/48", "2002::/16",
]


def passwd(password, salt):
    return hashlib.scrypt(password.encode(), salt=bytes.fromhex(salt), n=32768,
                          r=8, p=2, maxmem=67108864, dklen=32).hex()


def write_json(path, value):
    tmp = path.with_suffix('.tmp')
    with tmp.open('w', encoding='utf8') as fp:
        json.dump(value, fp, allow_nan=False, ensure_ascii=False)
        fp.flush()
        os.fsync(fp.fileno())
    tmp.replace(path)


def make_user(uid, **fields):
    return dict(id=uid, secret=str(uuid.uuid4()), path='/'+secrets.token_urlsafe(24),
                used=0, **fields)


def init(relay):
    ip = ipaddress.IPv4Address(relay)
    if ip.is_loopback or ip.is_link_local or ip.is_multicast or ip.is_reserved or not int(ip):
        sys.exit('Invalid relay IPv4.')
    password = sys.stdin.readline().rstrip('\r\n')
    if not 16 <= len(password) <= 128:
        sys.exit('Password length must be 16 to 128 characters.')
    if any((DATA / f).exists() for f in ('accounts.json', 'key.pem', 'cert.pem')):
        sys.exit('Existing data detected. New credentials were not generated.')
    salt = secrets.token_hex(16)
    state = dict(relay=str(ip), salt=salt, auth=passwd(password, salt), sequence=1,
                 users=[make_user(1, name='phone', quota=0, up=0, down=0, enabled=True, expires='')])
    subprocess.run(['openssl', 'req', '-new', '-newkey', 'ec', '-pkeyopt',
                    'ec_paramgen_curve:prime256v1', '-nodes', '-x509', '-sha256', '-days', '825',
                    '-keyout', str(DATA/'key.pem'), '-out', str(DATA/'cert.pem'),
                    '-subj', f'/CN={ip}', '-addext', f'subjectAltName=IP:{ip}',
                    '-addext', 'basicConstraints=critical,CA:FALSE'], check=True)
    write_json(DATA/'accounts.json', state)


def profile(state, u, legacy=False):
    relay = state['relay']
    cert = ssl.PEM_cert_to_DER_cert((DATA/'cert.pem').read_text())
    pin = hashlib.sha256(cert).hexdigest()
    settings = {'address': relay, 'port': RELAY, 'id': u['secret'], 'encryption': 'none'}
    if legacy:
        settings = {'vnext': [{'address': relay, 'port': RELAY,
                               'users': [{'id': u['secret'], 'encryption': 'none'}]}]}
    proxy = {'protocol': 'vless', 'tag': 'proxy', 'settings': settings,
             'streamSettings': {'network': 'httpupgrade', 'security': 'tls',
                                'httpupgradeSettings': {'host': relay, 'path': u['path']},
                                'tlsSettings': {'serverName': relay, 'alpn': ['http/1.1'],
                                                'pinnedPeerCertSha256': pin}}}
    if legacy:
        proxy['mux'] = {'enabled': True, 'concurrency': 8, 'xudpConcurrency': 8,
                        'xudpProxyUDP443': 'reject'}
    return {'remarks': 'Zen '+u['name'], 'log': {'loglevel': 'warning'},
            'inbounds': [
                {'listen': '127.0.0.1', 'port': 10808, 'protocol': 'socks',
                 'settings': {'udp': True, 'auth': 'noauth'}},
                {'listen': '127.0.0.1', 'port': 2080, 'protocol': 'http'}],
            'outbounds': [proxy, {'protocol': 'blackhole', 'tag': 'block'}],
            'routing': {'rules': [{'type': 'field', 'network': 'udp', 'port': '443',
                                   'outboundTag': 'block'}]}}


def backend(state, directory):
    # One private socket and one independent VLESS identity per account.
    return {'log': {'loglevel': 'error', 'access': 'none'},
            'inbounds': [{'listen': str(directory / str(u['id'])), 'tag': 'v'+str(u['id']),
                          'protocol': 'vless',
                          'settings': {'clients': [{'id': u['secret']}], 'decryption': 'none'},
                          'streamSettings': {'network': 'httpupgrade', 'httpupgradeSettings':
                                             {'host': state['relay'], 'path': u['path']}}}
                         for u in state['users']],
            'outbounds': [{'protocol': 'freedom', 'settings': {
                'targetStrategy': 'ForceIP', 'firewall': [
                    {'action': 'block', 'ip': PRIVATE_DESTINATIONS, 'logLevel': 'none'},
                    {'action': 'block', 'port': '25,465,587', 'logLevel': 'none'}]}}]}


def allowed(u):
    return (u['enabled'] and (not u['quota'] or u['used'] < round(u['quota'] * GB)) and
            (not u['expires'] or u['expires'] >= datetime.datetime.now(datetime.timezone.utc).date().isoformat()))


def fields(d):
    name, expires = d['name'], d.get('expires', '')
    if not isinstance(name, str) or not 1 <= len(name.strip()) <= 48 or not isinstance(expires, str):
        raise ValueError()
    if expires and datetime.date.fromisoformat(expires).isoformat() != expires:
        raise ValueError()
    out = dict(name=name.strip(), expires=expires, enabled=d.get('enabled', True))
    if type(out['enabled']) is not bool:
        raise ValueError()
    for k in ('quota', 'up', 'down'):
        v = d[k]
        if (type(v) not in (int, float) or not 0 <= v <= (100000 if k == 'quota' else 10000)
                or 0 < v < (0.000001 if k == 'quota' else 0.1)):
            raise ValueError()
        out[k] = v
    return out


class Gate:
    def __init__(self, state):
        self.state = state
        self.locks = collections.defaultdict(asyncio.Lock)
        self.active = collections.defaultdict(set)
        self.dirty = False
        self.proc = self.directory = None
        self.changes = asyncio.Lock()

    def save(self):
        write_json(DATA/'accounts.json', self.state)
        self.dirty = False

    def close_user(self, uid):
        for task in self.active.get(uid, ()):
            task.cancel()

    def healthy(self):
        return not self.state['users'] or (self.proc and self.proc.returncode is None)

    async def reload(self, candidate):
        import shutil
        import tempfile
        proc = folder = None
        if candidate['users']:
            folder = pathlib.Path(tempfile.mkdtemp(dir=RUN))
            try:
                write_json(folder/'core.json', backend(candidate, folder))
                proc = await asyncio.create_subprocess_exec(
                    str(APP/'xray'), 'run', '-c', str(folder/'core.json'), cwd=folder,
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                sockets = [folder / str(u['id']) for u in candidate['users']]
                for _ in range(150):
                    if proc.returncode is not None:
                        raise RuntimeError('Xray startup failed')
                    if all(s.is_socket() for s in sockets):
                        break
                    await asyncio.sleep(.04)
                else:
                    raise RuntimeError('Xray startup timed out')
            except BaseException:
                if proc is not None and proc.returncode is None:
                    proc.kill()
                    await proc.wait()
                shutil.rmtree(folder, ignore_errors=True)
                raise
        old, olddir = self.proc, self.directory
        self.proc, self.directory, self.state = proc, folder, candidate
        if old is not None:
            if old.returncode is None:
                old.terminate()
            try:
                await asyncio.wait_for(old.wait(), 2)
            except asyncio.TimeoutError:
                old.kill()
                await old.wait()
            shutil.rmtree(olddir, ignore_errors=True)

    async def api(self, op, d):
        async with self.changes:
            users = self.state['users']
            if op == 'state':
                return {'relay': self.state['relay'], 'port': RELAY, 'users': [
                    dict({k: v for k, v in u.items() if k not in ('path', 'secret')},
                         online=len(self.active.get(u['id'], ()))) for u in users]}
            if op == 'add':
                if len(users) >= 128:
                    raise ValueError()
                uid = self.state['sequence'] + 1
                u = make_user(uid, **fields(d))
                await self.reload(dict(self.state, sequence=uid, users=users+[u]))
            else:
                if type(d.get('id')) is not int:
                    raise ValueError()
                u = next((x for x in users if x['id'] == d['id']), None)
                if not u:
                    raise ValueError()
                uid = u['id']
                if op == 'profile':
                    return profile(self.state, u, d.get('legacy', False))
                if op == 'edit':
                    u.update(fields(d))
                    self.close_user(uid)
                elif op == 'reset':
                    u['used'] = 0
                elif op == 'delete':
                    await self.reload(dict(self.state, users=[x for x in users if x is not u]))
                    self.close_user(uid)
                    self.active.pop(uid, None)
                    for k in ('up','down'):
                        self.locks.pop((uid,k), None)
                else:
                    raise ValueError()
            self.save()
            return {'ok': True}

    async def copy(self, src, dst, u, direction):
        lock = self.locks[u['id'], direction]
        while allowed(u):
            buf = await asyncio.wait_for(src.read(32768), 600)
            if not buf:
                return
            async with lock:
                if not allowed(u):
                    return
                speed = u[direction]
                if speed:
                    # Serialize all concurrent streams sharing the same directional allowance.
                    await asyncio.sleep(len(buf) / (speed * 125000))
                if not allowed(u):
                    return
                if u['quota']:
                    buf = buf[:round(u['quota'] * GB) - u['used']]
                # No await between testing, charging and forwarding across both directions.
                u['used'] += len(buf)
                self.dirty = True
                dst.write(buf)
            await asyncio.wait_for(dst.drain(), 60)

    async def connect(self, reader, writer):
        group = other = None
        pipes = []
        try:
            head = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 6)
            if len(head) > 12288:
                return
            line = head.split(b'\r\n',1)[0].decode('ascii')
            u = next((x for x in self.state['users'] if line == f"GET {x['path']} HTTP/1.1"), None)
            if not u or not allowed(u) or not self.healthy():
                return
            group = self.active[u['id']]
            if len(group) >= 128:
                return
            group.add(asyncio.current_task())
            remote, other = await asyncio.wait_for(
                asyncio.open_unix_connection(str(self.directory / str(u['id']))), 3)
            other.write(head)
            await other.drain()
            pipes = [asyncio.create_task(self.copy(reader, other, u, 'up')),
                     asyncio.create_task(self.copy(remote, writer, u, 'down'))]
            await asyncio.wait(pipes, return_when=asyncio.FIRST_COMPLETED)
        except (OSError, EOFError, ValueError, asyncio.TimeoutError, asyncio.LimitOverrunError):
            pass
        finally:
            for task in pipes:
                task.cancel()
            if group is not None:
                group.discard(asyncio.current_task())
            writer.close()
            if other:
                other.close()
            if pipes:
                await asyncio.gather(*pipes, return_exceptions=True)

    async def serve(self):
        await self.reload(self.state)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.set_alpn_protocols(['http/1.1'])
        ctx.load_cert_chain(DATA/'cert.pem', DATA/'key.pem')
        listener = await asyncio.start_server(self.connect, '0.0.0.0', EXIT, ssl=ctx,
                                              limit=12288, ssl_handshake_timeout=8)
        admin = Admin(('127.0.0.1', PANEL), Handler)
        admin.gate, admin.loop = self, asyncio.get_running_loop()
        admin.sessions, admin.failures = {}, collections.deque()
        admin.page = (APP/'panel.html').read_bytes()
        stop = asyncio.Event()
        for sig in (signal.SIGTERM, signal.SIGINT):
            admin.loop.add_signal_handler(sig, stop.set)
        threading.Thread(target=admin.serve_forever, daemon=True).start()
        try:
            async with listener:
                while not stop.is_set():
                    await asyncio.sleep(1)
                    if not self.healthy():
                        raise RuntimeError('Xray exited')
                    for u in self.state['users']:
                        if not allowed(u):
                            self.close_user(u['id'])
                    if self.dirty:
                        self.save()
        finally:
            if self.dirty:
                self.save()
            if self.proc and self.proc.returncode is None:
                self.proc.terminate()
                await self.proc.wait()


class Admin(http.server.ThreadingHTTPServer):
    daemon_threads = True
    auth_lock = threading.Lock()
    def handle_error(self, *args):
        pass  # No request bodies, URLs or client details in the journal.


class Handler(http.server.BaseHTTPRequestHandler):
    timeout = 8

    def log_message(self, *args):
        pass

    def reply(self, status, data, cookie=None):
        html = isinstance(data, bytes)
        body = data if html else json.dumps(data, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header('Content-Type', ('text/html' if html else 'application/json')+'; charset=utf-8')
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Referrer-Policy', 'same-origin')
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.send_header('Content-Security-Policy', "default-src 'none'; script-src 'unsafe-inline'; "
                         "style-src 'unsafe-inline'; connect-src 'self'; base-uri 'none'; "
                         "frame-ancestors 'none'; form-action 'none'; img-src 'self' data:")
        if cookie is not None:
            self.send_header('Set-Cookie', 'zen_http='+cookie+'; Path=/; HttpOnly; SameSite=Strict; Max-Age='+
                             ('3600' if cookie else '0'))
        self.end_headers()
        self.wfile.write(body)

    def handle_api(self, post):
        s = self.server
        host = self.headers.get('Host', '')
        if host not in (f'127.0.0.1:{PANEL}', f'localhost:{PANEL}') or (
                self.headers.get('Origin') not in (None, 'http://'+host)):
            return self.reply(403, {'error': 'آدرس پنل معتبر نیست.'})
        url = urllib.parse.urlsplit(self.path)
        if not post:
            if self.path == '/':
                return self.reply(200, s.page)
            if self.path == '/health':
                ok = bool(s.gate.healthy())
                return self.reply(200 if ok else 503, {'ok': ok})
        op = url.path.removeprefix('/api/')
        if not url.path.startswith('/api/') or op not in (
                ('login','logout','edit','reset','add','delete') if post else ('state','profile')):
            return self.reply(404, {'error': 'یافت نشد.'})
        d = {}
        if post:
            size = int(self.headers.get('Content-Length', '0'))
            if (self.headers.get('X-Zen') != '1' or self.headers.get_content_type() != 'application/json'
                    or self.headers.get('Transfer-Encoding') or not 1 <= size <= 8192):
                raise ValueError()
            d = json.loads(self.rfile.read(size))
            if not isinstance(d, dict):
                raise ValueError()
        elif op == 'profile':
            params = urllib.parse.parse_qs(url.query, max_num_fields=4)
            d = {'id': int(params['id'][0]), 'legacy': params.get('legacy') == ['1']}
        jar = http.cookies.SimpleCookie(self.headers.get('Cookie',''))
        token = jar['zen_http'].value if 'zen_http' in jar else ''
        with s.auth_lock:
            now = time.monotonic()
            s.sessions = {k:v for k,v in s.sessions.items() if v > now}
            if op == 'login':
                while s.failures and s.failures[0] < now-60:
                    s.failures.popleft()
                if len(s.failures) >= 6:
                    return self.reply(429, {'error': 'یک دقیقه صبر کنید.'})
                password = d.get('password')
                state = s.gate.state
                if not (isinstance(password, str) and 16 <= len(password) <= 128 and
                        hmac.compare_digest(state['auth'], passwd(password, state['salt']))):
                    s.failures.append(now)
                    return self.reply(401, {'error': 'رمز ورود اشتباه است.'})
                token = secrets.token_urlsafe(32)
                if len(s.sessions) >= 16:
                    s.sessions.pop(next(iter(s.sessions)))
                s.sessions[token] = now + 3600
                return self.reply(200, {'ok': True}, token)
            if token not in s.sessions:
                return self.reply(401, {'error': 'وارد پنل شوید.'})
            if op == 'logout':
                s.sessions.pop(token)
                return self.reply(200, {'ok': True}, '')
        result = asyncio.run_coroutine_threadsafe(s.gate.api(op, d), s.loop).result(15)
        self.reply(200, result)

    def do_GET(self):
        try:
            self.handle_api(self.command == 'POST')
        except (ValueError, KeyError, TypeError, RecursionError, http.cookies.CookieError):
            self.reply(400, {'error': 'مقادیر ورودی و تعداد کاربران را بررسی کنید.'})
        except Exception:
            self.reply(503, {'error': 'وضعیت سرویس و فضای ذخیره‌سازی را بررسی کنید.'})

    do_POST = do_GET


def main():
    os.umask(0o077)
    if len(sys.argv) == 3 and sys.argv[1] == '--init':
        init(sys.argv[2])
        return
    state = json.loads((DATA/'accounts.json').read_text(encoding='utf8'))
    if sys.argv[1:] == ['--profile']:
        first = next((u for u in state['users'] if u['id'] == 1), None)
        if not first:
            sys.exit('Initial account was removed. Use the private panel.')
        print(json.dumps(profile(state, first), ensure_ascii=False, indent=2))
    elif len(sys.argv) == 1:
        asyncio.run(Gate(state).serve())
    else:
        sys.exit('Use --init RELAY_IPV4, --profile or no arguments.')


if __name__ == '__main__':
    main()
