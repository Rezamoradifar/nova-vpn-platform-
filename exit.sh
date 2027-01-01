#!/usr/bin/env bash
# Zen Tunnel — exit and user panel. Runs on the non-relay Ubuntu VPS.
set -Eeuo pipefail
set +x
export LC_ALL=C
unset DOCKER_HOST DOCKER_CONTEXT DOCKER_TLS_VERIFY DOCKER_CERT_PATH
umask 022
app=zen-exit
state=/var/lib/zen-exit
modules_file=/etc/modules-load.d/zen-exit.conf
modules=(wireguard ip_tables iptable_filter iptable_nat iptable_mangle ip6_tables ip6table_filter ip6table_nat ip6table_mangle)
module_list() { printf '%s\n' "# Managed by zen-exit v1" "${modules[@]}"; }
net=zen-exit-net
label=org.zen-tunnel.exit
rev=v1
image=ghcr.io/wg-easy/wg-easy:15.5.0@sha256:071f79a639e9361123a5e57733107320207b844ddbbd92dfa6962f541fe8aac8
fail() { echo "Error: $*" >&2; exit 1; }
usage() { echo "Usage: sudo bash exit.sh [--dry-run] [RELAY_IPV4] | --status | --backup | --remove"; }
tips() {
    echo "Endpoint for clients: $relay:51820. Only allow UDP 51820 from $relay on the exit provider firewall."
    echo "Do not open TCP 51821. Forward it from your device via SSH:"
    echo "  ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:51822:127.0.0.1:51822 USER@EXIT_IP"
    echo "Open http://127.0.0.1:51822/ on that device after the installation completes. User: admin."
}
mode=install
case ${1:-} in
    --help|-h) usage; exit 0 ;;
    --status|status) mode=status; shift ;;
    --backup|backup) mode=backup; shift ;;
    --remove|remove) mode=remove; shift ;;
    --dry-run|dry-run) mode=preview; shift ;;
    -*) usage; exit 2 ;;
esac
if [[ $mode == install || $mode == preview ]]; then
    (( $# <= 1 )) || fail "Expected one relay IPv4."
    relay=${1:-}
    if [[ -z $relay ]]; then
        read -r -p "Iran relay public IPv4: " relay || fail "IPv4 required."
    fi
    [[ $relay =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || fail "Invalid IPv4."
    IFS=. read -r a b c d <<< "$relay"
    (( a > 0 && a < 224 && b < 256 && c < 256 && d < 256 &&
       a != 10 && a != 127 && !(a == 100 && b >= 64 && b < 128) &&
       !(a == 169 && b == 254) && !(a == 172 && b >= 16 && b < 32) &&
       !(a == 192 && (b == 168 || (b == 0 && (c == 0 || c == 2)) || (b == 88 && c == 99))) &&
       !(a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100))) &&
       !(a == 203 && b == 0 && c == 113) )) || fail "Use a public unicast IPv4."
    echo "Plan: WireGuard on 51820/udp, wg-easy 15.5.0 on host 127.0.0.1:51821, persistent data in $state."
    if [[ $mode == preview ]]; then tips; exit 0; fi
else
    (( $# == 0 )) || fail "Unexpected arguments."
fi
if [[ $mode == install && ${ZEN_SETUP:-} != 2 ]]; then fail "Start with bash install.sh to include the v2 limits engine."; fi
(( EUID == 0 )) || fail "Run with sudo."
[[ -d /run/systemd/system ]] || fail "A systemd host is required."
exec 9>/run/zen-exit.lock
flock -n 9 || fail "Another installer is running."
existing=0
if [[ -e $state || -L $state ]]; then
    [[ -d $state && ! -L $state && -f $state/revision && -s $state/relay &&
      -d $state/data && ! -L $state/data && -s $state/data/wg-easy.db && $(<"$state/revision") == "$rev" ]] ||
        fail "Unmanaged or partial state in $state. Inspect it before continuing."
    existing=1
    if [[ $mode == install ]]; then
        [[ $(<"$state/relay") == "$relay" ]] || fail "Existing relay differs. No change made. See the migration notes."
    fi
    relay=$(<"$state/relay")
elif [[ $mode != install ]]; then
    if [[ $mode == remove ]]; then echo "Already absent."; exit 0; fi
    fail "Panel is not installed."
fi
if [[ $mode == backup ]]; then
    python3 - "$state" <<'PY'
import os, sqlite3, sys, tempfile
state=sys.argv[1]
fd, name = tempfile.mkstemp(prefix="backup-", suffix=".db", dir=state)
os.close(fd)
src=sqlite3.connect("file:"+state+"/data/wg-easy.db?mode=ro", uri=True)
dest=sqlite3.connect(name)
src.backup(dest)
assert dest.execute("PRAGMA integrity_check").fetchone()==("ok",), "integrity check failed"
src.close()
dest.close()
print("Private SQLite backup including VPN keys. Store securely offline:", name)
PY
    exit 0
fi
if [[ $mode == install ]]; then
    if [[ -e $modules_file || -L $modules_file ]]; then
        [[ ! -L $modules_file ]] && module_list | cmp -s - "$modules_file" ||
            fail "Unmanaged $modules_file. Inspect it first."
    fi
    . /etc/os-release
    [[ $ID == ubuntu && ( $VERSION_ID == 22.04 || $VERSION_ID == 24.04 ) ]] || fail "Use Ubuntu 22.04 or 24.04."
    case $(dpkg --print-architecture) in amd64|arm64) ;; *) fail "Use amd64 or arm64." ;; esac
    route=$(ip -4 route get "$relay") || fail "No route to the relay."
    [[ $route != local\ * ]] || fail "The relay must be a different machine."
    if (( !existing )); then
        udp=$(ss -H -lun 'sport = :51820')
        tcp=$(ss -H -ltn 'sport = :51821')
        [[ -z $udp && -z $tcp ]] ||
            fail "UDP 51820 or TCP 51821 already used. No existing service will be stopped."
    fi
    packages=()
    for pkg in curl python3 kmod; do
        binary=$pkg
        [[ $pkg != kmod ]] || binary=modprobe
        command -v "$binary" >/dev/null || packages+=("$pkg")
    done
    if ! command -v docker >/dev/null; then packages+=(docker.io ca-certificates); fi
    if (( ${#packages[@]} )); then
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --no-remove "${packages[@]}"
    fi
    systemctl enable --now docker
fi
docker version --format '{{.Server.Version}}' >/dev/null || fail "Local Docker is unavailable."
owned() { [[ $(docker inspect --type container --format '{{index .Config.Labels "org.zen-tunnel.exit"}}' "$1" 2>/dev/null) == "$rev" ]]; }
has() { docker inspect --type container "$1" >/dev/null 2>&1; }
our_net() { [[ $(docker network inspect --format '{{index .Labels "org.zen-tunnel.exit"}}' "$net" 2>/dev/null) == "$rev" ]]; }
ready() {
    local target=$1 url
    [[ $(docker exec "$target" wg show wg0 listen-port 2>/dev/null) == 51820 ]] || return 1
    [[ $(docker port "$target" 51821/tcp 2>/dev/null) == 127.0.0.1:51821 ]] || return 1
    url=$(curl -fsS --noproxy '*' -L --max-redirs 3 --max-time 3 -o /dev/null -w '%{url_effective}' http://127.0.0.1:51821/ 2>/dev/null) || return 1
    [[ $url == http://127.0.0.1:51821/* && $url != */setup/* ]]
}
wait_ready() {
    local i
    for ((i=0;i<60;i++)); do
        if ready "$1"; then return 0; fi
        sleep 1
    done
    fail "Startup checks failed. Check WireGuard kernel support, netfilter, IPv6 kernel support and Docker networking."
}
installed=0
if has "$app"; then
    owned "$app" && (( existing )) || fail "Refusing to replace an unknown $app container."
    installed=1
fi
if docker network inspect "$net" >/dev/null 2>&1; then
    our_net || fail "Another network uses $net."
fi
case $mode in
    status)
        (( installed )) || fail "No running deployment. Configuration retained."
        ready "$app" || fail "Panel or WireGuard unavailable. Check: sudo docker logs --tail 30 zen-exit"
        echo "Panel and local WireGuard interface ready."
        tips
        docker exec "$app" wg show wg0 latest-handshakes | awk '{n++; if ($2>0 && systime()-$2<180) r++} END {print "Peers:",n+0,"with recent handshakes (<180s):",r+0}'
        exit ;;
    remove)
        if (( installed )); then docker rm -f "$app" >/dev/null; fi
        if our_net; then docker network rm "$net" >/dev/null; fi
        if [[ -f $modules_file && ! -L $modules_file ]] && module_list | cmp -s - "$modules_file"; then
            rm -f -- "$modules_file"
        fi
        echo "Containers removed. Data and keys retained under $state. Review firewall rules."
        exit ;;
esac
version=$(docker version --format '{{.Server.Version}}')
[[ ${version%%.*} =~ ^[0-9]+$ ]] && (( ${version%%.*} >= 28 )) ||
    fail "Upgrade Docker Engine to 28+ for loopback port isolation."
if (( installed )); then
    docker start "$app" >/dev/null
    wait_ready "$app"
    echo "Already installed. Users and password unchanged."
    tips
    exit 0
fi
for module in "${modules[@]}"; do
    modprobe "$module" || fail "Missing $module. Use a full Ubuntu VM with matching kernel modules."
done
docker image inspect "$image" >/dev/null 2>&1 || docker pull "$image"
umask 077
stage='' secret='' boot='' started='' network_created=0
cleanup() {
    local code=$?
    set +e
    if [[ -n $boot ]]; then docker rm -f "$boot" >/dev/null 2>&1; fi
    if [[ -n $secret ]]; then rm -f -- "$secret"; fi
    if [[ -n $stage ]]; then rm -rf -- "$stage"; fi
    if (( code != 0 )); then
        if [[ -n $started ]]; then docker rm -f "$started" >/dev/null 2>&1; fi
        if (( network_created )); then docker network rm "$net" >/dev/null 2>&1; fi
    fi
    exit "$code"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
if ! our_net; then
    docker network create --driver bridge --ipv6 --label "$label=$rev" "$net" >/dev/null
    network_created=1
fi
# Applied at each container start, before Node opens the web listener. Traffic
# from VPN peers cannot reach panel sockets, other peers or private addresses.
guard=$(cat <<'GUARD'
# Fail closed on every container start until the host restores the quotas.
nft 'add table inet zen_limits; add chain inet zen_limits startup { type filter hook forward priority 11; policy drop; }'
iptables -I INPUT -i eth0 -p udp --dport 51820 ! -s "$RELAY_IP" -j DROP
ip6tables -I INPUT -i eth0 -p udp --dport 51820 -j DROP
iptables -I INPUT -i wg0 -j DROP
ip6tables -I INPUT -i wg0 -j DROP
for block in 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/4 240.0.0.0/4; do
    iptables -t mangle -A PREROUTING -i wg0 -d "$block" -j DROP
done
for block in ::1/128 fc00::/7 fe80::/10 ff00::/8; do
    ip6tables -t mangle -A PREROUTING -i wg0 -d "$block" -j DROP
done
if [ -f /run/zen-password ]; then
    INIT_PASSWORD=$(cat /run/zen-password)
    export INIT_PASSWORD
fi
exec node server/index.mjs
GUARD
)
run_panel() {
    local folder=$1
    shift
    docker run -d --label "$label=$rev" --label org.zen-tunnel.quota=v2 --network "$net" --cap-add NET_ADMIN \
        --sysctl net.ipv4.ip_forward=1 --sysctl net.ipv4.conf.all.src_valid_mark=1 \
        --sysctl net.ipv6.conf.all.disable_ipv6=0 --sysctl net.ipv6.conf.all.forwarding=1 \
        --sysctl net.ipv6.conf.default.forwarding=1 --log-opt max-size=5m --log-opt max-file=2 \
        -p 127.0.0.1:51821:51821/tcp --mount "type=bind,src=$folder,dst=/etc/wireguard" \
        -e INSECURE=true -e HOST=0.0.0.0 -e DISABLE_VERSION_CHECK=true -e RELAY_IP="$relay" \
        --entrypoint /usr/bin/dumb-init "$@" "$image" /bin/sh -eu -c "$guard"
}
if (( !existing )); then
    stage=$(mktemp -d /var/lib/.zen-exit.XXXXXXXX)
    mkdir "$stage/data"
    secret=$(mktemp /run/.zen-pass.XXXXXXXX)
    IFS= read -r -s -p "New panel password for admin (16-72 printable ASCII characters): " password || fail "Password required."
    echo
    IFS= read -r -s -p "Repeat password: " again || fail "Repeat required."
    echo
    [[ $password == "$again" && $password =~ ^[[:graph:]]{16,72}$ ]] || fail "Passwords must match. Use 16-72 printable ASCII characters without spaces."
    printf '%s' "$password" > "$secret"
    unset password again
    boot=$(run_panel "$stage/data" --rm --name zen-exit-init \
        --mount "type=bind,src=$secret,dst=/run/zen-password,readonly" \
        -e INIT_ENABLED=true -e INIT_USERNAME=admin -e INIT_HOST="$relay" -e INIT_PORT=51820 \
        -e INIT_DNS=1.1.1.1,1.0.0.1 -e INIT_ALLOWED_IPS=0.0.0.0/0,::/0)
    wait_ready "$boot"
    docker stop -t 15 "$boot" >/dev/null
    for ((i=0;i<50;i++)); do
        if ! has "$boot"; then break; fi
        sleep 0.1
    done
    boot=''
    rm -f "$secret"
    secret=''
    [[ -s $stage/data/wg-easy.db ]] || fail "Panel database not created."
    printf '%s\n' "$rev" > "$stage/revision"
    printf '%s\n' "$relay" > "$stage/relay"
    mv -T "$stage" "$state"
    stage=''
fi
started=$(run_panel "$state/data" --name "$app" --restart unless-stopped -p 0.0.0.0:51820:51820/udp)
wait_ready "$started"
module_list | install -m 0644 /dev/stdin "$modules_file"
echo "Installed. Local WireGuard and panel checks passed. Test a real client through the relay."
tips
