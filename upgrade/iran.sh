#!/usr/bin/env bash
# Offline Ubuntu relay. TLS and client authentication terminate on the exit.
set -Eeuo pipefail
export LC_ALL=C
umask 022
name=zen-http-relay
dir=/etc/systemd/system
sock=$name.socket
svc=$name.service
die() { echo "Error: $*" >&2; exit 1; }
usage() { echo 'Usage: sudo bash iran.sh [EXIT_IPV4] | --status | --remove | --check [EXIT_IPV4]'; }

validate() {
    local a b c d
    [[ $1 =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || die 'Enter only an IPv4 address.'
    IFS=. read -r a b c d <<< "$1"
    (( a > 0 && a < 224 && b < 256 && c < 256 && d < 256 && a != 127 &&
       !(a == 100 && b >= 64 && b < 128) && !(a == 169 && b == 254) &&
       !(a == 192 && ((b == 0 && (c == 0 || c == 2)) || (b == 88 && c == 99))) &&
       !(a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100))) &&
       !(a == 203 && b == 0 && c == 113) )) || die 'Use a routable exit IPv4.'
    if (( a == 10 || (a == 172 && b >= 16 && b < 32) || (a == 192 && b == 168) )); then
        echo 'Private RFC1918 target. Use only for a controlled LAN test.' >&2
    fi
}
socket_unit() {
    cat <<UNIT
# Managed by zen-http-relay v1
[Unit]
Description=Zen TCP relay listener
[Socket]
ListenStream=0.0.0.0:8080
Accept=no
[Install]
WantedBy=sockets.target
UNIT
}
service_unit() {
    cat <<UNIT
# Managed by zen-http-relay v1
[Unit]
Description=Zen TCP relay with TLS passthrough
Requires=$sock
After=$sock
[Service]
Type=exec
ExecStart=$proxy $1:8443
DynamicUser=yes
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
CapabilityBoundingSet=
RestrictAddressFamilies=AF_INET AF_UNIX AF_NETLINK
UNIT
}
port_busy() {
    local file index address remote state rest
    for file in /proc/net/tcp /proc/net/tcp6; do
        [[ -r $file ]] || continue
        while read -r index address remote state rest; do
            [[ $address == *:1F90 && $state == 0A ]] && return 0
        done < "$file"
    done
    return 1
}

action=install
case ${1:-} in
    --help|-h) usage; exit 0 ;;
    --check|--status|--remove) action=${1#--}; shift ;;
    -*) usage; exit 2 ;;
esac
(( $# <= 1 )) || die 'Too many arguments.'
proxy=/usr/lib/systemd/systemd-socket-proxyd
[[ -x $proxy ]] || proxy=/lib/systemd/systemd-socket-proxyd
target=${1:-}
if [[ $action == install || $action == check ]]; then
    if [[ $action == install && -z $target ]]; then
        read -r -p 'Outside server public IPv4: ' target || die 'Exit IPv4 required.'
        [[ -n $target ]] || die 'Exit IPv4 required.'
    fi
    if [[ -n $target ]]; then validate "$target"; fi
    [[ -x $proxy ]] || die 'systemd-socket-proxyd not found.'
    echo "TCP 0.0.0.0:8080 -> ${target:-EXIT_IPV4}:8443 via $proxy"
    if [[ $action == check ]]; then
        if port_busy; then echo 'TCP 8080 already has a listener. Check --status.'; fi
        echo 'Preview only. No changes or exit connectivity test.'
        exit 0
    fi
    source /etc/os-release
    [[ $ID == ubuntu && $VERSION_ID =~ ^(22|24|26)\.04$ ]] || die 'Use Ubuntu Server 22.04, 24.04 or 26.04.'
else
    (( $# == 0 )) || die 'Unexpected argument.'
fi
(( EUID == 0 )) || die 'Run with sudo or as root.'
[[ -d /run/systemd/system ]] || die 'A systemd host is required.'
exec 9>/run/zen-http-relay.lock
flock -n 9 || die 'Another relay operation is running.'
count=0
for unit in "$sock" "$svc"; do
    path=$dir/$unit
    fragment=$(systemctl show -p FragmentPath --value "$unit" 2>/dev/null || true)
    drops=$(systemctl show -p DropInPaths --value "$unit" 2>/dev/null || true)
    [[ -z $drops && ! -d $path.d && ( -z $fragment || $fragment == "$path" ) && ! -L $path ]] ||
        die "Conflicting unit or override for $unit. Inspect it first."
    if [[ -e $path ]]; then
        [[ -f $path ]] || die "Unexpected object at $path."
        (( count+=1 ))
    fi
done
if (( count )); then
    (( count == 2 )) || die 'Partial installation. Inspect both zen-http-relay units.'
    current=$(sed -nE 's|^ExecStart=[^ ]+ ([0-9.]+):8443$|\1|p' "$dir/$svc")
    [[ -n $current ]] && cmp -s "$dir/$sock" <(socket_unit) && cmp -s "$dir/$svc" <(service_unit "$current") ||
        die 'Existing units differ from this installer. Leaving them untouched.'
    case $action in
        status)
            echo "TCP 0.0.0.0:8080 -> $current:8443"
            systemctl --no-pager status "$sock"
            systemctl show "$svc" -p ActiveState -p Result
            exit ;;
        remove)
            systemctl disable --now "$sock"
            systemctl stop "$svc"
            rm -f "$dir/$sock" "$dir/$svc"
            systemctl daemon-reload
            echo 'Relay removed. Review any manually opened firewall rules.'
            exit ;;
    esac
    [[ $current == "$target" ]] || die 'Different exit configured. Check --status and explicitly --remove before changing it.'
else
    case $action in
        status) die 'Relay is not installed.' ;;
        remove) echo 'Relay already absent.'; exit ;;
    esac
fi
if ! systemctl is-active --quiet "$sock" && port_busy; then die 'TCP 8080 already in use.'; fi

if (( !count )); then
    work=$(mktemp -d "$dir/.zen-http-relay.XXXXXXXX")
    rollback() {
        local rc=$?
        set +e
        if [[ $dir/$sock -ef $work/$sock ]]; then systemctl disable --now "$sock"; systemctl stop "$svc"; fi
        for unit in "$sock" "$svc"; do
            if [[ $dir/$unit -ef $work/$unit ]]; then rm -f "$dir/$unit"; fi
        done
        systemctl daemon-reload
        rm -rf -- "$work"
        exit "$rc"
    }
    trap rollback EXIT
    trap 'exit 130' INT TERM HUP
    socket_unit > "$work/$sock"
    service_unit "$target" > "$work/$svc"
    for unit in "$svc" "$sock"; do ln -T "$work/$unit" "$dir/$unit"; done
    systemctl daemon-reload
fi
systemctl enable --now "$sock"
systemctl start "$svc"
systemctl is-active --quiet "$sock" && systemctl is-active --quiet "$svc" || die 'Relay startup failed. Check journalctl -u zen-http-relay.service.'
if (( !count )); then trap - EXIT INT TERM HUP; rm -rf -- "$work"; fi
echo 'Relay active. Allow inbound TCP 8080 and outbound TCP 8443 to the exit in the host and provider firewalls.'
echo 'No firewall changes made. Test TLS from a client to verify the complete path.'
