#!/usr/bin/env python3
"""Fresh CI VM only. Assign 192.88.99.45/32 to lo first, then run as root:
python3 verify.py ADMIN_PASSWORD_FILE. Both installed services must already run.
No requests to the public Internet are needed.
"""
import contextlib
import ssl
import hashlib
import copy
import http.cookiejar
import http.server
import ipaddress
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess as sp
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

ADMIN = "http://127.0.0.1:51823"
SOCKS = ("127.0.0.1", 10808)
XRAY = "/opt/zen-upgrade/xray"
TARGET = "192.88.99.45"
LARGE = secrets.token_bytes(384 * 1024)
SMALL = secrets.token_bytes(2000)
SENSITIVE = set()


class Failure(Exception):
    pass


def check(ok, note):
    if not ok:
        raise Failure(note)


def run(*args):
    out = sp.run(args, capture_output=True, timeout=45)
    check(out.returncode == 0, args[0] + " failed")
    return out.stdout


def require_local(ip):
    # Check the kernel's local route, not merely whether the IP looks private.
    route = run("ip", "-4", "route", "get", str(ip))
    check(route.startswith(b"local ") and b" dev lo " in route, "VM-local address required")


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send_data(self, payload):
        try:
            self.send_response(200)
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
        except OSError:
            pass  # The quota test deliberately interrupts the response.

    def do_GET(self):
        self.send_data(LARGE if self.path == "/download" else SMALL)

    def do_POST(self):
        self.connection.settimeout(15)
        if self.headers.get("Content-Length") == str(len(LARGE)) and self.rfile.read(len(LARGE)) == LARGE:
            self.send_data(SMALL)


class LocalHTTP(http.server.ThreadingHTTPServer):
    def handle_error(self, *args):
        pass


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


class Panel:
    def __init__(self):
        self.cookies = http.cookiejar.CookieJar()
        self.http = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect(),
                                                urllib.request.HTTPCookieProcessor(self.cookies))

    def api(self, path, body=None, refused=False):
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(ADMIN + "/api/" + path, data=data,
              headers={"Content-Type": "application/json", "Origin": ADMIN, "X-Zen": "1"})
        try:
            with self.http.open(req, timeout=15) as result:
                raw = result.read()
        except urllib.error.HTTPError as err:
            err.close()
            if refused and err.code in (401, 403):
                return
            raise Failure(f"{path.split('?')[0]} returned HTTP {err.code}") from None
        check(not refused, "Unexpected access granted")
        for cookie in self.cookies:
            if len(cookie.value) >= 16:
                SENSITIVE.add(cookie.value.encode())
        if path == "state":
            check(all(secret not in raw for secret in SENSITIVE), "Secret in public user state")
        return json.loads(raw) if raw else {}

    def login(self, password):
        for _ in range(50):
            try:
                self.api("state", refused=True)
                break
            except (urllib.error.URLError, OSError):
                time.sleep(0.2)
        else:
            raise Failure("Admin did not become ready")
        self.api("login", {"password": password})


@contextlib.contextmanager
def client(profile, folder, xray=XRAY):
    for address in (SOCKS, ("127.0.0.1",2080)):
        with socket.socket() as test:
            check(test.connect_ex(address) != 0, "Client listen port already in use")
    path = Path(folder) / "profile.json"
    path.write_text(json.dumps(profile), encoding="utf-8")
    proc = sp.Popen([xray, "run", "-c", str(path)], cwd=folder, stdin=sp.DEVNULL,
                    stdout=sp.DEVNULL, stderr=sp.DEVNULL)
    try:
        for _ in range(100):
            check(proc.poll() is None, "Xray rejected the downloaded profile")
            try:
                with socket.create_connection(SOCKS, timeout=0.5) as conn:
                    conn.sendall(b"\x05\x01\x00")
                    if conn.recv(2, socket.MSG_WAITALL) == b"\x05\x00":
                        break
            except OSError:
                pass
            time.sleep(0.05)
        else:
            raise Failure("Local SOCKS listener was not ready")
        yield
        check(proc.poll() is None, "Client exited during the test")
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=3)
        except sp.TimeoutExpired:
            proc.kill()
            proc.wait()
        path.unlink(missing_ok=True)


def transfer(url, expected=None, upload=False):
    args = ["curl", "--disable", "--silent", "--noproxy", "", "--proxy",
            "socks5h://127.0.0.1:10808", "--connect-timeout", "4", "--max-time", "5" if expected is None else "15",
            "--write-out", "%{http_code}"]
    if upload:
        args += ["--data-binary", "@-", "--header", "Expect:"]
    started = time.monotonic()
    res = sp.run([*args, url], input=LARGE if upload else b"", capture_output=True, timeout=20)
    elapsed = time.monotonic() - started
    body, code = res.stdout[:-3], res.stdout[-3:]
    print("Transfer",url.split("/")[-1],res.returncode,code, len(body), round(elapsed,2))
    if expected is None:
        check(res.returncode != 0 and not body and code == b"000", "Blocked request reached HTTP")
    elif expected == b"":
        check(res.returncode != 0 and len(body) < len(LARGE), "Quota failed to cut the download")
    else:
        check(res.returncode == 0 and code == b"200" and body == expected,
              "Proxied transfer failed or had incorrect content")
    return elapsed


def verify(password, folder, root):
    panel = Panel()
    wrong = secrets.token_hex(18)
    SENSITIVE.add(wrong.encode())
    panel.api("login", {"password": wrong}, refused=True)
    panel.login(password)
    state = panel.api("state")
    check([(row["id"],row["name"]) for row in state["users"]] == [(1,"phone")],
          "Fresh test installation required")
    relay = ipaddress.IPv4Address(state["relay"])
    require_local(relay)
    check(int(state["port"]) == 8080, "Unexpected relay port")
    name = "ci-" + secrets.token_hex(4)
    defaults = dict(name=name, quota=0, up=0, down=0, expires="")
    panel.api("add", defaults)

    def account():
        return next(r for r in panel.api("state")["users"] if r["name"] == name)

    ident = {"id": account()["id"]}
    check(type(ident["id"]) is int and ident["id"] > 0, "Invalid profile id")

    def edit(**changes):
        settings = {**ident, **defaults, "enabled": True, **changes}
        panel.api("edit", settings)
        row = account()
        check(all(row[key] == value for key, value in changes.items()), "Policy edit was not saved")

    profile = panel.api("profile?id=" + str(ident["id"]))
    out = profile["outbounds"][0]
    check(out["streamSettings"]["security"] == "tls", "Expected TLS client")
    tls = out["streamSettings"]["tlsSettings"]
    pin = tls["pinnedPeerCertSha256"]
    check(isinstance(pin, str) and len(bytes.fromhex(pin.replace(":", ""))) == 32, "Invalid TLS pin")
    settings = out["settings"]
    server = (settings.get("vnext") or settings.get("servers") or [settings])[0]
    check(server["address"] == str(relay) and int(server["port"]) == 8080, "Wrong relay endpoint")
    check(out["streamSettings"]["network"] == "httpupgrade", "Expected HTTPUpgrade")
    SENSITIVE.add(out["streamSettings"]["httpupgradeSettings"]["path"].lstrip("/").encode())
    # Keep the exported LAN endpoint unchanged after verifying that it is local.
    for record in [server, *server.get("users", [])]:
        for key in ("id", "password"):
            if isinstance(record.get(key), str) and len(record[key]) >= 12:
                SENSITIVE.add(record[key].encode())
    # Prove the exact client-facing certificate and Upgrade response separately.
    params = out["streamSettings"]["httpupgradeSettings"]
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE  # no data sent until the exact DER pin matches
    with socket.create_connection((str(relay), 8080), timeout=5) as conn:
        with ctx.wrap_socket(conn) as channel:
            check(hashlib.sha256(channel.getpeercert(binary_form=True)).hexdigest()==pin, "Incorrect TLS certificate")
            request = "GET {} HTTP/1.1\r\nHost: {}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n".format(params["path"], params["host"])
            channel.sendall(request.encode())
            check(channel.recv(200).startswith(b'HTTP/1.1 101'), "HTTP upgrade was not accepted")
    print("PASS TLS handshake and HTTP 101")
    if len(sys.argv) == 3:
        legacy = panel.api("profile?id=" + str(ident["id"]) + "&legacy=1")
        check(legacy["outbounds"][0]["settings"]["vnext"][0]["address"] == str(relay),
              "Invalid compatibility profile")
        with client(legacy, folder, sys.argv[2]):
            transfer(root + "/small", SMALL)
            transfer(root + "/download", LARGE)
        print("PASS older vnext profile, TLS and multiplex")
    bad = copy.deepcopy(profile)
    bad["outbounds"][0]["streamSettings"]["tlsSettings"]["pinnedPeerCertSha256"] = (
        ("1" if pin[0] == "0" else "0") + pin[1:])
    with client(bad, folder):
        transfer(root + "/small")
    with client(profile, folder):
        transfer(root + "/small", SMALL)
        transfer(root.replace(TARGET, "zen-probe.test") + "/small", SMALL)
        print("PASS remote name resolution in the isolated fixture")
        transfer(ADMIN + "/")
        edit(up=1, down=1)
        down = transfer(root + "/download", LARGE)
        up = transfer(root + "/upload", SMALL, upload=True)
        check(min(up, down) >= 2.2, "1 Mbps limit did not sufficiently constrain both directions")
        print(f"PASS TLS pin, private destination block, 384 KiB at 1 Mbps: {down:.2f}s down, {up:.2f}s up")
        edit()
        panel.api("reset", ident)
        edit(quota=0.0001)
        transfer(root + "/small", SMALL)
        transfer(root + "/download", b"")
        transfer(root + "/small")
        used = account()["used"]
        check(used == 100000, "Unexpected usage at quota cutoff")
    run("systemctl", "restart", "zen-upgrade")
    panel = Panel()
    panel.login(password)
    row = account()
    check(row["used"] >= used and row["quota"] == 0.0001, "Usage or quota lost after restart")
    with client(profile, folder):
        transfer(root + "/small")
        panel.api("reset", ident)
        check(account()["used"] == 0, "Reset did not clear usage")
        transfer(root + "/small", SMALL)
        edit(enabled=False)
        transfer(root + "/small")
        edit(expires="2020-01-01")
        transfer(root + "/small")
        edit()
        transfer(root + "/small", SMALL)
    panel.api("delete", ident)
    check(all(r["id"] != ident["id"] for r in panel.api("state")["users"]), "Deletion failed")
    panel.api("logout", {})
    panel.api("state", refused=True)
    print("PASS login rejection, quota cutoff, restart persistence, reset, disable, expiry, enable, delete, logout")


def main():
    check(os.geteuid() == 0 and len(sys.argv) in (2,3), "Usage on fresh VM: sudo python3 verify.py ADMIN_PASSWORD_FILE")
    os.umask(0o077)
    password = Path(sys.argv[1]).read_text().strip()
    check(len(password) >= 16, "Invalid disposable test password")
    SENSITIVE.add(password.encode())
    require_local(TARGET)
    with tempfile.TemporaryDirectory() as folder, LocalHTTP((TARGET, 0), Handler) as httpd:
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
        try:
            verify(password, folder, f"http://{TARGET}:{httpd.server_port}")
        finally:
            httpd.shutdown()
    logs = run("journalctl", "--boot", "--no-pager", "-u", "zen-upgrade.service", "-u", "zen-http-relay.service")
    check(all(secret not in logs for secret in SENSITIVE), "Credentials present in service logs")
    print("PASS service journal credential checks")


if __name__ == "__main__":
    try:
        main()
    except Exception as err:
        # Never print downloaded profiles, HTTP bodies, passwords or service logs.
        sys.exit("FAIL: " + (str(err) if isinstance(err, Failure) else type(err).__name__))
