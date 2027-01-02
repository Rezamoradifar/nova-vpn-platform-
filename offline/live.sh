#!/usr/bin/env bash
# From offline/ on a fresh disposable Ubuntu runner, with the installer present.
set -euo pipefail
umask 077
trap 'echo "Test failed at line $LINENO" >&2' ERR
if [[ $EUID != 0 || $# != 1 || ${1:-} != --disposable-vm ]]; then
    echo "Only in a disposable VM: sudo bash live.sh --disposable-vm" >&2
    exit 2
fi
[[ -f ./ZenRelay.sh && -d /run/systemd/system ]]
for file in /opt/zen-relay /opt/zen-relay-offline /etc/systemd/system/zen-relay.service /run/netns/zen-test; do
    [[ ! -e $file && ! -L $file ]] || { echo "Existing $file, stopping." >&2; exit 1; }
done
for dev in zen-link zen-client; do
    if ip link show "$dev" >/dev/null 2>&1; then exit 1; fi
done
listeners=$(ss -H -lun 'sport = :51820')
[[ -z $listeners ]]
if ! command -v wg >/dev/null; then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends wireguard-tools
fi
tmp=$(mktemp -d)
if [[ ! -d /etc/wireguard ]]; then mkdir -m 700 /etc/wireguard; fi
exit_file=$(mktemp /etc/wireguard/zen-exit-XXXXXXXX.key)
client_file=$(mktemp /etc/wireguard/zen-client-XXXXXXXX.key)
relay=0
cleanup() {
    ip link del zen-client 2>/dev/null || true
    if (( relay )); then bash "$tmp/lab.sh" --remove >/dev/null 2>&1 || true; fi
    ip link del zen-link 2>/dev/null || true
    ip netns del zen-test 2>/dev/null || true
    rm -f -- "$exit_file" "$client_file"
    rm -rf -- "$tmp"
}
trap cleanup EXIT
# Allow the benchmark subnet only in this test copy.
sed 's/b != 18 \&\& b != 19/b != 254 \&\& b != 255/' ZenRelay.sh > "$tmp/lab.sh"
grep -Fq 'b != 254 && b != 255' "$tmp/lab.sh"
wg genkey > "$exit_file"
wg genkey > "$client_file"
exit_pub=$(wg pubkey < "$exit_file")
client_pub=$(wg pubkey < "$client_file")

# Exit has no default route. The client can only send to the lab tunnel IP.
echo "Creating isolated lab interfaces..."
ip netns add zen-test
ip link add zen-link type veth peer name zen-uplink netns zen-test
ip addr add 198.18.11.1/30 dev zen-link
ip link set zen-link up
ip -n zen-test link set lo up
ip -n zen-test addr add 198.18.11.2/30 dev zen-uplink
ip -n zen-test link set zen-uplink up
ip route get 198.18.11.2 | grep -q 'dev zen-link '
ip -n zen-test link add zen-exit type wireguard
ip netns exec zen-test wg set zen-exit listen-port 51820 private-key "$exit_file" \
    peer "$client_pub" allowed-ips 10.243.99.2/32
ip -n zen-test addr add 10.243.99.1/32 dev zen-exit
ip -n zen-test link set zen-exit up
ip -n zen-test route add 10.243.99.2/32 dev zen-exit

echo "Installing the offline relay..."
relay=1
bash "$tmp/lab.sh" 198.18.11.2
bash "$tmp/lab.sh" --status
ip link add zen-client type wireguard
wg set zen-client private-key "$client_file" peer "$exit_pub" \
    endpoint 127.0.0.1:51820 allowed-ips 10.243.99.1/32 persistent-keepalive 2
ip addr add 10.243.99.2/32 dev zen-client
ip link set zen-client up
ip route add 10.243.99.1/32 dev zen-client
ping -I zen-client -c 4 -W 3 10.243.99.1
wg show zen-client latest-handshakes | awk '$2>0 {ok=1} END{exit !ok}'
ip netns exec zen-test wg show zen-exit latest-handshakes | awk '$2>0 {ok=1} END{exit !ok}'
ip netns exec zen-test wg show zen-exit endpoints | awk '$2~/^198[.]18[.]11[.]1:/ {ok=1} END{exit !ok}'
ip link del zen-client
bash "$tmp/lab.sh" --remove
relay=0
listeners=$(ss -H -lun 'sport = :51820')
[[ -z $listeners ]]
echo 'PASS: offline relay installation, real WireGuard handshake and ping in a local lab, and removal.'
