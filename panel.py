#!/usr/bin/env python3
"""Loopback-only UI for Zen Tunnel. Run as an unprivileged user with socket access."""
import base64
import collections
import datetime as dt
import hashlib
import http.cookiejar
import http.cookies
import http.server
import json
import pathlib
import re
import secrets
import socket
import threading
import time
import urllib.error
import urllib.request

PORT = 51822
WG = "http://127.0.0.1:51821"
SOCKET = "/run/zen-engine/control.sock"
MAX_REPLY = 4 * 1024 * 1024
COOKIE = "zen_admin"
SESSIONS = {}
LOCK = threading.Lock()
WRITE = threading.Lock()
ATTEMPTS = collections.deque()


class Problem(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


def check(ok, message="اطلاعات واردشده معتبر نیست."):
    if not ok:
        raise Problem(400, message)


def valid_id(value):
    check(type(value) is int and 0 < value <= 2**53 - 1)
    return value


def expiry(value):
    if value is None:
        return None
    check(isinstance(value, str) and re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", value))
    try:
        dt.date.fromisoformat(value)
    except ValueError:
        raise Problem(400, "تاریخ انقضا معتبر نیست.") from None
    return value + "T23:59:59+03:30"


def limits(data):
    q, d, u, p = (data.get(key) for key in ("quota", "down", "up", "period"))
    check(type(q) is int and 0 <= q <= 10**15)
    check(type(p) is int and 0 <= p <= 365)
    for x in (d, u):
        check(type(x) in (float, int) and 0 <= x <= 10000 and round(x, 1) == x)
    return dict(quota=q, down=d, up=u, period=p)


def engine(op, **fields):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        conn.settimeout(12)
        conn.connect(SOCKET)
        conn.sendall(json.dumps({"op": op, **fields}).encode() + b"\n")
        with conn.makefile("rb") as stream:
            out = json.loads(stream.readline(MAX_REPLY + 1))
    status = out.pop("_status", 200)
    if status != 200 or "error" in out:
        raise Problem(status if status in (400, 404, 409, 422, 503) else 503,
                      out.get("error") or "اعمال تنظیمات مصرف ممکن نیست.")
    return out


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


class Session:
    def __init__(self):
        self.open = urllib.request.build_opener(
            urllib.request.ProxyHandler({}), NoRedirect(),
            urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
        self.created = self.last = time.monotonic()
        self.pending = False
        self.lock = threading.Lock()

    def request(self, path, data=None, method=None, raw=False):
        headers = {"Content-Type": "application/json", "Origin": WG, "Referer": WG + "/"}
        payload = json.dumps(data).encode() if data is not None else None
        req = urllib.request.Request(WG + "/api/" + path, payload, headers, method=method)
        try:
            with self.open.open(req, timeout=8) as resp:
                body = resp.read(MAX_REPLY + 1)
        except urllib.error.HTTPError as error:
            error.close()
            if error.code == 401:
                raise Problem(401, "ورود تأیید نشد. دوباره وارد شوید.") from None
            if error.code in (400, 403, 404, 409, 422, 429):
                raise Problem(error.code, "درخواست در سرویس WireGuard پذیرفته نشد.") from None
            raise Problem(502, "پاسخ سرویس WireGuard نامعتبر است.") from None
        if len(body) > MAX_REPLY:
            raise Problem(502, "حجم پاسخ سرویس بیش از حد مجاز است.")
        if raw:
            return body
        result = json.loads(body)
        if not isinstance(result, dict):
            raise Problem(502, "پاسخ نامعتبر از سرویس WireGuard.")
        return result

    def admin(self):
        admin = self.request("session")
        if self.pending or admin.get("role") != 1:
            raise Problem(403, "ورود با حساب مدیر لازم است.")


def link_options(data):
    mode = data.get("link", "keep")
    check(mode in ("keep", "mobile", "standard"))
    if mode == "keep":
        return {}
    return {"mtu":1280 if mode=="mobile" else 1420, "persistentKeepalive":25 if mode=="mobile" else 0}


def change(session, op, data):
    if op == "defaults":
        engine(op, **limits(data))
    elif op == "create":
        policy = limits(data)
        options = link_options(data)
        name = data.get("name")
        check(isinstance(name, str) and 1 <= len(name.strip()) <= 96 and
              not re.search(r"[\x00-\x1f\x7f]", name), "نام دستگاه معتبر نیست.")
        check("expires" in data)
        row = session.request("client", {"name": name.strip(), "expiresAt": expiry(data["expires"])})
        cid = valid_id(row.get("clientId"))
        try:
            if options:
                current = session.request(f"client/{cid}")
                current.update(options)
                session.request(f"client/{cid}", current)
            engine("policy", id=cid, **policy)
        except Exception:
            # Do not distribute a new profile if its requested policy was not accepted.
            try:
                session.request(f"client/{cid}", method="DELETE")
            except Exception:
                raise Problem(503, "تنظیم محدودیت ناموفق بود. وضعیت دستگاه تازه را بررسی کنید.") from None
            raise
        return {"ok": True, "id": cid}
    else:
        cid = valid_id(data.get("id"))
        endpoint = f"client/{cid}"
        if op == "policy":
            engine(op, id=cid, **limits(data))
        elif op == "reset":
            engine(op, id=cid)
        elif op in ("enable", "disable"):
            session.request(endpoint + "/" + op, {})
        elif op == "delete":
            session.request(endpoint, method="DELETE")
        elif op == "expire":
            check("expires" in data)
            # Pinned v15.5 expects the full public client form. Only the date
            # comes from the browser; all other fields are fetched server-side.
            row = session.request(endpoint)
            row["expiresAt"] = expiry(data["expires"])
            row.update(link_options(data))
            session.request(endpoint, row)
        else:
            raise Problem(404, "عملیات پیدا نشد.")
    return {"ok": True}


def prune(now):
    for key, s in list(SESSIONS.items()):
        if now - s.created >= (300 if s.pending else 28800) or now - s.last > 1800:
            del SESSIONS[key]


def throttle():
    now = time.monotonic()
    with LOCK:
        while ATTEMPTS and now - ATTEMPTS[0] > 60:
            ATTEMPTS.popleft()
        if len(ATTEMPTS) >= 12:
            raise Problem(429, "تعداد تلاش‌ها زیاد است. یک دقیقه دیگر تلاش کنید.")
        ATTEMPTS.append(now)


def page():
    doc = pathlib.Path(__file__).with_name("panel.html").read_bytes().replace(b"\r\n", b"\n")
    def hashes(tag):
        bodies = re.findall(rb"<" + tag + rb"\b[^>]*>(.*?)</" + tag + rb"\s*>", doc, re.I | re.S)
        return " ".join("'sha256-" + base64.b64encode(hashlib.sha256(body).digest()).decode() + "'"
                        for body in bodies) or "'none'"

    return doc, ("default-src 'none'; script-src " + hashes(b"script") +
                 "; style-src " + hashes(b"style") +
                 "; img-src 'self' data: blob:; connect-src 'self'; "
                 "font-src data:; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")


class Handler(http.server.BaseHTTPRequestHandler):
    # Never include paths, session tokens or profile data in service logs.
    def log_message(self, *args):
        pass

    def respond(self, obj, status=200, mime="application/json; charset=utf-8", filename=None, csp=None):
        body = obj if isinstance(obj, bytes) else json.dumps(obj, allow_nan=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "same-origin")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        self.send_header("Content-Security-Policy", csp or "default-src 'none'; frame-ancestors 'none'; sandbox")
        if filename:
            self.send_header("Content-Disposition", f'attachment; filename="{filename}"')
        if self.new_cookie is not None:
            extra = "" if self.new_cookie else "; Max-Age=0"
            self.send_header("Set-Cookie", f"{COOKIE}={self.new_cookie}; Path=/api/; HttpOnly; SameSite=Strict{extra}")
        self.end_headers()
        self.wfile.write(body)

    def decode(self):
        if self.command != "POST":
            return {}
        check(self.headers.get("X-Zen") == "1" and self.headers.get_content_type() == "application/json")
        check(len(self.headers.get_all("Content-Length", [])) == 1 and not self.headers.get("Transfer-Encoding"))
        size = self.headers["Content-Length"]
        check(re.fullmatch(r"[0-9]{1,5}", size) and 0 < int(size) <= 8192)
        try:
            data = json.loads(self.rfile.read(int(size)).decode("utf-8"))
            json.dumps(data, ensure_ascii=False, allow_nan=False).encode()
        except (ValueError, UnicodeError, RecursionError):
            raise Problem(400, "فرمت درخواست درست نیست.") from None
        check(isinstance(data, dict))
        return data

    def authenticate(self, op, data, session):
        throttle()
        if op == "login":
            name, password = data.get("username"), data.get("password")
            check(isinstance(name, str) and 1 <= len(name) <= 128 and
                  isinstance(password, str) and 1 <= len(password) <= 512)
            session = Session()
            status = session.request("auth/password", {"username": name, "password": password, "remember": False})
        else:
            if not session or not session.pending:
                raise Problem(401, "ابتدا رمز حساب را وارد کنید.")
            code = data.get("code")
            check(isinstance(code, str) and re.fullmatch(r"[0-9]{6}", code), "کد شش رقمی را وارد کنید.")
            status = session.request("auth/verify-2fa", {"totpCode": code})
        pending = op == "login" and status.get("status") == "TOTP_REQUIRED"
        if not pending and status.get("status") != "success":
            raise Problem(400, "کد ورود معتبر نیست یا منقضی شده است.")
        session.pending = pending
        if not pending:
            session.admin()
        key = secrets.token_urlsafe(32)
        with LOCK:
            SESSIONS.pop(self.key, None)
            while len(SESSIONS) >= 32:
                del SESSIONS[min(SESSIONS, key=lambda x: SESSIONS[x].last)]
            SESSIONS[key] = session
        self.new_cookie = key
        self.respond({"totp": True} if pending else {"ok": True})

    def route(self):
        host = self.headers.get("Host")
        if (len(self.headers.get_all("Host", [])) != 1 or
                host not in (f"127.0.0.1:{PORT}", f"localhost:{PORT}") or
                self.headers.get("Origin", "http://" + host) != "http://" + host or
                self.headers.get("Sec-Fetch-Site") not in (None, "none", "same-origin")):
            raise Problem(403, "فقط اتصال محلی مجاز است.")
        path = self.path.partition("?")[0]
        if self.command == "GET":
            if path == "/":
                return self.respond(self.server.html, mime="text/html; charset=utf-8", csp=self.server.csp)
            if path == "/health":
                return self.respond({"ok": True})
        if not path.startswith("/api/"):
            raise Problem(404, "صفحه پیدا نشد.")
        op = path[5:]
        data = self.decode()
        cookie = http.cookies.SimpleCookie()
        try:
            cookie.load(self.headers.get("Cookie", ""))
        except http.cookies.CookieError:
            pass
        self.key = cookie[COOKIE].value if COOKIE in cookie else ""
        with LOCK:
            prune(time.monotonic())
            session = SESSIONS.get(self.key)
        if self.command == "POST" and op == "login":
            return self.authenticate(op, data, None)
        if not session:
            raise Problem(401, "وارد حساب مدیر شوید.")
        with session.lock:
            with LOCK:
                if SESSIONS.get(self.key) is not session:
                    raise Problem(401, "دوباره وارد حساب شوید.")
                session.last = time.monotonic()
            if self.command == "POST" and op == "logout":
                with LOCK:
                    SESSIONS.pop(self.key, None)
                self.new_cookie = ""
                try:
                    session.request("session", method="DELETE")
                except (Problem, OSError):
                    pass
                return self.respond({"ok": True})
            if self.command == "POST" and op == "totp":
                return self.authenticate(op, data, session)
            if session.pending:
                raise Problem(401, "کد ورود دومرحله‌ای لازم است.")
            session.admin()
            if self.command == "GET":
                if op == "state":
                    return self.respond(engine("state"))
                match = re.fullmatch(r"(qr|config)/([1-9][0-9]{0,15})", op)
                if match:
                    cid = valid_id(int(match[2]))
                    if match[1] == "qr":
                        return self.respond(session.request(f"client/{cid}/qrcode.svg", raw=True), mime="image/svg+xml")
                    return self.respond(session.request(f"client/{cid}/configuration", raw=True),
                                        mime="application/octet-stream", filename=f"Zen-{cid}.conf")
                raise Problem(404, "صفحه پیدا نشد.")
            with WRITE:
                result = change(session, op, data)
            return self.respond(result)

    def do_GET(self):
        self.new_cookie = None
        try:
            self.route()
        except Problem as error:
            self.respond({"error": str(error)}, error.status)
        except (BrokenPipeError, ConnectionResetError):
            return
        except Exception:
            self.respond({"error": "ارتباط با سرویس مدیریت برقرار نشد."}, 503)

    do_POST = do_GET


class Web(http.server.ThreadingHTTPServer):
    slots = threading.BoundedSemaphore(24)

    def process_request(self, request, address):
        if not self.slots.acquire(False):
            self.shutdown_request(request)
            return
        request.settimeout(12)
        super().process_request(request, address)

    def process_request_thread(self, request, address):
        try:
            super().process_request_thread(request, address)
        finally:
            self.slots.release()

    def handle_error(self, request, address):
        pass


if __name__ == "__main__":
    with Web(("127.0.0.1", PORT), Handler) as server:
        server.html, server.csp = page()
        server.serve_forever()
