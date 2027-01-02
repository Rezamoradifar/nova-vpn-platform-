#!/usr/bin/env bash
# Zen Upgrade exit, TLS on TCP 8443, private panel on 127.0.0.1:51823.
set +x
set -Eeuo pipefail
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 077
name=zen-upgrade
app=/opt/$name
state=/var/lib/$name
runtime=/run/$name
unit=/etc/systemd/system/$name.service
stamp='# Managed by zen-upgrade v1'
url=https://github.com/XTLS/Xray-core/releases/download/v26.12.31/Xray-linux-64.zip
digest=0bbcb82064445b3bac014f36769a5edb0450572648663980b37348c4ecd2b6dd
die() { echo "Error: $*" >&2; exit 1; }
usage() { echo 'Usage: sudo bash exit.sh [RELAY_IPV4] [--password-file FILE] | --status | --profile | --remove'; }
as_user() { ( cd "$app"; runuser -u "$name" -- /usr/bin/python3 -I "$app/server.py" "$@" ); }
health() {
    systemctl is-active --quiet "$name" &&
        curl -q --noproxy '*' -fsS --max-time 2 http://127.0.0.1:51823/health
}
service_unit() {
    cat <<UNIT
$stamp
[Unit]
Description=Zen Upgrade TLS exit and private control panel
After=network.target
[Service]
Type=exec
User=$name
Group=$name
WorkingDirectory=$app
ExecStart=/usr/bin/python3 -I $app/server.py
StateDirectory=$name
StateDirectoryMode=0700
RuntimeDirectory=$name
RuntimeDirectoryMode=0700
UMask=0077
Restart=on-failure
RestartSec=3
LimitNOFILE=65536
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectSystem=strict
ProtectHome=yes
ProtectControlGroups=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
CapabilityBoundingSet=
[Install]
WantedBy=multi-user.target
UNIT
}

action=install; relay=; file=
case ${1:-} in
    --help|-h) usage; exit 0 ;;
    --status|--remove|--profile) action=${1#--}; shift ;;
    --password-file|'') ;;
    -*) usage; exit 2 ;;
    *) relay=$1; shift ;;
esac
if (( $# )); then
    [[ $action == install && $# == 2 && $1 == --password-file && -n ${2:-} ]] || { usage; exit 2; }
    file=$2
fi
(( EUID == 0 )) || die 'Run with sudo or as root.'
[[ -d /run/systemd/system ]] || die 'A systemd VM is required.'
exec 9>/run/zen-upgrade.lock
flock -n 9 || die 'Another operation is running.'
fragment=$(systemctl show -p FragmentPath --value "$name.service" 2>/dev/null || true)
drops=$(systemctl show -p DropInPaths --value "$name.service" 2>/dev/null || true)
[[ -z $drops && ! -d $unit.d && ( -z $fragment || $fragment == "$unit" ) && ! -L $unit ]] ||
    die 'Conflicting service or overrides. Inspect zen-upgrade.service.'
if [[ -e $unit ]]; then
    [[ -f $unit ]] && cmp -s "$unit" <(service_unit) || die 'Unmanaged unit. Leaving it unchanged.'
fi
existing=0
if [[ -e $app || -L $app || -e $state || -L $state || -e $unit ]]; then
    [[ -d $app && ! -L $app && $(stat -c %u:%a "$app") == 0:755 && -f $app/.managed && ! -L $app/.managed ]] ||
        die "Unmanaged or partial installation. Inspect $app and $state."
    mapfile -t record < "$app/.managed"
    [[ ${record[0]:-} == "$stamp" && ${record[1]:-} =~ ^[1-9][0-9]*$ && -n ${record[2]:-} ]] ||
        die 'Invalid installation marker.'
    uid=${record[1]}
    [[ $(id -u "$name") == "$uid" && $(id -gn "$name") == "$name" &&
       -d $state && ! -L $state && $(stat -c %u:%a "$state") == "$uid:700" ]] ||
        die 'Unexpected service account or private state permissions.'
    for asset in xray server.py panel.html; do
        [[ -f $app/$asset && ! -L $app/$asset && $(stat -c %u "$app/$asset") == 0 ]] ||
            die "Missing or unexpected asset: $asset"
    done
    existing=1
fi
case $action in
    status)
        (( existing )) || die 'Exit is not installed.'
        health || die 'Exit is inactive or unhealthy. Inspect journalctl -u zen-upgrade.'
        echo
        exit ;;
    profile)
        (( existing )) || die 'Exit is not installed.'
        as_user --profile
        exit ;;
    remove)
        if [[ -f $unit ]]; then
            systemctl disable --now "$name.service"
            rm -f "$unit"
            systemctl daemon-reload
        fi
        echo 'Service removed or already absent. Existing software, service user and private data are retained.'
        exit ;;
esac
source /etc/os-release
[[ $ID == ubuntu && $VERSION_ID =~ ^(22|24|26)\.04$ && $(uname -m) == x86_64 ]] ||
    die 'Use Ubuntu Server 22.04, 24.04 or 26.04 on x86_64.'
if (( existing )); then
    [[ -z $relay || $relay == "${record[2]}" ]] || die 'Another relay is configured. Existing state was not changed.'
    if [[ -n $file ]]; then echo 'Existing password retained. Password file ignored.' >&2; fi
    if [[ -e $runtime || -L $runtime ]]; then
        [[ -d $runtime && ! -L $runtime && $(stat -c %u:%a "$runtime") == "$uid:700" ]] ||
            die 'Unexpected runtime directory.'
    fi
else
    if getent passwd "$name" >/dev/null || getent group "$name" >/dev/null || [[ -e $runtime || -L $runtime ]]; then
        die 'Service account or runtime directory already exists. Inspect first.'
    fi
    if [[ -z $relay ]]; then read -r -p 'Iran relay public IPv4: ' relay || die 'Relay IPv4 required.'; fi
    [[ $relay =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die 'Enter only an IPv4 address.'
fi
missing=()
for pkg in curl ca-certificates openssl python3 util-linux passwd; do
    if [[ $(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true) != 'install ok installed' ]]; then
        missing+=("$pkg")
    fi
done
if (( ${#missing[@]} )); then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --no-remove "${missing[@]}"
fi
if ! systemctl is-active --quiet "$name.service"; then
    python3 -I - "$relay" <<'PY_CHECK'
import ipaddress, socket, sys
if sys.argv[1]:
    try:
        ip = ipaddress.IPv4Address(sys.argv[1])
    except ValueError:
        sys.exit('Enter a valid relay IPv4.')
    test = any(ip in ipaddress.ip_network(net) for net in ('10.0.0.0/8','172.16.0.0/12','192.168.0.0/16'))
    if not test and (not ip.is_global or ip.is_multicast or ip.is_reserved):
        sys.exit('Use a routable relay IPv4.')
    if test:
        print('Private relay IPv4. Use only for a controlled LAN test.', file=sys.stderr)
for addr in [('127.0.0.1', 51823), ('0.0.0.0', 8443)]:
    try:
        with socket.socket() as sock:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sock.bind(addr)
    except OSError as exc:
        sys.exit(f'Cannot bind TCP {addr[1]} ({exc}). Check the current listener.')
PY_CHECK
fi

if (( !existing )); then
    unset password repeat
    generated=0; password=; repeat=
    if [[ -n $file ]]; then
        [[ -f $file && ! -L $file ]] || die 'Use a private regular password file.'
        {
            IFS= read -r password || [[ -n $password ]] || die 'Empty password file.'
            if IFS= read -r repeat || [[ -n $repeat ]]; then die 'Use a one-line password file.'; fi
        } < "$file"
    else
        IFS= read -r -s -p 'New admin password (16-128 characters, Enter to generate): ' password || die 'Input required.'
        echo >&2
        if [[ -z $password ]]; then
            password=$(openssl rand -hex 18)
            generated=1
        else
            IFS= read -r -s -p 'Repeat password: ' repeat || die 'Confirmation required.'
            echo >&2
            [[ $password == "$repeat" ]] || die 'Passwords differ.'
        fi
    fi
    unset repeat
    printf '%s' "$password" | python3 -I -c 'import sys; p=sys.stdin.buffer.read().decode("utf-8","replace"); sys.exit(0 if 16<=len(p)<=128 and p.isprintable() else 1)' ||
        die 'Use 16-128 printable characters.'
    if [[ ! -d /opt ]]; then mkdir -m 755 /opt; fi
    work=$(mktemp -d /opt/.zen-upgrade.XXXXXXXX)
    new=$work/app
    account=0; deployed=0; made_state=0; made_runtime=0; ready=0
    cleanup() {
        local rc=$?
        set +e
        if (( !ready )); then
            if (( made_runtime )); then rm -rf -- "$runtime"; fi
            if (( made_state )); then rm -rf -- "$state"; fi
            if (( deployed )); then rm -rf -- "$app"; fi
            if (( account )); then userdel "$name"; fi
        fi
        rm -rf -- "$work"
        exit "$rc"
    }
    trap cleanup EXIT
    trap 'exit 130' INT TERM HUP
    mkdir -m 755 "$new"
    echo 'Downloading the pinned Xray release...'
    curl -q --proto '=https' --proto-redir '=https' -fL --retry 3 --connect-timeout 15 --max-time 240 "$url" -o "$work/xray.zip"
    printf '%s  %s\n' "$digest" "$work/xray.zip" | sha256sum --check -
    cat > "$new/server.py" <<'ZEN_SERVER_PY'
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
ZEN_SERVER_PY
    cat > "$new/panel.html" <<'ZEN_PANEL_HTML'
<!doctype html>
<html lang="fa" dir="rtl">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="referrer" content="same-origin">
<meta name="theme-color" content="#0b1017">
<title>مدیریت کاربران | Zen Upgrade</title>
<style>
:root{color-scheme:dark;--bg:#0b1017;--panel:#131c26;--soft:#1d2b38;--line:#283746;--muted:#a1b3c5;--ink:#f3f7fa;--mint:#63edc7;--gold:#ffce86;--red:#ffa4ad}
*{box-sizing:border-box}
[hidden]{display:none!important}
body{margin:0;background:var(--bg);color:var(--ink);font:14px/1.8 Tahoma,"Noto Sans Arabic",Arial,sans-serif}
h1,h2,p{margin:0}
h1{font-size:clamp(21px,3vw,27px);line-height:1.55}
h2{font-size:18px}
small,.hint{color:var(--muted);font-size:12px}
button,input,select,textarea{font:inherit;color:inherit;min-width:0;border-radius:10px;border:1px solid var(--line);min-height:44px}
input,select,textarea{background:#0d151e;width:100%;padding:8px 12px;border-color:#37495b}
button{background:var(--soft);cursor:pointer;padding:7px 14px;display:inline-flex;align-items:center;justify-content:center;gap:7px}
button:hover{background:#273747;border-color:#4c657d}
button:disabled,fieldset:disabled button{cursor:wait;opacity:.5}
button.primary{color:#05261d;background:var(--mint);border-color:transparent;font-weight:bold}
button.primary:hover{background:#98ffde}
button.danger{color:var(--red)}
:focus-visible{outline:2px solid var(--mint);outline-offset:3px}
::placeholder{color:#93a6b8;opacity:1}
svg{display:block;width:20px;height:20px;fill:none;stroke:currentColor;stroke-width:1.7;stroke-linecap:round;stroke-linejoin:round;flex:none}
.icon{padding:0;width:44px;flex:none}
.plain{background:transparent;color:var(--muted);border-color:transparent}
.flex,.between,.brand{display:flex;gap:10px;align-items:center}
.between{justify-content:space-between}
.brand{font:bold 20px/1.3 Arial,sans-serif;letter-spacing:-.7px;direction:ltr}
.brand svg{height:36px;width:36px;stroke:var(--mint);stroke-width:2.4}
.brand span{color:var(--mint)}
.frame{width:min(1140px,93%);margin:auto}
header{border-bottom:1px solid var(--line);background:#101720}
header .frame{min-height:74px}
section{padding:28px 0 42px}
#endpoint{font:13px/1.7 ui-monospace,monospace;color:var(--muted);overflow-wrap:anywhere}
.box,dialog{background:var(--panel);border-radius:16px;border:1px solid var(--line);overflow:hidden}
.stats{display:grid;grid-template-columns:repeat(3,1fr);margin:22px 0;gap:12px}
.metric{padding:16px 21px}
.metric:first-child{background:linear-gradient(110deg,#133a38,#132729);border-color:#24564e}
.metric:first-child strong,.metric:first-child .between{color:var(--mint)}
.metric .between{color:#c0d0e0;font-size:13px}
.metric strong{display:block;font:600 27px/1.6 Tahoma,Arial,sans-serif;margin-top:8px;direction:ltr;text-align:right}
.filters{display:grid;grid-template-columns:1fr minmax(160px,24%);gap:10px;padding:16px}
.search{display:flex;align-items:center;position:relative}
.search svg{position:absolute;right:13px;color:var(--muted)}
.search input{padding-right:43px}
.row{display:grid;grid-template-columns:minmax(0,1.3fr) 98px minmax(0,1.6fr) minmax(0,1fr) 156px;align-items:center;gap:20px;border-top:1px solid var(--line);padding:17px 21px}
.thead{color:var(--muted);font-size:12px;background:#101720;padding-block:10px}
.row:not(.thead):hover{background:#15212c}
.name{font-size:15px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;display:block}
.badge{font-size:12px;border-radius:16px;padding:4px 10px;background:var(--soft);color:#bfcedc}
.active{color:var(--mint);background:#143c38}
.active::before{content:"";display:inline-block;width:6px;height:6px;border-radius:50%;margin-left:7px;background:currentColor;vertical-align:middle}
.off{color:var(--red);background:#3a2531}
.usage{font-size:12px;min-width:0}
progress{display:block;width:100%;height:6px;margin:9px 0 5px;appearance:none;background:var(--line);border:0;border-radius:20px;overflow:hidden;color:var(--mint)}
progress::-webkit-progress-bar{background:var(--line)}
progress::-webkit-progress-value{background:currentColor;border-radius:20px}
progress::-moz-progress-bar{background:currentColor}
progress.high{color:var(--gold)}
progress.full{color:var(--red)}
.rate{font-size:12px;white-space:nowrap}
.rate b{font-size:14px;color:var(--mint);padding-left:6px}
.rate div+div b{color:#a7c7ff}
.actions{justify-content:flex-end;gap:7px}
.actions button{font-size:13px;padding:7px 10px}
#empty{text-align:center;border-top:1px solid var(--line);color:var(--muted);padding:36px 15px}
#first{margin-top:16px}
.foot{flex-wrap:wrap;margin-top:12px}
#secure{min-height:100vh;min-height:100svh;display:grid;place-items:center;padding:16px;background:radial-gradient(ellipse at 50% 20%,#123535,transparent 55%)}
#signin{width:min(400px,100%);padding:30px;box-shadow:0 20px 100px #0005}
#signin .brand{justify-content:center;margin-bottom:26px}
#signin h1{text-align:center;font-size:20px;margin-bottom:20px}
#signin p.hint{text-align:center;margin-top:16px}
label{display:block;color:#cedbe8;font-size:13px;min-width:0}
label input{display:block;margin-top:4px;font-size:16px;color:var(--ink)}
fieldset{padding:0;margin:0;border:0;min-width:0}
dialog{color:var(--ink);width:min(480px,94%);max-height:92vh;max-height:92svh;overflow:auto;padding:0;box-shadow:0 24px 96px #000a}
dialog::backdrop{background:#040911c9;backdrop-filter:blur(4px)}
.head{border-bottom:1px solid var(--line);padding:10px 20px;position:sticky;top:0;background:var(--panel)}
.head h2{overflow-wrap:anywhere}
.body{padding:19px 22px}
.fields{display:grid;grid-template-columns:1fr 1fr;gap:14px 12px;margin:13px 0}
.wide{margin-top:16px;width:100%}
#extra{margin-top:16px;padding-top:16px;border-top:1px solid var(--line)}
#extra button{flex:auto}
.switch{display:flex;align-items:center;gap:9px;min-height:44px;cursor:pointer}
.switch input{width:20px;height:20px;min-height:0;margin:0;accent-color:var(--mint)}
.alert{color:var(--gold);background:#392e20;border:1px solid #6d5330;border-radius:11px;padding:9px 13px;font-size:13px;overflow-wrap:anywhere;margin-top:12px}
#profile p+p{margin-top:10px}
textarea{margin-top:12px;font:12px/1.5 monospace;min-height:120px}
#toast{position:fixed;z-index:5;bottom:22px;right:50%;transform:translateX(50%);width:max-content;max-width:92%;border:1px solid #26675b;border-radius:12px;padding:11px 20px;background:#133632;box-shadow:0 10px 40px #0006;color:var(--mint)}
@media(max-width:850px){
.row{grid-template-columns:minmax(0,1fr) auto;gap:12px 16px;padding:16px 18px}
.thead{display:none}
.actions{grid-column:1/-1}
.actions button{flex:1}
.rate{padding-right:4px}
.badge{float:left}
}
@media(max-width:600px){
header .frame{min-height:64px}
.brand{font-size:17px;gap:6px}
.brand svg{width:30px;height:30px}
#out{padding-inline:10px}
section{padding:20px 0 30px}
#add{padding-inline:12px;white-space:nowrap}
.stats{gap:7px;margin:16px 0}
.metric{padding:12px 9px;border-radius:12px}
.metric .between{font-size:11px}
.metric strong{font-size:clamp(15px,4.7vw,21px)}
.metric svg{display:none}
.filters{padding:11px;grid-template-columns:1fr 115px;gap:7px}
.filters input,.filters select{font-size:13px}
.filters select{padding-inline:6px}
#endpoint{font-size:11px}
.row{padding:15px 13px}
.body{padding:16px}
.head{padding:8px 14px}
.usage .between{flex-wrap:wrap;gap:3px}
#signin{padding:24px}
}
</style>
</head>
<body>
<svg width="0" height="0" style="position:absolute;width:0;height:0" aria-hidden="true">
<symbol id="logo" viewBox="0 0 32 32"><path d="M4 10V7Q4 4 7 4H26L6 27H25Q28 27 28 24V21M3 16H13M19 16H29"/></symbol>
<symbol id="plus" viewBox="0 0 24 24"><path d="M5 12H19M12 5V19"/></symbol>
<symbol id="reload" viewBox="0 0 24 24"><path d="M20 5V10H15M4 19V14H9M20 10A8.3 8.3 0 0 0 5 7M4 14A8.3 8.3 0 0 0 19 17"/></symbol>
<symbol id="close" viewBox="0 0 24 24"><path d="M6 6L18 18M6 18L18 6"/></symbol>
</svg>
<main id="secure">
<form id="signin" class="box">
<div class="brand"><svg aria-hidden="true"><use href="#logo"/></svg><b>Zen <span>Upgrade</span></b></div>
<h1>ورود به پنل مدیریت</h1>
<input type="hidden" name="username" value="admin" autocomplete="username">
<label>رمز مدیریت<input id="pw" autocomplete="current-password" type="password" dir="ltr" required></label>
<p id="loginErr" class="alert" role="alert" hidden></p>
<button class="primary wide">ورود به پنل</button>
<p class="hint">دسترسی محلی از طریق تونل SSH</p>
</form>
</main>
<main id="dashboard" hidden>
<header><div class="frame between">
<div class="brand"><svg aria-hidden="true"><use href="#logo"/></svg><b>Zen <span>Upgrade</span></b></div>
<div class="flex">
<button class="icon plain" id="refresh" aria-label="تازه‌سازی" title="تازه‌سازی"><svg aria-hidden="true"><use href="#reload"/></svg></button>
<button id="out">خروج</button>
</div></div></header>
<section class="frame">
<div class="between">
<div><h1>مدیریت کاربران</h1><bdi id="endpoint" dir="ltr"></bdi></div>
<button class="primary" id="add"><svg aria-hidden="true"><use href="#plus"/></svg>کاربر جدید</button>
</div>
<p class="alert" id="panelErr" role="alert" hidden></p>
<div class="stats">
<div class="metric box"><div class="between">کاربران متصل<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M2 12H7L10 4L14 20L17 12H22"/></svg></div><strong id="active"></strong></div>
<div class="metric box"><div class="between">کل کاربران<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="10" cy="8" r="4"/><path d="M3 21V19A6 6 0 0 1 9 14H11A6 6 0 0 1 17 19V21M17 5Q22 8 17 11M19 15Q22 16 22 21"/></svg></div><strong id="total"></strong></div>
<div class="metric box"><div class="between">مجموع مصرف<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 20V14M12 20V4M18 20V10"/></svg></div><strong id="traffic"></strong></div>
</div>
<div class="box">
<div class="filters">
<div class="search"><svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="10.5" cy="10.5" r="7"/><path d="M16 16L21 21"/></svg>
<input type="search" id="query" placeholder="جست‌وجوی نام" aria-label="جست‌وجوی نام" autocomplete="off"></div>
<select id="filter" aria-label="فیلتر وضعیت"><option value="">همه کاربران</option><option value="active">متصل</option><option value="idle">آفلاین</option><option value="expired">منقضی</option><option value="full">اتمام حجم</option><option value="disabled">غیرفعال</option></select>
</div>
<div class="row thead" aria-hidden="true"><span>نام و انقضا</span><span>وضعیت</span><span>حجم مصرفی</span><span>سقف سرعت</span><span>مدیریت</span></div>
<div id="list"></div>
<div id="empty" hidden><p id="emptyText"></p><button id="first">ساخت اولین کاربر</button></div>
</div>
<div class="between foot hint"><span id="last"></span><span>VLESS · HTTPUpgrade · TLS</span></div>
</section>
</main>
<dialog id="editor" aria-labelledby="editTitle">
<form id="editForm">
<div class="between head"><h2 id="editTitle"></h2><button class="plain icon" type="button" aria-label="بستن" data-close><svg aria-hidden="true"><use href="#close"/></svg></button></div>
<fieldset id="fields" class="body">
<label>نام کاربر<input id="username" maxlength="48" autocomplete="off" dir="auto" required></label>
<div class="fields">
<label>حجم کل (GB)<input id="quota" type="number" dir="ltr" min="0" max="100000" step="any" inputmode="decimal" required></label>
<label>تاریخ انقضا<input id="expires" type="date" dir="ltr"></label>
<label>دانلود (Mbps)<input id="down" type="number" dir="ltr" min="0" max="10000" step="0.1" inputmode="decimal" required></label>
<label>آپلود (Mbps)<input id="up" type="number" dir="ltr" min="0" max="10000" step="0.1" inputmode="decimal" required></label>
</div>
<p class="hint">صفر یعنی بدون محدودیت حجم یا سرعت. تاریخ میلادی تا پایان روز به وقت UTC معتبر است. برای دسترسی بدون انقضا تاریخ را خالی بگذارید.</p>
<label class="switch" id="switch"><input id="enabled" type="checkbox">دسترسی کاربر فعال باشد</label>
<p id="editErr" class="alert" role="alert" hidden></p>
<button class="primary wide" id="save">ذخیره</button>
<div class="flex" id="extra"><button type="button" id="reset">صفر کردن مصرف</button><button type="button" id="remove" class="danger">حذف کاربر</button></div>
</fieldset>
</form>
</dialog>
<dialog id="profile" aria-labelledby="profileTitle">
<div class="between head"><h2 id="profileTitle"></h2><button class="plain icon" type="button" aria-label="بستن" data-close><svg aria-hidden="true"><use href="#close"/></svg></button></div>
<div class="body">
<p>کل فایل JSON را به‌عنوان کانفیگ سفارشی وارد کنید. هر دو قالب به هستهٔ Xray با پشتیبانی از <bdi dir="ltr">pinnedPeerCertSha256</bdi> نیاز دارند.</p>
<label class="wide">قالب فایل<select id="format">
<option value="">Xray جدید</option>
<option value="legacy">ساختار قدیمی (vnext)</option>
</select></label>
<p class="hint">این فایل کلید دسترسی دارد. فقط برای صاحب همین حساب بفرستید.</p>
<p id="fileErr" class="alert" role="alert" hidden></p>
<button id="download" class="primary wide">دانلود فایل JSON</button>
<button id="copy" class="wide">کپی کانفیگ کامل</button>
<textarea id="raw" dir="ltr" aria-label="متن کانفیگ برای کپی دستی" readonly hidden></textarea>
</div></dialog>
<div id="toast" role="status" hidden></div>
<script>
'use strict';
const $=id=>document.getElementById(id);
const fmt=new Intl.NumberFormat('fa-IR',{maximumFractionDigits:2});
const n=x=>fmt.format(x);
const sizes=['B','KB','MB','GB','TB','PB'];
function size(bytes){
  let i=0;
  while(bytes>=1000&&i<sizes.length-1){bytes/=1000;i++}
  return n(bytes)+' '+sizes[i];
}
function msg(id,text=''){
  $(id).textContent=text;
  $(id).hidden=!text;
}
let flashTimer;
function notify(text){
  msg('toast',text);
  clearTimeout(flashTimer);
  flashTimer=setTimeout(()=>msg('toast'),3200);
}
let users=[],editing=null,epoch=0,request=0,refreshing=false;
function lock(message){
  ++epoch;
  ++request;
  users=[];
  editing=null;
  $('profile').close();
  $('editor').close();
  $('editForm').reset();
  $('list').replaceChildren();
  $('endpoint').textContent=$('query').value=$('filter').value=$('pw').value='';
  for(const key of ['traffic','total','active','last']) $(key).textContent='';
  $('dashboard').hidden=true;
  $('secure').hidden=false;
  msg('toast');
  msg('loginErr',message);
  $('pw').focus();
}
async function api(path,body){
  const controller=new AbortController();
  const timer=setTimeout(()=>controller.abort(),20000);
  try{
    const options={cache:'no-store',mode:'same-origin',referrerPolicy:'same-origin',
                   signal:controller.signal,headers:{'X-Zen':'1'}};
    if(body!==undefined){
      options.method='POST';
      options.headers['Content-Type']='application/json';
      options.body=JSON.stringify(body);
    }
    const r=await fetch('/api/'+path,options);
    if(r.status===401){
      if(path==='login')throw new Error('رمز مدیریت درست نیست.');
      lock($('dashboard').hidden?'':'برای ادامه دوباره وارد شوید.');
      throw new Error('ورود دوباره لازم است.');
    }
    const data=await r.json();
    if(!r.ok||data.ok===false)throw new Error(data.error||'درخواست انجام نشد.');
    return data;
  }catch(error){
    if(['AbortError','TypeError','SyntaxError'].includes(error.name))
      throw new Error('پاسخ سرور دریافت نشد. اتصال SSH را بررسی کنید.');
    throw error;
  }finally{clearTimeout(timer)}
}
function el(tag,cls='',txt=''){
  const node=document.createElement(tag);
  node.className=cls;
  node.textContent=txt;
  return node;
}
function status(u,today){
  if(!u.enabled)return 'disabled';
  if(u.expires&&u.expires<today)return 'expired';
  if(u.quota>0&&u.used>=Math.round(u.quota*1e9))return 'full';
  return u.online>0?'active':'idle';
}
const states={active:'متصل',idle:'آفلاین',expired:'منقضی',full:'اتمام حجم',disabled:'غیرفعال'};
const normalize=s=>s.toLowerCase().trim().replaceAll('ي','ی').replaceAll('ك','ک');
function render(){
  const today=new Date().toISOString().slice(0,10);
  const query=normalize($('query').value),filter=$('filter').value;
  const rows=document.createDocumentFragment();
  for(const user of users){
    const state=status(user,today);
    if((filter&&state!==filter)||!normalize(user.name).includes(query))continue;
    const row=el('article','row');
    const who=el('div'),name=el('bdi','name',user.name);
    name.title=user.name;
    who.append(name,el('small','',user.expires?'انقضا '+user.expires:'بدون انقضا'));
    const badge=el('div');
    badge.append(el('span','badge '+(state==='active'?'active':state==='idle'?'':'off'),states[state]));
    const used=el('div','usage'),detail=el('div','between');
    detail.append(el('bdi','',size(user.used)),el('small','',user.quota?'از '+n(user.quota)+' GB':'نامحدود'));
    used.append(detail);
    if(user.quota){
      const frac=Math.min(1,user.used/(user.quota*1e9));
      const meter=el('progress',frac===1?'full':frac>.8?'high':'');
      meter.value=frac;meter.max=1;
      meter.setAttribute('aria-label','درصد حجم مصرفی');
      used.append(meter);
    }
    const rates=el('div','rate');
    for(const [arrow,label,speed] of [['↓','دانلود',user.down],['↑','آپلود',user.up]]){
      const line=el('div');
      line.title=label;
      line.setAttribute('aria-label',label);
      line.append(el('b','',arrow),el('bdi','',speed?n(speed)+' Mbps':'نامحدود'));
      rates.append(line);
    }
    const buttons=el('div','flex actions');
    const profile=el('button','','کانفیگ'),edit=el('button','','ویرایش');
    profile.onclick=()=>showProfile(user);
    edit.onclick=()=>openEditor(user);
    buttons.append(profile,edit);
    row.append(who,badge,used,rates,buttons);
    rows.append(row);
  }
  $('list').replaceChildren(rows);
  $('empty').hidden=$('list').childElementCount>0;
  $('first').hidden=users.length>0;
  $('emptyText').textContent=users.length?'کاربری با این مشخصات پیدا نشد.':'هنوز کاربری اضافه نشده است.';
}
async function refresh(){
  const seq=++request;
  refreshing=true;
  $('refresh').disabled=true;
  try{
    const data=await api('state');
    if(seq!==request)return;
    $('secure').hidden=true;
    $('dashboard').hidden=false;
    users=data.users;
    $('endpoint').textContent=data.relay+':'+data.port;
    $('total').textContent=n(users.length);
    $('active').textContent=n(users.filter(u=>u.online>0).length);
    $('traffic').textContent=size(users.reduce((s,u)=>s+u.used,0));
    $('last').textContent='آخرین دریافت '+new Date().toLocaleTimeString('fa-IR');
    msg('panelErr');
    render();
  }catch(e){
    if(seq===request)msg($('dashboard').hidden?'loginErr':'panelErr',e.message);
  }finally{
    if(seq===request||$('dashboard').hidden){
      refreshing=false;
      $('refresh').disabled=false;
    }
  }
}
$('signin').onsubmit=async event=>{
  event.preventDefault();
  const btn=$('signin').querySelector('button');
  btn.disabled=true;
  msg('loginErr');
  try{
    await api('login',{password:$('pw').value});
    $('pw').value='';
    await refresh();
  }catch(e){msg('loginErr',e.message)}
  finally{btn.disabled=false}
};
$('out').onclick=async()=>{
  ++request;
  $('out').disabled=true;
  try{await api('logout',{});lock('')}
  catch(e){msg('panelErr',e.message)}
  finally{$('out').disabled=false;$('refresh').disabled=refreshing=false}
};
$('query').oninput=render;
$('filter').onchange=render;
$('refresh').onclick=refresh;
for(const btn of document.querySelectorAll('[data-close]'))
  btn.onclick=()=>btn.closest('dialog').close();
function openEditor(user){
  editing=user||null;
  $('editTitle').textContent=user?'ویرایش کاربر':'کاربر جدید';
  $('username').value=user?.name||'';
  for(const key of ['quota','down','up'])$(key).value=user?.[key]||0;
  $('expires').value=user?.expires||'';
  $('enabled').checked=user?.enabled??true;
  $('save').textContent=user?'ذخیرهٔ تغییرات':'ساخت کاربر';
  $('switch').hidden=$('extra').hidden=!user;
  msg('editErr');
  $('editor').showModal();
  $('username').focus();
}
$('add').onclick=$('first').onclick=()=>openEditor();
let writing=false;
$('editor').oncancel=e=>{if(writing)e.preventDefault()};
async function mutate(action,data){
  if(writing)return;
  writing=true;
  $('fields').disabled=$('editor').querySelector('[data-close]').disabled=true;
  msg('editErr');
  const current=epoch;
  try{
    await api(action,data);
    if(current!==epoch)return;
    $('editor').close();
    await refresh();
    if(current===epoch)notify({add:'کاربر ساخته شد.',edit:'تغییرات ذخیره شد.',reset:'مصرف صفر شد.',delete:'کاربر حذف شد.'}[action]);
  }catch(e){msg('editErr',e.message)}
  finally{writing=false;$('fields').disabled=$('editor').querySelector('[data-close]').disabled=false}
}
$('editForm').onsubmit=event=>{
  event.preventDefault();
  const data={name:$('username').value.trim(),expires:$('expires').value};
  if(!data.name)return msg('editErr','نام کاربر را بنویسید.');
  for(const key of ['quota','down','up'])data[key]=$(key).valueAsNumber;
  if(editing)Object.assign(data,{id:editing.id,enabled:$('enabled').checked});
  mutate(editing?'edit':'add',data);
};
$('reset').onclick=()=>{
  if(editing&&confirm('مصرف «'+editing.name+'» صفر شود؟ این کار برگشت‌پذیر نیست.'))mutate('reset',{id:editing.id});
};
$('remove').onclick=()=>{
  if(editing&&confirm('کاربر «'+editing.name+'» و کانفیگ او برای همیشه حذف شوند؟'))mutate('delete',{id:editing.id});
};
let profileId=null;
function clearProfile(){
  profileId=null;
  $('raw').value='';
  $('raw').hidden=true;
  $('profileTitle').textContent='';
  msg('fileErr');
}
$('profile').onclose=clearProfile;
function showProfile(user){
  clearProfile();
  profileId=user.id;
  $('format').value='';
  $('profileTitle').textContent='کانفیگ '+user.name;
  $('copy').textContent='کپی کانفیگ کامل';
  $('profile').showModal();
}
$('format').onchange=()=>{
  $('raw').value='';
  $('raw').hidden=true;
  $('copy').textContent='کپی کانفیگ کامل';
  msg('fileErr');
};
async function exportFile(copy){
  const id=profileId,cur=epoch;
  if(id===null)return;
  $('download').disabled=$('copy').disabled=$('format').disabled=true;
  msg('fileErr');
  try{
    const legacy=$('format').value==='legacy';
    const profile=await api('profile?id='+encodeURIComponent(id)+(legacy?'&legacy=1':''));
    if(id!==profileId||cur!==epoch||!$('profile').open)return;
    const text=JSON.stringify(profile,null,2);
    if(copy){
      try{
        await navigator.clipboard.writeText(text);
        if(id===profileId)$('copy').textContent='کانفیگ کپی شد';
      }catch{
        if(id!==profileId||cur!==epoch||!$('profile').open)return;
        $('raw').value=text;
        $('raw').hidden=false;
        $('raw').focus();
        $('raw').select();
        msg('fileErr','متن انتخاب‌شده را دستی کپی کنید.');
      }
    }else{
      const url=URL.createObjectURL(new Blob([text],{type:'application/json'}));
      const link=el('a');
      link.href=url;
      link.download='zen-'+id+(legacy?'-vnext':'')+'.json';
      document.body.append(link);
      link.click();
      link.remove();
      setTimeout(()=>URL.revokeObjectURL(url),2000);
    }
  }catch(e){if(id===profileId)msg('fileErr',e.message)}
  finally{$('download').disabled=$('copy').disabled=$('format').disabled=false}
}
$('download').onclick=()=>exportFile(false);
$('copy').onclick=()=>exportFile(true);
setInterval(()=>{
  if(!document.hidden&&!$('dashboard').hidden&&!refreshing&&!$('out').disabled&&
     !$('editor').open&&!$('profile').open&&!$('list').contains(document.activeElement))refresh();
},15000);
refresh();
</script>
</body>
</html>
ZEN_PANEL_HTML
    python3 -I - "$work" <<'PY_UNZIP'
from pathlib import Path
from zipfile import ZipFile
from shutil import copyfileobj
import sys
work = Path(sys.argv[1])
app = work / 'app'
compile((app/'server.py').read_bytes(), 'server.py', 'exec')
with ZipFile(work/'xray.zip') as archive:
    entry = archive.getinfo('xray')
    if not 0 < entry.file_size <= 256 * 1024**2:
        sys.exit('Invalid Xray executable size.')
    with archive.open(entry) as src, (app/'xray').open('xb') as dst:
        copyfileobj(src, dst)
PY_UNZIP
    chmod 644 "$new/server.py" "$new/panel.html"
    chmod 755 "$new/xray"
    useradd --system --user-group --home-dir "$state" --no-create-home --shell /usr/sbin/nologin "$name"
    account=1
    printf '%s\n%s\n%s\n' "$stamp" "$(id -u "$name")" "$relay" > "$new/.managed"
    mv -Tn "$new" "$app"
    [[ ! -e $new ]] || die 'Application path already exists.'
    deployed=1
    mkdir -m 700 "$state"; made_state=1
    mkdir -m 700 "$runtime"; made_runtime=1
    chown "$name:$name" "$state" "$runtime"
    printf '%s\n' "$password" | as_user --init "$relay"
    ready=1
    if (( generated )); then printf 'Save this generated admin password now: %s\n' "$password" >&2; fi
    unset password
fi
if [[ ! -f $unit ]]; then
    tempunit=$(mktemp /etc/systemd/system/.zen-upgrade.XXXXXXXX)
    service_unit > "$tempunit"
    chmod 644 "$tempunit"
    ln -T "$tempunit" "$unit" || { rm -f "$tempunit"; die 'Unexpected service file.'; }
    rm -f "$tempunit"
    systemctl daemon-reload
fi
systemctl enable --now "$name.service"
for i in {1..25}; do
    if health >/dev/null 2>&1; then
        echo 'Exit healthy. Use SSH local forwarding to 127.0.0.1:51823 for the private panel.'
        echo 'Allow inbound TCP 8443 from the relay only. No firewall rules were changed.'
        exit 0
    fi
    sleep 1
done
die 'Health check failed. Private state retained. Inspect journalctl -u zen-upgrade and rerun after fixing the issue.'
