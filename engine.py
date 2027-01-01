"""Zen Tunnel 2. Kernel limits in the exit's network namespace only."""
import contextlib
import grp
import ipaddress
import json
import os
from pathlib import Path
import secrets
import signal
import socket
import sqlite3
import subprocess
import sys
import time

BASE = Path("/var/lib/zen-exit")
SOCKET = Path("/run/zen-engine/control.sock")
TABLE = "inet zen_limits"
POLL = 2
DEFAULTS = dict(quota=0, down=0, up=0, period=0)


class Invalid(Exception):
    pass


def validate(req):
    result = {}
    for key, maximum in (("quota",10**15),("period",365),("up",10000),("down",10000)):
        value = req.get(key)
        if type(value) not in (int, float) or not 0 <= value <= maximum:
            raise Invalid("عدد واردشده خارج از محدوده است.")
        if key in ("quota", "period"):
            if type(value) is not int:
                raise Invalid("حجم و دوره باید عدد صحیح باشند.")
        elif round(value, 1) != value:
            raise Invalid("سرعت را با حداکثر یک رقم اعشار وارد کنید.")
        result[key] = value
    return result


def shell(args, **opts):
    return subprocess.run(args, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, timeout=6, **opts).stdout


@contextlib.contextmanager
def namespace():
    # Keep a reference to the correct network namespace even on Docker restart.
    fmt = '{{.State.Pid}} {{index .Config.Labels "org.zen-tunnel.quota"}} {{.HostConfig.NetworkMode}}'
    def inspect():
        return shell(["docker","inspect","--type","container","--format",fmt,"zen-exit"]).strip().split()
    identity = inspect()
    if len(identity) != 3 or identity[1:] != ["v2","zen-exit-net"] or int(identity[0]) <= 1:
        raise RuntimeError("No matching isolated v2 container")
    fd = os.open("/proc/%d/ns/net" % int(identity[0]), os.O_RDONLY)
    try:
        if os.fstat(fd).st_ino == os.stat("/proc/self/ns/net").st_ino or inspect() != identity:
            raise RuntimeError("Unexpected network namespace")
        def run(*cmd, script=None):
            return shell(["nsenter","--net=/proc/self/fd/%s" % fd,"--",*cmd],
                         pass_fds=(fd,), input=script)
        yield run
    finally:
        os.close(fd)


def row_dict(cursor, row):
    return dict(zip((f[0] for f in cursor.description), row))


def profiles():
    db = sqlite3.connect("file:"+str(BASE/"data/wg-easy.db")+"?mode=ro", uri=True, timeout=2)
    try:
        db.row_factory = row_dict
        rows = db.execute("""SELECT id,name,ipv4_address,ipv6_address,enabled,expires_at,mtu,persistent_keepalive,
                            public_key,created_at FROM clients_table WHERE interface_id='wg0' ORDER BY id""")
        out = {}
        for r in rows:
            i = r["id"]
            if type(i) is not int or i <= 0:
                raise RuntimeError("Invalid peer id")
            out[i] = dict(id=i, name=r["name"], ip=str(ipaddress.IPv4Interface(r["ipv4_address"]).ip),
                          ip6=str(ipaddress.IPv6Interface(r["ipv6_address"]).ip), enabled=bool(r["enabled"]),
                          expires=r["expires_at"], mtu=r["mtu"], keepalive=r["persistent_keepalive"], created=r["created_at"], key=r["public_key"])
        return out
    finally:
        db.close()


def apply_policy(item, values, now):
    if values["period"] != item.get("period"):
        item["resetAt"] = now + values["period"]*86400 if values["period"] else 0
    if values["quota"] != item.get("quota"):
        item["blocked"] = False
    item.update(values)
    q = item["quota"]
    item["blocked"] = bool(q and (item["blocked"] or item["rx"]+item["tx"] >= q))


def reset(item, now, manual):
    item.update(rx=0, tx=0, blocked=False)
    span = item["period"]*86400
    if span:
        start = now if manual else item["resetAt"]
        item["resetAt"] = start + ((now-start)//span+1)*span


def generate(items, gen):
    # One shared quota expression and two independent rate buckets per account,
    # regardless of IP version. Only admitted inner traffic is counted.
    table = TABLE
    lines = [f"delete table {table}", f"add table {table}", f"add chain {table} gen_{gen}",
             f"add chain {table} traffic {{ type filter hook forward priority 10; policy drop; }}",
             f'add rule {table} traffic iifname "wg0" oifname "wg0" drop']
    active = [p for p in items.values() if p["enabled"] and not p["blocked"]]
    for p in active:
        i = int(p["id"])
        lines.append(f"add chain {table} peer{i}")
        rule = f"add rule {table} peer{i}"
        for direction, key in (("iifname","up"),("oifname","down")):
            if p[key]:
                rate = round(125000*p[key])
                burst = min(262144, max(16384, rate//20))
                lines.append(f'{rule} {direction} "wg0" limit rate over {rate} bytes/second burst {burst} bytes drop')
        if p["quota"]:
            remaining = p["quota"]-p["rx"]-p["tx"]
            if remaining <= 0:
                raise RuntimeError("Inconsistent remaining quota")
            lines.append(f'{rule} quota over {remaining} bytes counter drop comment "b{i}"')
        lines.append(f'{rule} iifname "wg0" counter accept comment "r{i}"')
        lines.append(f'{rule} oifname "wg0" counter accept comment "t{i}"')
    if active:
        for proto, key in (("ip","ip"),("ip6","ip6")):
            mappings = ", ".join(f'{ipaddress.ip_address(p[key])} : jump peer{int(p["id"])}' for p in active)
            for device, match in (("iifname","saddr"),("oifname","daddr")):
                lines.append(f'add rule {table} traffic {device} "wg0" {proto} {match} vmap {{ {mappings} }}')
    return "\n".join(lines)+"\n"


def counters(raw):
    gen, data = None, {}
    for elem in raw["nftables"]:
        if "chain" in elem:
            name = elem["chain"]["name"]
            if name.startswith("gen_"):
                gen = name[4:]
        rule = elem.get("rule", {})
        label = rule.get("comment","")
        if label and label[0] in "brt" and label[1:].isdigit():
            for expression in rule["expr"]:
                if "counter" in expression:
                    data[label] = int(expression["counter"]["bytes"])
    return (None if any(e.get("chain",{}).get("name") == "startup" for e in raw["nftables"]) else gen), data


def sample(items, values):
    for i, p in items.items():
        i = str(i)
        if not p["enabled"] or p["blocked"]:
            continue
        if not {"r"+i, "t"+i} <= values.keys():
            raise RuntimeError("Missing forwarding counters")
        p["rx"] = p["baseRx"] + values["r"+i]
        p["tx"] = p["baseTx"] + values["t"+i]
        if p["quota"] and (values.get("b"+i,0) or p["rx"]+p["tx"] >= p["quota"]):
            p["blocked"] = True


class Engine:
    def __init__(self):
        self.db = sqlite3.connect(BASE/"limits.db")
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.execute("PRAGMA synchronous=FULL")
        self.db.execute("CREATE TABLE IF NOT EXISTS limits (id INTEGER PRIMARY KEY, body TEXT NOT NULL)")
        self.cache = dict(self.db.execute("SELECT id,body FROM limits"))
        self.failed = False

    def write(self, records):
        changed = {}
        for i,p in records.items():
            body = json.dumps(p, sort_keys=True, ensure_ascii=False, separators=(",",":"))
            if self.cache.get(i) != body:
                changed[i] = body
        removed = self.cache.keys()-records.keys()
        if removed or changed:
            with self.db:
                self.db.executemany("DELETE FROM limits WHERE id=?",[(i,) for i in removed])
                self.db.executemany("INSERT OR REPLACE INTO limits(id,body) VALUES (?,?)",changed.items())
            self.cache.update(changed)
            for i in removed:
                del self.cache[i]

    def sync(self, req):
        with namespace() as run:
            return self.step(req, run, profiles(), int(time.time()))

    def step(self, req, run, users, now):
        op = req.get("op")
        if op not in ("state","policy","reset","defaults"):
            raise Invalid("عملیات نامعتبر است.")
        if op in ("policy","reset"):
            if type(req.get("id")) is not int or req["id"] not in users:
                raise Invalid("کاربر پیدا نشد.")
        if op in ("policy","defaults"):
            validated = validate(req)
        records = {i:json.loads(body) for i,body in self.cache.items()}
        meta = records.pop(0, {"gen":None, "defaults":DEFAULTS.copy()})
        kernel, values = counters(json.loads(run("nft","-j","list","table","inet","zen_limits")))
        dirty = kernel is None or kernel != meta["gen"]
        if not dirty:
            sample(records, values)
        # IDs are auto-incrementing in wg-easy. Preserve policies on key rotation.
        if set(records) != set(users):
            dirty = True
        items = {}
        for i, user in users.items():
            p = records.get(i)
            if p is None or p["created"] != user["created"]:
                p = dict(rx=0,tx=0,resetAt=0,blocked=False)
                apply_policy(p, meta["defaults"], now)
                dirty = True
            for key in ("id","created","ip","ip6","enabled"):
                if p.get(key) != user[key]:
                    dirty = True
                p[key] = user[key]
            if p["resetAt"] and now >= p["resetAt"]:
                reset(p, now, False)
                dirty = True
            items[i] = p
        if op == "defaults":
            meta["defaults"] = validated
        elif op in ("reset","policy"):
            p = items[req["id"]]
            if op == "reset":
                reset(p, now, True)
            else:
                apply_policy(p, validated, now)
            dirty = True
        if dirty:
            meta["gen"] = secrets.token_hex(8)
            script = generate(items,meta["gen"])
            run("nft","-f","-",script=script)
            for p in items.values():
                p.update(baseRx=p["rx"],baseTx=p["tx"])
        self.write({0:meta, **items})
        if op != "state":
            return {"ok":True}
        seen = {}
        for line in run("wg","show","wg0","latest-handshakes").splitlines():
            key, stamp = line.split()
            seen[key] = int(stamp)
        result = []
        for i,p in items.items():
            user = users[i]
            last = seen.get(user["key"],0)
            shown = {k:p[k] for k in ("id","ip","enabled","quota","down","up","rx","tx","period","resetAt","blocked")}
            shown.update(name=user["name"], expires=user["expires"], mtu=user.get("mtu"), keepalive=user.get("keepalive"),
                         used=p["rx"]+p["tx"], online=bool(last and now-last<180 and p["enabled"]), last=last)
            result.append(shown)
        return {"users":result,"defaults":meta["defaults"],"updated":now,"healthy":True,
                "relay":str(ipaddress.IPv4Address((BASE/"relay").read_text().strip()))}


def backup():
    import tempfile
    db = sqlite3.connect("file:"+str(BASE/"limits.db")+"?mode=ro",uri=True)
    fd,path = tempfile.mkstemp(prefix="limits-backup-",suffix=".db",dir=BASE)
    os.close(fd)
    target = sqlite3.connect(path)
    db.backup(target)
    if target.execute("PRAGMA integrity_check").fetchone() != ("ok",):
        raise RuntimeError("Limits backup integrity check failed")
    target.close()
    db.close()
    print("Limits, quota and counters backup:",path)


def rpc(req, address=SOCKET):
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(12)
        s.connect(str(address))
        s.sendall(json.dumps(req).encode()+b"\n")
        return json.loads(s.makefile("rb").readline(16000000))


def serve():
    engine = Engine()
    stopping = False
    def stop(*args):
        nonlocal stopping
        stopping = True
    signal.signal(signal.SIGTERM,stop)
    signal.signal(signal.SIGINT,stop)
    def process(req):
        try:
            result = engine.sync(req)
            if engine.failed:
                print("Exit limits service restored",flush=True)
            engine.failed = False
            return result
        except Invalid as exc:
            return {"_status":400,"error":str(exc)}
        except Exception as exc:
            if not engine.failed:
                err = type(exc).__name__
                if isinstance(exc,subprocess.CalledProcessError) and "nft" in exc.cmd:
                    err += " " + exc.stderr[:500]
                print("Unable to synchronize limits:",err,flush=True)
            engine.failed = True
            return {"_status":503,"error":"ارتباط با سرویس محدودیت‌ها برقرار نیست. وضعیت سرور را بررسی کنید."}
    with socket.socket(socket.AF_UNIX) as server:
        SOCKET.unlink(missing_ok=True)
        server.bind(str(SOCKET))
        os.chown(SOCKET,0,grp.getgrnam("zen-panel").gr_gid)
        os.chmod(SOCKET,0o660)
        server.listen(32)
        next_poll = 0
        while not stopping:
            if time.monotonic() >= next_poll:
                process({"op":"state"})
                next_poll = time.monotonic()+POLL
            server.settimeout(max(0.01,min(0.5,next_poll-time.monotonic())))
            try:
                client,_ = server.accept()
            except TimeoutError:
                continue
            with client:
                client.settimeout(2)
                try:
                    line = client.makefile("rb").readline(2049)
                    if len(line)>2048 or not line.endswith(b"\n"):
                        continue
                    req = json.loads(line)
                    if isinstance(req,dict):
                        client.sendall(json.dumps(process(req),ensure_ascii=False).encode()+b"\n")
                except (ValueError,OSError):
                    continue
        process({"op":"state"})
    engine.db.close()


if __name__ == "__main__":
    os.umask(0o077)
    if sys.argv[1:] == ["--backup"]:
        backup()
    elif sys.argv[1:] == ["--status"]:
        data = rpc({"op":"state"})
        if not data.get("healthy"):
            sys.exit("Limits service unhealthy")
        print("Limits ready. Profiles:",len(data["users"]),"Blocked:",sum(x["blocked"] for x in data["users"]))
    elif len(sys.argv)==1:
        serve()
    else:
        sys.exit("Usage: engine.py [--status|--backup]")
