#!/usr/bin/env bash
# Zen Tunnel 2 - install the exit, policy engine and private UI from one release.
set -Eeuo pipefail
export LC_ALL=C
unset DOCKER_CONTEXT DOCKER_HOST DOCKER_TLS_VERIFY DOCKER_CERT_PATH
cd -- "$(dirname -- "$0")"
umask 022
app=/opt/zen-panel
base=/var/lib/zen-exit
sys=/etc/systemd/system
marker='# Managed by Zen Tunnel 2'
fail() { echo "Error: $*" >&2; exit 1; }
case ${1:-} in
    --help|-h) echo 'sudo bash install.sh [RELAY_IPV4] | --status | --backup | --remove | --dry-run RELAY_IPV4'; exit 0 ;;
    --dry-run) bash exit.sh "$@"; echo 'Limits inside the exit network namespace. Private panel on 127.0.0.1:51822.'; exit ;;
esac
(( EUID == 0 )) || fail "Run with sudo."
[[ -d /run/systemd/system ]] || fail "A systemd VM is required."
exec 8>/run/zen-install.lock
flock -n 8 || fail "Another installer is running."
installed=0
if [[ -e $app || -L $app ]]; then
    [[ -d $app && ! -L $app && -f $app/version && $(<"$app/version") == "$marker" ]] ||
        fail "Unmanaged $app. Inspect first."
    installed=1
fi
for name in zen-panel zen-engine; do
    unit="$sys/$name.service"
    if [[ -e $unit || -L $unit ]]; then
        [[ ! -L $unit && -f $unit ]] && grep -Fxq "$marker" "$unit" || fail "Already in use: $unit"
    elif [[ -n $(systemctl show "$name" -p FragmentPath --value 2>/dev/null || true) ]]; then
        fail "A different $name service already exists."
    fi
done
status() {
    systemctl is-active --quiet zen-engine zen-panel &&
    curl -fsS --noproxy '*' --max-time 3 http://127.0.0.1:51822/health >/dev/null &&
    python3 -I "$app/engine.py" --status
}
case ${1:-} in
    --status)
        bash exit.sh --status
        status
        exit ;;
    --backup)
        bash exit.sh --backup
        python3 -I "$app/engine.py" --backup
        exit ;;
    --remove)
        if (( installed )); then
            systemctl disable --now zen-panel.service zen-engine.service
            rm -f "$sys/zen-panel.service" "$sys/zen-engine.service"
            systemctl daemon-reload
        fi
        bash exit.sh --remove
        echo 'Limits and installers are retained. The local web and engine services are disabled.'
        exit ;;
esac
[[ $# -le 1 ]] || fail "Expected only the relay IP."
relay=${1:-}
if [[ -z $relay && -f $base/relay ]]; then relay=$(<"$base/relay"); fi
if [[ -z $relay ]]; then read -r -p "Iran relay public IPv4: " relay || fail "IPv4 required."; fi
bash exit.sh --dry-run "$relay" >/dev/null
if [[ -e $base/relay && $(<"$base/relay") != "$relay" ]]; then fail "Relay IP differs. Read the migration notes."; fi
. /etc/os-release
[[ $ID == ubuntu && ( $VERSION_ID == 22.04 || $VERSION_ID == 24.04 ) ]] || fail "Use Ubuntu Server 22.04 or 24.04."
for f in exit.sh install.sh engine.py panel.py panel.html; do [[ -s $f ]] || fail "Missing release file: $f"; done
if ! systemctl is-active --quiet zen-panel; then
    [[ -z $(ss -H -ltn 'sport = :51822') ]] || fail "TCP 51822 is already in use."
fi
pkgs=()
for pkg in nftables wireguard-tools python3 curl; do
    bin=$pkg
    case $pkg in nftables) bin=nft ;; wireguard-tools) bin=wg ;; esac
    command -v "$bin" >/dev/null || pkgs+=("$pkg")
done
if (( ${#pkgs[@]} )); then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --no-remove "${pkgs[@]}"
fi
command -v nsenter >/dev/null || fail "Install util-linux."
for m in nf_tables nft_limit nft_quota; do
    modprobe "$m" || fail "Missing $m. Install matching linux-modules-extra for this Ubuntu kernel."
done
if ! getent passwd zen-panel >/dev/null; then
    getent group zen-panel >/dev/null && fail "Existing zen-panel group. Inspect first."
    useradd --system --user-group --home-dir /nonexistent --shell /usr/sbin/nologin zen-panel
fi
[[ $(id -u zen-panel) != 0 && $(id -gn zen-panel) == zen-panel &&
    $(getent passwd zen-panel | cut -d: -f6-7) == /nonexistent:/usr/sbin/nologin ]] || fail "Unexpected zen-panel account."
install -d -m 755 /opt
work=$(mktemp -d /opt/.zen-work.XXXXXXXX)
stage="$work/next"
mkdir -m 755 "$stage"
for f in panel.py engine.py panel.html install.sh exit.sh; do install -m 0644 "$f" "$stage/$f"; done
printf '%s\n' "$marker" > "$stage/version"
python3 -I -m py_compile "$stage/engine.py" "$stage/panel.py"
cat > "$stage/zen-engine.service" <<UNIT
$marker
[Unit]
Description=Zen Tunnel volume and rate limits
After=network-online.target docker.service
Wants=docker.service
StartLimitIntervalSec=0
[Service]
Type=simple
User=root
Group=zen-panel
RuntimeDirectory=zen-engine
RuntimeDirectoryMode=0750
UMask=0077
ExecStart=/usr/bin/python3 -I -u /opt/zen-panel/engine.py
Restart=always
RestartSec=2
ProtectSystem=strict
ReadWritePaths=/var/lib/zen-exit /run/zen-engine
ProtectHome=yes
PrivateTmp=yes
NoNewPrivileges=yes
[Install]
WantedBy=multi-user.target
UNIT
cat > "$stage/zen-panel.service" <<UNIT
$marker
[Unit]
Description=Zen Tunnel private management panel
After=zen-engine.service
Wants=zen-engine.service
[Service]
Type=simple
User=zen-panel
Group=zen-panel
ExecStart=/usr/bin/python3 -I -u /opt/zen-panel/panel.py
Restart=on-failure
RestartSec=3
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
PrivateTmp=yes
PrivateDevices=yes
CapabilityBoundingSet=
NoNewPrivileges=yes
UMask=0077
[Install]
WantedBy=multi-user.target
UNIT
legacy=0
swapped=0
restore=0
ok=0
if (( installed )) && systemctl is-active --quiet zen-engine; then restore=1; fi
finish() {
    rc=$?
    set +e
    if (( !ok )); then
        if (( swapped )); then
            systemctl disable --now zen-panel zen-engine >/dev/null 2>&1
            rm -f "$sys/zen-panel.service" "$sys/zen-engine.service"
            mv "$app" "$work/failed"
            if [[ -d $work/previous ]]; then
                mv "$work/previous" "$app" || { echo "Restore files kept in $work"; exit 1; }
                if (( restore )); then install -m 644 "$app"/zen-{engine,panel}.service "$sys/"; fi
            fi
            systemctl daemon-reload
        fi
        if (( legacy )); then
            if [[ $(docker inspect -f '{{index .Config.Labels "org.zen-tunnel.quota"}}' zen-exit 2>/dev/null) == v2 ]]; then docker rm -f zen-exit >/dev/null; fi
            docker rename zen-exit-v1-held zen-exit && docker update --restart unless-stopped zen-exit >/dev/null && docker start zen-exit >/dev/null ||
                echo "Inspect the retained zen-exit-v1-held container."
        fi
        if (( restore )); then systemctl enable --now zen-engine zen-panel; fi
    fi
    rm -rf -- "$work"
    exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT TERM HUP
if [[ -f $base/data/wg-easy.db && -f $base/revision ]]; then
    bash exit.sh --backup
    if [[ -f $base/limits.db ]]; then python3 -I "$stage/engine.py" --backup; fi
fi
if command -v docker >/dev/null && docker inspect --type container zen-exit >/dev/null 2>&1; then
    [[ $(docker inspect -f '{{index .Config.Labels "org.zen-tunnel.exit"}}' zen-exit) == v1 && -s $base/data/wg-easy.db ]] || fail "Unmanaged exit."
    if [[ $(docker inspect -f '{{index .Config.Labels "org.zen-tunnel.quota"}}' zen-exit) != v2 ]]; then
        if docker inspect zen-exit-v1-held >/dev/null 2>&1; then fail "Inspect existing zen-exit-v1-held first."; fi
        docker rename zen-exit zen-exit-v1-held
        legacy=1
        docker update --restart=no zen-exit-v1-held >/dev/null
        docker stop zen-exit-v1-held >/dev/null
    fi
fi
ZEN_SETUP=2 bash "$stage/exit.sh" "$relay"
if (( installed )); then
    systemctl stop zen-panel zen-engine 2>/dev/null || true
    mv "$app" "$work/previous"
fi
swapped=1
mv "$stage" "$app"
install -m 644 "$app"/zen-{engine,panel}.service "$sys/"
systemctl daemon-reload
systemctl enable --now zen-engine zen-panel
for i in {1..25}; do
    if status 2>/dev/null; then
        ok=1
        if (( legacy )); then docker rm zen-exit-v1-held >/dev/null; fi
        echo 'Zen Tunnel 2 installed. SSH local forward 51822 -> 127.0.0.1:51822. Login as admin.'
        exit 0
    fi
    sleep 1
done
journalctl -u zen-engine -u zen-panel -n 15 --no-pager >&2 || true
fail "Private panel or enforcement failed validation. Check the service logs."
