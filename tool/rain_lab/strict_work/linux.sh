#!/usr/bin/env bash
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1
lab=$(cd "$(dirname "$0")" && pwd)
command -v wg >/dev/null || { echo 'wireguard-tools (wg) is required' >&2; exit 1; }
state=$(mktemp -d)
namespace=(--user --map-root-user)
cgroup=''
if [[ ${STRICT_WORK_MANAGED:-0} == 1 ]]; then
    [[ $(id -u) == 0 ]] || { echo 'Managed acceptance needs root in an isolated namespace' >&2; exit 1; }
    namespace=()
    cgroup="/sys/fs/cgroup/rainclash-work-lab-$$"
    mkdir -- "$cgroup"
    export STRICT_WORK_CGROUP="$cgroup"
fi
cleanup() {
    rm -rf -- "$state"
    if [[ -n "$cgroup" ]]; then rmdir -- "$cgroup"; fi
}
trap cleanup EXIT
# The namespace init owns all witnesses and their sockets, including on interruption.
unshare "${namespace[@]}" --mount --propagation private --net --pid --fork --kill-child --mount-proc \
    bash -es -- "$lab" "$state" "$@" <<'NS'
set -euo pipefail
lab=$1 state=$2
shift 2
umask 077
mount -t tmpfs -o mode=0700 tmpfs "$state"
export TMPDIR="$state/tmp"
mkdir -m 1777 "$TMPDIR"
mount -t tmpfs -o mode=0755 tmpfs /run
if [[ ${STRICT_WORK_MANAGED:-0} == 1 ]]; then mount -t tmpfs -o mode=0755 tmpfs /var/lib; fi
ip link set lo up
for spec in 'A 1' 'B 2' 'personal 3'; do
    read -r name n <<<"$spec"
    ip netns add "$name"
    ip link add "link$n" type veth peer name eth0 netns "$name"
    ip addr add "192.0.2.$((4*n+1))/30" dev "link$n"
    ip link set "link$n" up
    ip -n "$name" link set lo up
    ip -n "$name" addr add "192.0.2.$((4*n+2))/30" dev eth0
    ip -n "$name" link set eth0 up
    ip -6 addr add "2001:db8:$n::1/64" dev "link$n" nodad
    ip -n "$name" -6 addr add "2001:db8:$n::2/64" dev eth0 nodad
    ip -n "$name" -6 addr add fe80::53/64 dev eth0 nodad
    if [[ "$name" != personal ]]; then
        wg genkey > "$state/$name.client"
        wg genkey > "$state/$name.peer"
        wg pubkey < "$state/$name.peer" > "$state/$name.pub"
        ip link add "wg$name" type wireguard
        ip -n "$name" link add wg0 type wireguard
        ip netns exec "$name" wg set wg0 listen-port 51820 private-key "$state/$name.peer" \
            peer "$(wg pubkey < "$state/$name.client")" allowed-ips 198.18.0.2/32
        wg set "wg$name" private-key "$state/$name.client" \
            peer "$(cat "$state/$name.pub")" allowed-ips 198.18.0.1/32 \
            endpoint "192.0.2.$((4*n+2)):51820"
        ip -n "$name" addr add 198.18.0.1/30 dev wg0
        ip -n "$name" link set wg0 up
        ip addr add 198.18.0.2/32 dev "wg$name" noprefixroute
        ip link set "wg$name" up
    else
        ip -n personal addr add 198.18.0.1/32 dev lo
    fi
    ip netns exec "$name" python3 "$lab/probes.py" "$name" "$state" &
done
python3 "$lab/controls.py" "$state"
if (( $# )); then
    ip route del 198.18.0.1/32
    ip link set wgA down
    ip link set wgB down
    mkdir "$state/cgroup"
    mount --bind /sys/fs/cgroup "$state/cgroup"
    mount -t sysfs sysfs /sys
    mount --bind "$state/cgroup" /sys/fs/cgroup
    if [[ ${STRICT_WORK_MANAGED:-0} != 1 ]]; then
        ip tuntap add mode tun name rc-work-test
        ip address add 198.19.0.1/30 dev rc-work-test
        ip link set rc-work-test up
    fi
    STRICT_WORK_LAB="$state" "$@" </dev/null
fi
NS
