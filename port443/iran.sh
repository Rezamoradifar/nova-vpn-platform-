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
