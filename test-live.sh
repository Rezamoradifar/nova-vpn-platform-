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
[[ -f relay.sh && -f exit.sh && -d /run/systemd/system ]]
for file in /opt/zen-{relay,exit} /etc/systemd/system/zen-relay.service /var/lib/zen-exit; do
    [[ ! -e $file && ! -L $file ]] || { echo "Existing $file, stopping." >&2; exit 1; }
done
if command -v docker >/dev/null; then
    docker info >/dev/null
    if docker container inspect zen-exit >/dev/null 2>&1; then exit 1; fi
    if docker container inspect zen-exit-init >/dev/null 2>&1 || docker network inspect zen-exit-net >/dev/null 2>&1; then exit 1; fi
fi
[[ -z $(ss -H -lun 'sport = :51820 or sport = :51822') && -z $(ss -H -ltn 'sport = :51821') ]]
temp=$(mktemp -d)
role=relay
lab=0
cleanup() {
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
role=exit
password=$(python3 -c 'import secrets; print("Aa7!" + secrets.token_hex(14))')
if ! printf '%s\n%s\n' "$password" "$password" | bash exit.sh 1.1.1.1 > "$temp/setup.log" 2>&1; then
    echo "Exit setup failed." >&2
    python3 - "$temp/setup.log" 3<<<"$password" <<'PYLOG'
import os, pathlib, sys
secret = os.read(3, 512).strip()
for line in pathlib.Path(sys.argv[1]).read_bytes().splitlines():
    if line.startswith((b"Error: ", b"docker: ", b"modprobe:", b"E: ")):
        print(line.replace(secret, b"***").decode(errors="replace"))
PYLOG
    exit 1
fi
python3 - "$temp/setup.log" 3<<<"$password" <<'PY'
import os, pathlib, sys
secret = os.read(3, 512).strip()
if secret in pathlib.Path(sys.argv[1]).read_bytes():
    sys.exit("Setup printed the password")
PY
# Authenticate through the private HTTP endpoint without logging secrets.
python3 - "$temp" 3<<<"$password" <<'PYAPI'
import configparser, http.cookiejar, json, os, pathlib, sys, urllib.request as u
folder=pathlib.Path(sys.argv[1])
origin="http://127.0.0.1:51821"
opener=u.build_opener(u.ProxyHandler({}),u.HTTPCookieProcessor(http.cookiejar.CookieJar()))
def request(path, data=None):
    body=None if data is None else json.dumps(data).encode()
    q=u.Request(origin+"/api/"+path,data=body,headers={"Content-Type":"application/json","Origin":origin,"Referer":origin+"/"})
    with opener.open(q,timeout=10) as r:
        return r.read()
password=os.read(3,256).strip().decode()
assert json.loads(request("auth/password",{"username":"admin","password":password,"remember":False}))["status"]=="success"
assert json.loads(request("session"))["username"]=="admin"
created=json.loads(request("client",{"name":"lab-device","expiresAt":None}))
assert created["success"]
path="client/"+str(created["clientId"])
assert b"<svg" in request(path+"/qrcode.svg")
config=configparser.ConfigParser(interpolation=None)
config.read_string(request(path+"/configuration").decode())
assert config["Peer"]["Endpoint"]=="1.1.1.1:51820"
assert "0.0.0.0/0" in config["Peer"]["AllowedIPs"] and "::/0" in config["Peer"]["AllowedIPs"]
for action in ("disable","enable"):
    assert json.loads(request(path+"/"+action,{}))["success"]
(folder/"key").write_text(config["Interface"]["PrivateKey"]+"\n")
(folder/"psk").write_text(config["Peer"]["PresharedKey"]+"\n")
(folder/"address").write_text(config["Interface"]["Address"].split(",")[0].split("/")[0])
print("Panel login, create, QR, default relay, config export and disable/enable passed.")
PYAPI
unset password
bash exit.sh --status
bash exit.sh --backup
[[ $(docker port zen-exit 51821/tcp) == '127.0.0.1:51821' ]]
[[ $(docker exec zen-exit wg show wg0 listen-port) == 51820 ]]
docker exec zen-exit sh -c 'test -z "$INIT_PASSWORD"'
curl --noproxy '*' -fsS --max-time 10 http://127.0.0.1:51821/ >/dev/null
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
wg set zen-lab private-key "$temp/key" peer "$public" preshared-key "$temp/psk" endpoint 127.0.0.1:51822 allowed-ips 10.8.0.1/32 persistent-keepalive 2
ip address add "$(cat "$temp/address")/32" dev zen-lab
ip link set zen-lab up
for i in {1..20}; do
    if wg show zen-lab latest-handshakes | awk '$2>0 {ok=1} END{exit !ok}'; then break; fi
    sleep 1
done
wg show zen-lab latest-handshakes | awk '$2>0 {ok=1} END{exit !ok}'
echo 'WireGuard handshake via local NGINX relay passed.'
ip link del zen-lab
bash relay.sh --remove
lab=0
bash exit.sh --remove
role=''

if docker container inspect zen-exit >/dev/null 2>&1; then exit 1; fi
echo 'Panel startup, binding, WireGuard listener, credential cleanup and removal passed.'
echo 'This does not test public routes, carrier filtering or a real phone.'
