#!/usr/bin/env bash
# Optional listener for the existing Zen HTTPUpgrade TLS exit. Run on the exit only.
set +x
set -Eeuo pipefail
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022
exec 3>&1 1>&2
die(){ echo "$*" >&2; exit 1; }
usage(){ die 'Usage: sudo bash zen443.sh EXIT_IPV4 | --undo-command EXIT_IPV4 | --remove'; }
proxy_source(){
cat <<'ZEN_PROXY_SOURCE'
"""One fixed TCP destination. No TLS termination, account data or request logs."""
import asyncio
import ipaddress
import sys


async def pump(reader, writer):
    while chunk := await asyncio.wait_for(reader.read(65536), 660):
        writer.write(chunk)
        await asyncio.wait_for(writer.drain(), 60)


async def serve(relay, listen=443, backend=8443):
    busy = 0

    async def accept(client, downstream):
        nonlocal busy
        peer = downstream.get_extra_info("peername")
        if not peer or peer[0] not in {relay, "127.0.0.1"} or busy >= 1024:
            downstream.close()
            return
        busy += 1
        upstream = None
        tasks = []
        try:
            server, upstream = await asyncio.wait_for(
                asyncio.open_connection("127.0.0.1", backend), 5)
            tasks = [asyncio.create_task(pump(client, upstream)),
                     asyncio.create_task(pump(server, downstream))]
            await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        except (OSError, asyncio.TimeoutError):
            pass
        finally:
            busy -= 1
            for task in tasks:
                task.cancel()
            downstream.close()
            if upstream:
                upstream.close()
            if tasks:
                await asyncio.gather(*tasks, return_exceptions=True)

    listener = await asyncio.start_server(accept, "0.0.0.0", listen, reuse_port=False)
    async with listener:
        await listener.serve_forever()


if __name__ == "__main__":
    asyncio.run(serve(str(ipaddress.IPv4Address(sys.argv[1]))))
ZEN_PROXY_SOURCE
}
iran_source(){
cat <<'ZEN_IRAN_SOURCE'
#!/bin/bash
set -eu
umask 022
fail(){ echo "$*" >&2; exit 1; }
ip=${1-}
pin=${2-}
oct='(0|[1-9][0-9]?|1[0-9]{2}|2[0-4][0-9]|25[0-5])'
[[ $EUID = 0 && $# = 2 && $ip =~ ^($oct\.){3}$oct$ && ( $pin = undo || $pin =~ ^[a-fA-F0-9]{64}$ ) ]] || fail BAD_ARGS
probe(){
 local got
 got=$(timeout 12 openssl s_client -connect "$1" -noservername -alpn http/1.1 </dev/null 2>/dev/null | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 | tr -d :)
 [[ -n $got ]] || fail "NO_ROUTE $1"
 [[ ${got^^} = "${pin^^}" ]] || fail "PIN_MISMATCH $1"
}
cd /etc/systemd/system
u=zen-http-relay.service
s=zen-http-relay.socket
d=$u.d
f=$d/90-zen443.conf
exec 9>/run/zen-http-relay.lock
flock -n 9 || fail BUSY
[[ -f $s && -f $u && ! -L $s && ! -L $u && ! -L $d && ! -L $f ]] || fail CONFLICT
p=/lib/systemd/systemd-socket-proxyd
grep -Fxq "ExecStart=$p $ip:8443" "$u" || p=/usr$p
grep -Fxq "ExecStart=$p $ip:8443" "$u" || fail WRONG_EXIT
[[ $(sha256sum <"$s") = 16da22c02f4b4524ff9603097f9c64d0ac08953f15dc8496a68735cfc0dea0fa* &&
 $(sed 's/^ExecStart=.*/ExecStart=PROXY/' "$u"|sha256sum) = 7b43aed7224d5deec285e0ea7abf82dc486ef710812b79ebd8f04205566f2493* ]] || fail WRONG_UNIT
conf(){
 printf '# zen443\n[Service]\nExecStart=\nExecStart=%s %s:443\n' "$p" "$ip"
}
old=
if [[ -e $f ]]; then
 [[ -f $f ]] && cmp -s "$f" <(conf) || fail CONFLICT
 old=$PWD/$f
fi
check(){
 local path drops
 path=$(systemctl show -p FragmentPath --value "$1") || return 1
 drops=$(systemctl show -p DropInPaths --value "$1") || return 1
 [[ $path = "$PWD/$1" && $drops = "$2" ]]
}
restart(){
 systemctl daemon-reload && check "$s" '' && check "$u" "$1" && systemctl restart "$u"
}
check "$s" '' && check "$u" "$old" || fail CONFLICT
t=
rollback(){
 set +e
 if [[ $old && ! -e $f ]]; then
  ln -T "$t" "$f" && restart "$old" && echo RESTORED || echo CHECK_SERVICE
 elif [[ ! $old && $t -ef $f ]]; then
  rm "$f" && restart '' && echo RESTORED || echo CHECK_SERVICE
  rmdir "$d" 2>/dev/null
 fi
 rm -f "$t"
}
stage(){
 t=$(mktemp .zen443.XXXXXXXX)
 trap rollback EXIT
 trap 'exit 1' INT TERM HUP
 conf >"$t"
 chmod 644 "$t"
}
commit(){
 trap - EXIT INT TERM HUP
 if [[ $t ]]; then rm "$t"; fi
}
apply(){
 if [[ $pin = undo ]]; then
  if [[ $old ]]; then
   stage
   rm "$f"
   restart ''
   commit
   rmdir "$d" 2>/dev/null || :
  fi
  echo IRAN_443_UNDONE
  return
 fi
 probe "$ip:443"
 systemctl is-active --quiet "$s" || fail INACTIVE
 if [[ ! $old ]]; then
  stage
  mkdir -p "$d"
  ln -T "$t" "$f"
  restart "$PWD/$f"
 fi
 probe 127.0.0.1:8080
 commit
 echo IRAN_443_OK
}
apply
ZEN_IRAN_SOURCE
}
emit(){
    {
        printf "sudo bash -s -- %s %s <<'ZEN443'\n" "$outside" "$1"
        iran_source
        echo 'ZEN443'
    } >&3
}
ipv4(){
    python3 -I - "$1" <<'VALIDATE'
from ipaddress import IPv4Address
import sys
a = IPv4Address(sys.argv[1])
if a.packed[0] in (0, 127) or a.is_link_local or a.is_multicast or a.is_reserved:
    sys.exit('Use a unicast IPv4 address.')
print(a)
VALIDATE
}
case ${1:-} in
    --undo-command) [[ $# = 2 ]] || usage; outside=$(ipv4 "$2"); emit undo; exit ;;
    --remove) [[ $# = 1 ]] || usage; action=remove ;;
    ''|-*) usage ;;
    *) [[ $# = 1 ]] || usage; action=add; outside=$(ipv4 "$1") ;;
esac
[[ $EUID = 0 && -d /run/systemd/system ]] || die 'Run with sudo on the Ubuntu exit.'
exec 9>/run/zen-upgrade.lock
flock -n 9 || die BUSY
svc=zen443.service
unit=/etc/systemd/system/$svc
dir=/opt/zen443
app=$dir/forward.py
managed=/opt/zen-upgrade/.managed
cert=/var/lib/zen-upgrade/cert.pem
unit_source(){
cat <<UNIT
# Managed by zen443 v1
[Unit]
Description=Zen additional relay-only listener
After=network.target zen-upgrade.service
[Service]
Type=exec
ExecStart=/usr/bin/python3 -I $app $1
DynamicUser=yes
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
RestrictAddressFamilies=AF_INET AF_UNIX
LimitNOFILE=8192
Restart=on-failure
RestartSec=5
[Install]
WantedBy=multi-user.target
UNIT
}
fp(){
    openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 | tr -d :
}
matches(){
    local got
    got=$(set +o pipefail; timeout 5 openssl s_client -connect "127.0.0.1:$1" -noservername -alpn http/1.1 </dev/null 2>/dev/null | fp) || return 1
    [[ $got = "$pin" ]]
}
ready(){
    systemctl is-active --quiet "$svc" && matches 443
}
fragment=$(systemctl show -p FragmentPath --value "$svc" 2>/dev/null || :)
drops=$(systemctl show -p DropInPaths --value "$svc" 2>/dev/null || :)
[[ -z $drops && ( -z $fragment || $fragment = "$unit" ) && ! -L $dir && ! -L $unit && ! -e $unit.d && ! -L $unit.d ]] || die CONFLICT
existing=
if [[ -e $unit || -e $dir ]]; then
    [[ -d $dir && -f $app && ! -L $app && -f $unit && $(stat -c %u:%a "$dir") = 0:755 &&
       $(stat -c %u:%a "$unit") = 0:644 && $(stat -c %u:%a "$app") = 0:644 ]] || die CONFLICT
    existing=$(sed -nE 's/^ExecStart=.* ([0-9.]+)$/\1/p' "$unit")
    [[ -n $existing ]] && cmp -s "$unit" <(unit_source "$existing") && cmp -s "$app" <(proxy_source) || die CONFLICT
else
    [[ -z $fragment ]] && ! systemctl is-active --quiet "$svc" || die CONFLICT
fi
if [[ $action = remove ]]; then
    if [[ $existing ]]; then
        systemctl disable --now "$svc"
        rm -- "$unit" "$app"
        rmdir "$dir" || echo 'Directory not empty. Extra files retained.'
        systemctl daemon-reload
    fi
    echo EXIT_443_REMOVED
    exit 0
fi
[[ -f $managed && ! -L $managed && $(head -n1 "$managed") = '# Managed by zen-upgrade v1' &&
   -f $cert && ! -L $cert ]] && systemctl is-active --quiet zen-upgrade || die CHECK_ZEN_EXIT
relay=$(ipv4 "$(sed -n 3p "$managed")")
[[ -z $existing || $existing = "$relay" ]] || die RELAY_MISMATCH
ip -4 -o addr show | awk -v a="$outside" '{split($4,f,"/"); if(f[1]==a) found=1} END{exit !found}' || die WRONG_EXIT_IP
pin=$(fp < "$cert")
[[ $pin =~ ^[A-F0-9]{64}$ ]] && matches 8443 || die CHECK_TLS_8443
if [[ ! $existing ]]; then
    ports=$(ss -H -ltn 'sport = :443') || die CHECK_PORT
    [[ -z $ports ]] || die 'PORT_BUSY 443. No service stopped.'
    work=$(mktemp -d /etc/systemd/system/.zen443.XXXXXXXX)
    made=
    rollback(){
        rc=$?
        set +e
        if [[ "$unit" -ef "$work/unit" ]]; then
            systemctl disable --now "$svc"
            rm -f "$unit"
            systemctl daemon-reload
        fi
        if [[ $made ]]; then
            rm -f "$app"
            rmdir "$dir"
        fi
        rm -rf -- "$work"
        exit "$rc"
    }
    trap rollback EXIT
    trap 'exit 130' INT HUP TERM
    unit_source "$relay" >"$work/unit"
    proxy_source >"$work/app"
    mkdir -m 755 "$dir"
    made=yes
    install -m 644 "$work/app" "$app"
    ln -T "$work/unit" "$unit"
    systemctl daemon-reload
    systemctl enable --now "$svc"
    for attempt in {1..15}; do
        if ready; then break; fi
        sleep 0.3
    done
    ready || die CHECK_TLS_443
    trap - EXIT INT HUP TERM
    rm -rf -- "$work"
else
    ready || die 'CHECK_TLS_443. Inspect systemctl status zen443.service'
fi
echo "EXIT_443_READY  source=$relay/32  PIN=$pin"
echo "Allow TCP 443 from that relay in the provider firewall. No firewall rules were edited."
echo "On the Iran relay, paste from sudo through the last ZEN443 (inclusive)."
emit "$pin"
