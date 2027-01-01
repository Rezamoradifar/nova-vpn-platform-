#!/usr/bin/env bash
# MANUAL ONLY. Run in a freshly provisioned, disposable Ubuntu VM. Discard it
# afterwards: package changes and the exit's retained state are intentional.
set -euo pipefail
umask 077
unset DOCKER_HOST DOCKER_CONTEXT DOCKER_TLS_VERIFY DOCKER_CERT_PATH
cd -- "$(dirname -- "$0")"
[[ $EUID == 0 && $# == 1 && $1 == --disposable-vm ]] || {
    echo 'Only on a disposable VM: sudo bash test-live.sh --disposable-vm' >&2
    exit 2
}
[[ -f install.sh && -f relay.sh && -f exit.sh && -d /run/systemd/system ]]
for file in /opt/zen-{relay,exit} /etc/systemd/system/zen-{relay,engine,panel}.service /var/lib/zen-exit /run/netns/zen-target; do
    [[ ! -e $file && ! -L $file ]] || { echo "Existing $file, stopping." >&2; exit 1; }
done
if command -v docker >/dev/null; then
    docker info >/dev/null
    if docker container inspect zen-exit >/dev/null 2>&1; then exit 1; fi
    if docker container inspect zen-exit-init >/dev/null 2>&1 || docker network inspect zen-exit-net >/dev/null 2>&1; then exit 1; fi
fi
[[ -z $(ss -H -lun 'sport = :51820 or sport = :51822') && -z $(ss -H -ltn 'sport = :51821 or sport = :51822') ]]
temp=$(mktemp -d)
role=relay
lab=0
target=0
echo_pid=
drop_target() {
    if [[ -n $echo_pid ]]; then
        kill "$echo_pid" 2>/dev/null || true
        wait "$echo_pid" 2>/dev/null || true
        echo_pid=
    fi
    if (( target )); then ip netns del zen-target; target=0; fi
}
cleanup() {
    drop_target || true
    if (( lab )); then
        ip link del zen-lab 2>/dev/null || true
        bash relay.sh --remove >/dev/null 2>&1 || true
    fi
    if [[ -n $role ]]; then bash "$role.sh" --remove >/dev/null 2>&1 || true; fi
    rm -rf -- "$temp"
}
trap cleanup EXIT

# Keep all UDP test traffic local. 1.1.1.1 is only an input for address and
# route validation. The test-specific config never uses it as a destination.
sed -e 's/listen 0\.0\.0\.0:51820 /listen 127.0.0.1:51820 /' \
    -e 's/proxy_pass \$outside:51820;/proxy_pass 127.0.0.1:51822;/' relay.sh > "$temp/relay.sh"
grep -Fq 'listen 127.0.0.1:51820 udp' "$temp/relay.sh"
grep -Fq 'proxy_pass 127.0.0.1:51822;' "$temp/relay.sh"
bash "$temp/relay.sh" 1.1.1.1
bash relay.sh --status
python3 - <<'PY'
from socket import socket, AF_INET, SOCK_DGRAM
from secrets import token_bytes

def udp(port=0):
    s = socket(AF_INET, SOCK_DGRAM)
    s.bind(("127.0.0.1", port))
    s.settimeout(4)
    return s

with udp(51822) as backend, udp() as first, udp() as second:
    for size in (148, 32, 1328):
        requests = [(s, token_bytes(size)) for s in (first, second)]
        for client, payload in requests:
            client.sendto(payload, ("127.0.0.1", 51820))
        packets = [backend.recvfrom(2048) for _ in requests]
        assert {p for p, _ in packets} == {p for _, p in requests}
        for payload, address in reversed(packets):
            backend.sendto(payload[::-1], address)
        for client, payload in requests:
            assert client.recvfrom(2048) == (payload[::-1], ("127.0.0.1", 51820))
print("NGINX UDP round trips passed for two independent clients.")
PY
bash relay.sh --remove
role=install
password=$(python3 -c 'import secrets; print("Aa7!" + secrets.token_hex(14))')
# On the Jammy runner also exercise an existing v1 deployment and keep the original login and keys.
if grep -q '^VERSION_ID="22.04"' /etc/os-release && [[ -f .git/HEAD ]]; then
    git -c safe.directory="$PWD" show 9f254d86a0ce5cdd471139f17f1b2e00d26aa13c:exit.sh > "$temp/v1.sh"
    echo "18b832613a3b7e0d31cd39e277d26891934a7d63774003f8654964bf4ff6bf62  $temp/v1.sh" | sha256sum -c -
    printf '%s\n%s\n' "$password" "$password" | bash "$temp/v1.sh" 1.1.1.1 > "$temp/v1.log"
    v1key=$(docker exec zen-exit wg show wg0 public-key)
fi
if ! printf '%s\n%s\n' "$password" "$password" | bash install.sh 1.1.1.1 > "$temp/setup.log" 2>&1; then
    echo "Exit setup failed." >&2
    python3 - "$temp/setup.log" 3<<<"$password" <<'PYLOG'
import os, pathlib, sys
secret = os.read(3, 512).strip()
for line in pathlib.Path(sys.argv[1]).read_bytes().splitlines():
    if line.startswith((b"Error: ", b"docker: ", b"modprobe:", b"E: ", b"Failed", b"Job for", b"install.sh:")) or b"zen-engine" in line or b"zen-panel" in line or b"nft:" in line:
        print(line.replace(secret, b"***").decode(errors="replace"))
PYLOG
    exit 1
fi
if [[ -n ${v1key:-} ]]; then
    [[ $(docker exec zen-exit wg show wg0 public-key) == "$v1key" ]]
    echo "Original WireGuard server key retained during upgrade."
fi
python3 - "$temp/setup.log" 3<<<"$password" <<'PY'
import os, pathlib, sys
secret = os.read(3, 512).strip()
if secret in pathlib.Path(sys.argv[1]).read_bytes():
    sys.exit("Setup printed the password")
PY
# Authenticate on the new management port. No private data is written to job logs.
cat > "$temp/check.py" <<'PYAPI'
import configparser, datetime, http.cookiejar, json, os, pathlib, secrets, socket, sqlite3
import subprocess, sys, time, urllib.error, urllib.request as u

folder = pathlib.Path(__file__).parent
password = os.read(3,256).strip().decode()
origin = "http://127.0.0.1:51822"
opener = u.build_opener(u.ProxyHandler({}), u.HTTPCookieProcessor(http.cookiejar.CookieJar()))

def request(path, data=None, expected=200):
    body = None if data is None else json.dumps(data).encode()
    q = u.Request(origin+"/api/"+path, data=body, headers={"Content-Type":"application/json",
                  "Origin":origin,"Referer":origin+"/","X-Zen":"1"})
    try:
        with opener.open(q,timeout=20) as r:
            code, result = r.status, r.read()
    except urllib.error.HTTPError as e:
        code, result = e.code, e.read()
        e.close()
    assert code == expected, (path, code)
    assert password.encode() not in result, "API returned the password"
    return result

def state():
    data = json.loads(request("state"))
    assert data["healthy"] and data["relay"] == "1.1.1.1"
    return data

def user():
    return next(row for row in state()["users"] if row["name"] == "lab-device")

def await_user(test):
    for _ in range(20):
        if test(user()): return
        time.sleep(0.5)
    sys.exit("Peer never reached the expected state")

def command(*args):
    res = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60)
    assert not res.returncode, "Command failed: " + args[1]
    forbidden = [password.encode(), b"PrivateKey =", b"PresharedKey ="]
    forbidden.extend((folder/k).read_bytes().strip() for k in ("key","psk"))
    assert not any(v in res.stdout for v in forbidden), "Sensitive text in command output"

request("state", expected=401)
assert json.loads(request("login",{"username":"admin","password":password}))["ok"]
plan = dict(quota=5000000,down=2.5,up=1.5,period=30)
if sys.argv[1] == "create":
    assert not state()["users"]
    request("defaults", plan)
    request("defaults", dict(plan,quota=-1), expected=400)
    assert plan.items() <= state()["defaults"].items()
    request("create", dict(plan, name="lab-device", expires=None,link="mobile"))
    row = user()
    assert plan.items() <= row.items() and row["enabled"] and not row["blocked"]
    ident = {"id":row["id"]}
    future = (datetime.date.today()+datetime.timedelta(days=30)).isoformat()
    request("expire",dict(ident, expires=future))
    assert user()["expires"].startswith(future)
    request("expire",dict(ident, expires=None))
    assert user()["expires"] is None
    for action, active in (("disable",False),("enable",True)):
        request(action, ident)
        assert user()["enabled"] is active
    assert b"<svg" in request("qr/"+str(row["id"]))
    config = configparser.ConfigParser(interpolation=None)
    config.read_string(request("config/"+str(row["id"])).decode())
    assert config["Interface"]["MTU"]=="1280" and config["Peer"]["PersistentKeepalive"]=="25"
    assert config["Peer"]["Endpoint"] == "1.1.1.1:51820"
    assert all(v in config["Peer"]["AllowedIPs"] for v in ("0.0.0.0/0","::/0"))
    for name,value in (("key",config["Interface"]["PrivateKey"]),("psk",config["Peer"]["PresharedKey"])):
        assert value
        (folder/name).write_text(value+"\n")
    (folder/"address").write_text(config["Interface"]["Address"].split(",")[0].split("/")[0])
    command("bash","install.sh","--status")
    command("bash","install.sh","--backup")
    for pattern in ("backup-*.db","limits-backup-*.db"):
        path = max(pathlib.Path("/var/lib/zen-exit").glob(pattern),key=lambda p:p.stat().st_mtime_ns)
        assert path.stat().st_mode & 0o077 == 0
        with sqlite3.connect(path.as_uri()+"?mode=ro",uri=True) as db:
            assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
            assert db.execute("SELECT COUNT(*) FROM sqlite_master WHERE type='table'").fetchone()[0]
    request("logout",{})
    request("state",expected=401)
    print("Management authentication, defaults, profile, expiry, enable/disable, QR, configuration, status and private backups passed.")
    sys.exit(0)

assert sys.argv[1] == "traffic"
row = user()
assert plan.items() <= row.items() and plan.items() <= state()["defaults"].items()
ident = {"id":row["id"]}
def policy(quota=0, down=0, up=0):
    values = dict(ident,quota=quota,up=up,down=down,period=0)
    request("policy",values)
    assert values.items() <= user().items()

# The external-looking target is reserved for benchmarks. Bind a client
# socket to the test WG device so no UDP can fall back to a public route.
def batch(count):
    with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as sock:
        sock.setsockopt(socket.SOL_SOCKET,socket.SO_BINDTODEVICE,b"zen-lab\0")
        sock.bind(((folder/"address").read_text(),0))
        sock.connect(("198.18.234.2",45331))
        sock.settimeout(0.006)
        sent, received = set(), set()
        for i in range(count):
            payload = secrets.token_bytes(1024)
            sent.add(payload)
            sock.send(payload)
            try:
                received.add(sock.recv(2048))
            except socket.timeout:
                pass
            time.sleep(0.003)
        assert received <= sent
        return len(received)

policy()
await_user(lambda r: r["online"])
assert batch(100) >= 85, "Baseline UDP echo failed"
await_user(lambda r: r["tx"] > 0 and r["rx"] > 0)
for direction in ("up","down"):
    policy(**{direction:0.1})
    n = batch(100)
    assert 0 < n < 60, (direction,"unexpected received packet count",n)
    policy()
    assert batch(20) >= 16, "Rate limit did not clear"
request("reset",ident)
policy(quota=12288)
n = batch(35)
assert 0 < n < 15, ("quota packet count",n)
await_user(lambda r: r["blocked"])
assert batch(5) == 0, "Exhausted peer can still transfer data"
request("create",dict(plan,name="lab-other",expires=None))
other=next(r for r in state()["users"] if r["id"]!=row["id"])
assert not other["blocked"] and other["used"]==0 and other["down"]==2.5
request("reset",{"id":other["id"]})
assert user()["blocked"] and batch(5)==0
request("delete",{"id":other["id"]})
request("reset",ident)
await_user(lambda r: not r["blocked"] and r["used"] < 12288)
policy()
assert batch(20) >= 16, "Reset did not restore traffic"
request("delete",ident)
assert not state()["users"]
print("Mobile settings, isolation across two users, engine restart persistence, two-way rate limits, shared quota blocking, reset, and deletion passed.")
PYAPI
python3 "$temp/check.py" create 3<<<"$password"
systemctl restart zen-engine
for i in {1..20}; do
    if systemctl is-active --quiet zen-engine && curl --noproxy '*' -fsS --max-time 3 \
        -H 'Origin: http://127.0.0.1:51822' -H 'X-Zen: 1' http://127.0.0.1:51822/ >/dev/null; then break; fi
    sleep 1
done
[[ $(ss -H -ltn 'sport = :51822' | awk '{print $4}') == 127.0.0.1:51822 ]]
[[ $(docker port zen-exit 51821/tcp) == '127.0.0.1:51821' ]]
[[ $(docker exec zen-exit wg show wg0 listen-port) == 51820 ]]
docker exec zen-exit sh -c 'test -z "$INIT_PASSWORD"'
curl --noproxy '*' -fsS --max-time 10 -H 'Origin: http://127.0.0.1:51821' -H 'X-Zen: 1' http://127.0.0.1:51821/ >/dev/null
# Add an ephemeral real WireGuard peer and forward its handshake entirely
# through loopback and the disposable VM's Docker bridge. Do not send to WAN.
apt-get install -y --no-install-recommends wireguard-tools
public=$(docker exec zen-exit wg show wg0 public-key)
addr=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' zen-exit)
gw=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.Gateway}}{{end}}' zen-exit)
[[ -n $addr && -n $gw ]] && ip route get "$addr" | grep -q "src $gw " || exit 1
docker exec zen-exit iptables -C INPUT -i wg0 -j DROP
docker exec zen-exit iptables -C INPUT -i eth0 -p udp --dport 51820 '!' -s 1.1.1.1 -j DROP
docker exec zen-exit iptables -I INPUT -i eth0 -p udp --dport 51820 -s "$gw" -j ACCEPT
sed -e 's/51820/51822/g' -e 's/listen 0\.0\.0\.0:51822 /listen 127.0.0.1:51822 /' \
    -e "s/proxy_pass [^;]*;/proxy_pass $addr:51820;/" relay.sh > "$temp/lab.sh"
grep -Fq "proxy_pass $addr:51820;" "$temp/lab.sh"
if ip link show zen-lab >/dev/null 2>&1; then exit 1; fi
lab=1
bash "$temp/lab.sh" 1.1.1.1
peer=$(wg pubkey < "$temp/key")
docker exec zen-exit wg show wg0 peers | grep -Fxq "$peer"
ip link add zen-lab type wireguard
wg set zen-lab private-key "$temp/key" peer "$public" preshared-key "$temp/psk" endpoint 127.0.0.1:51822 allowed-ips 198.18.234.2/32 persistent-keepalive 2
ip address add "$(cat "$temp/address")/32" dev zen-lab
ip link set zen-lab up
for i in {1..20}; do
    if wg show zen-lab latest-handshakes | awk '$2>0 {ok=1} END{exit !ok}'; then break; fi
    sleep 1
done
wg show zen-lab latest-handshakes | awk '$2>0 {ok=1} END{exit !ok}'
echo 'WireGuard handshake via local NGINX relay passed.'
# Both ends of the veth live outside the host network namespace. The target
# namespace has only a route back to the lab peer, no gateway to the Internet.
exit_pid=$(docker inspect -f '{{.State.Pid}}' zen-exit)
[[ $exit_pid =~ ^[1-9][0-9]*$ ]]
ip netns add zen-target
target=1
ip -n zen-target link add zen-sink type veth peer name zen-out netns "$exit_pid"
nsenter -t "$exit_pid" -n ip addr add 198.18.234.1/30 dev zen-out
nsenter -t "$exit_pid" -n ip link set zen-out up
nsenter -t "$exit_pid" -n nft list table inet zen_limits >/dev/null
ip -n zen-target address add 198.18.234.2/30 dev zen-sink
ip -n zen-target link set zen-sink up
ip -n zen-target route add "$(cat "$temp/address")/32" via 198.18.234.1
ip route add 198.18.234.2/32 dev zen-lab
ip netns exec zen-target python3 - "$temp/ready" <<'PYSINK' &
import pathlib, socket, sys
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
    s.bind(("198.18.234.2",45331))
    pathlib.Path(sys.argv[1]).touch()
    while True:
        data, peer = s.recvfrom(2048)
        s.sendto(data,peer)
PYSINK
echo_pid=$!
for i in {1..40}; do [[ -f $temp/ready ]] && break; sleep 0.1; done
[[ -f $temp/ready ]]
python3 "$temp/check.py" traffic 3<<<"$password"
unset password
drop_target
ip link del zen-lab
bash relay.sh --remove
lab=0
bash install.sh --remove
role=''

if docker container inspect zen-exit >/dev/null 2>&1; then exit 1; fi
echo 'Panel startup, binding, WireGuard listener, credential cleanup and removal passed.'
echo 'This does not test public routes, carrier filtering or a real phone.'
