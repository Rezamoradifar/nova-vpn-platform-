#!/usr/bin/env bash
# Ubuntu 22.04/24.04. A fixed UDP relay only. No WireGuard keys on this host.
set -Eeuo pipefail
export LC_ALL=C
umask 022
name=zen-relay
base=/opt/$name
unit=/etc/systemd/system/$name.service
mark='# Managed by zen-relay v1'

fail() { echo "Error: $*" >&2; exit 1; }
usage() { echo "Usage: sudo bash relay.sh [--dry-run] [OUTSIDE_IPV4] | --status | --remove"; }
listeners() { ss -H -lunp 'sport = :51820'; }
firewall() {
    echo 'Allow inbound UDP 51820 on the relay and outbound UDP 51820 to the exit.'
    echo 'If UFW is active: sudo ufw allow 51820/udp'
    echo 'Check provider firewalls too. No firewall rules were changed.'
}

mode=install
case ${1:-} in
    --help|-h) usage; exit 0 ;;
    --status|status) mode=status; shift ;;
    --remove|remove) mode=remove; shift ;;
    --dry-run|dry-run) mode=preview; shift ;;
    -*) usage; exit 2 ;;
esac
if [[ $mode == install || $mode == preview ]]; then
    (( $# <= 1 )) || fail "Expected one outside IPv4."
    outside=${1:-}
    if [[ -z $outside ]]; then
        read -r -p "Outside WireGuard server public IPv4: " outside || fail "IPv4 required."
    fi
    # Reject ambiguous octets, local addresses, multicast and special-use networks.
    [[ $outside =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || fail "Invalid IPv4."
    IFS=. read -r a b c d <<< "$outside"
    (( a > 0 && a < 224 && b < 256 && c < 256 && d < 256 &&
       a != 10 && a != 127 && !(a == 100 && b >= 64 && b < 128) &&
       !(a == 169 && b == 254) && !(a == 172 && b >= 16 && b < 32) &&
       !(a == 192 && (b == 168 || (b == 0 && (c == 0 || c == 2)) || (b == 88 && c == 99))) &&
       !(a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100))) &&
       !(a == 203 && b == 0 && c == 113) )) || fail "Use a public unicast IPv4."
    echo "Plan: 0.0.0.0:51820/udp -> $outside:51820/udp via isolated NGINX ($name)."
    if [[ $mode == preview ]]; then firewall; exit 0; fi
else
    (( $# == 0 )) || fail "Unexpected arguments."
fi

(( EUID == 0 )) || fail "Run with sudo."
[[ -d /run/systemd/system ]] || fail "A systemd host is required."
exec 9>/run/zen-relay.lock
flock -n 9 || fail "Another installer is running."
existing=0
if [[ -e $unit || -L $unit || -e $base || -L $base ]]; then
    [[ -d $base && ! -L $base && -f $unit && ! -L $unit && -f $base/nginx.conf ]] &&
        grep -Fxq "$mark" "$unit" && grep -Fxq "$mark" "$base/nginx.conf" ||
        fail "Unmanaged or partial installation. Inspect $unit and $base."
    existing=1
elif [[ -n $(systemctl show "$name.service" -p FragmentPath --value 2>/dev/null || true) ]]; then
    fail "Another service already uses $name."
fi
case $mode in
    status)
        (( existing )) || fail "Relay is not installed."
        grep 'proxy_pass' "$base/nginx.conf"
        listeners
        systemctl --no-pager status "$name.service"
        exit ;;
    remove)
        (( existing )) || { echo "Already absent."; exit 0; }
        systemctl disable --now "$name.service"
        rm -f "$unit" "$base"/{nginx,ngx_stream_module.so,nginx.conf}
        rmdir "$base" || echo "Additional files remain at $base."
        systemctl daemon-reload
        echo "Removed relay. Review any manually opened UDP firewall rules."
        exit ;;
esac

. /etc/os-release
[[ $ID == ubuntu ]] || fail "Use Ubuntu 22.04 or 24.04."
case $VERSION_ID in
    22.04) pkg=nginx-core; logflag='' ;;
    24.04) pkg=nginx; logflag='-e stderr' ;;
    *) fail "Use Ubuntu 22.04 or 24.04." ;;
esac
case $(dpkg --print-architecture) in amd64|arm64) ;; *) fail "Use amd64 or arm64." ;; esac
route=$(ip -4 route get "$outside") || fail "No route to exit."
[[ $route != local\ * ]] || fail "The exit must be a different machine."
running=0; enabled=0
if (( existing )); then
    if systemctl is-active --quiet "$name"; then running=1; fi
    if systemctl is-enabled --quiet "$name"; then enabled=1; fi
fi
sockets=$(listeners)
if (( !running )) && [[ -n $sockets ]]; then fail "UDP 51820 is already in use."; fi

mkdir -p /opt
work=$(mktemp -d /opt/.zen-relay.XXXXXXXX)
new=$work/new
replacing=0
cleanup() {
    local rc=$?
    set +e
    if (( replacing )); then
        echo 'Startup failed. Restoring previous installation.' >&2
        systemctl stop "$name" 2>/dev/null
        if (( !enabled )); then systemctl disable "$name" 2>/dev/null; fi
        if [[ -d $work/previous || $existing == 0 ]]; then
            rm -f "$unit"
            if [[ -d $base ]]; then mv "$base" "$work/failed"; fi
            if (( existing )); then
                mv "$work/previous" "$base" && cp -p "$work/unit.old" "$unit" ||
                    { echo "Recovery files kept in $work" >&2; exit 1; }
            fi
        fi
        systemctl daemon-reload
        if (( running )); then systemctl start "$name" || echo "Check journalctl -u $name" >&2; fi
    fi
    rm -rf -- "$work"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# Extract the matching distribution packages privately. Never install nginx.service
# or activate a default HTTP site. Re-run this installer to refresh both binaries.
apt-get update
if [[ $pkg == nginx-core ]] && ! dpkg-query -W -f='${Status}' libpcre3 2>/dev/null | grep -q 'ok installed'; then
    apt-get install -y --no-install-recommends libpcre3
fi
mkdir "$new" "$work/download"
chmod 711 "$work"
chown _apt "$work/download"
( cd "$work/download" && apt-get download "$pkg" libnginx-mod-stream )
for archive in "$work"/download/*.deb; do dpkg-deb -x "$archive" "$work/unpack"; done
install -m 755 "$work/unpack/usr/sbin/nginx" "$new/nginx"
install -m 644 "$work/unpack/usr/lib/nginx/modules/ngx_stream_module.so" "$new/"
cat > "$new/nginx.conf" <<CONF
$mark
load_module ngx_stream_module.so;
daemon off;
worker_processes 2;
error_log stderr warn;
pid /run/zen-relay/nginx.pid;
events { worker_connections 4096; }
stream {
    server {
        listen 0.0.0.0:51820 udp reuseport;
        proxy_pass $outside:51820;
        proxy_timeout 3m;
    }
}
CONF
cat > "$work/unit" <<UNIT
$mark
[Unit]
Description=Zen WireGuard UDP relay
After=network.target

[Service]
Type=exec
DynamicUser=yes
RuntimeDirectory=zen-relay
# Old NGINX opens its compiled log path before reading error_log stderr.
# Bind only inside this service's mount namespace.
TemporaryFileSystem=/var/log
BindPaths=/run/zen-relay:/var/log/nginx
ExecStartPre=$base/nginx -t -q -p $base/ -c nginx.conf $logflag
ExecStart=$base/nginx -p $base/ -c nginx.conf $logflag
Restart=on-failure
RestartSec=5
LimitNOFILE=16384
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
NoNewPrivileges=yes
CapabilityBoundingSet=
RestrictAddressFamilies=AF_INET AF_UNIX

[Install]
WantedBy=multi-user.target
UNIT

if (( existing )) && cmp -s "$work/unit" "$unit" && diff -qr "$base" "$new" >/dev/null; then
    echo "Relay configuration unchanged."
else
    if (( existing )); then
        for path in "$base"/* "$base"/.[!.]* "$base"/..?*; do
            [[ -e $path || -L $path ]] || continue
            case ${path##*/} in nginx|nginx.conf|ngx_stream_module.so) ;; *) fail "Extra file in $base. Move it before upgrading." ;; esac
        done
        cp -p "$unit" "$work/unit.old"
    fi
    replacing=1
    if (( existing )); then mv "$base" "$work/previous"; fi
    mv "$new" "$base"
    install -m 644 "$work/unit" "$unit"
    systemctl daemon-reload
    systemctl restart "$name"
fi
systemctl enable --now "$name"
for ((i=0; i<20; i++)); do
    pid=$(systemctl show "$name" -p MainPID --value)
    sockets=$(listeners)
    if [[ $pid =~ ^[1-9][0-9]*$ && $sockets == *"pid=$pid,"* ]] && systemctl is-active --quiet "$name"; then
        replacing=0
        echo "Relay listening. Confirm a fresh handshake on the exit after connecting the phone."
        firewall
        echo "Re-run this installer periodically for NGINX security updates."
        exit 0
    fi
    sleep 0.2
done
journalctl -u "$name" -n 12 --no-pager >&2 || true
fail "Could not verify the UDP listener."
