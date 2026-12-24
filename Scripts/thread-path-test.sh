#!/bin/bash
# thread-path-test.sh — run as root DURING an outage (needs `route`).
#
# Question it answers: the Mac reaches the Thread mesh through *some* border router.
# If a few devices are unreachable from the Mac but fine for Apple Home, is it the
# PATH the Mac happens to use (e.g. default route -> UniFi gateway -> one specific
# border router), or are the devices really cut off from the mesh? So: pin the
# mesh prefix to each border router that is reachable on the LAN interface, one
# after the other, and ping the unreachable devices through each.
#
#   baseline      = no specific route (traffic follows the default route)
#   fe80::...     = route pinned to that router's link-local address
#
# If devices answer through some router but not on the baseline, the path is the
# problem. If they answer through none, they are detached from the mesh itself.
#
# The route table is restored to what it was. The route keeper keeps running every
# 60 s and may touch the same route; the run is short (~1 min) to keep that rare.
#
# Usage: sudo Scripts/thread-path-test.sh <prefix> <addr> [addr...]
#   prefix e.g. fd76:311e:1024:1   (thread-outage-snapshot.sh prints the full command)
set -u
[ "$(id -u)" = 0 ] || { echo "must run as root (sudo)" >&2; exit 1; }
IFACE="${THREAD_IFACE:-en9}"
PREFIX="${1:-}"; shift || true
[ -n "$PREFIX" ] && [ "$#" -gt 0 ] || { echo "usage: sudo $0 <prefix> <addr> [addr...]" >&2; exit 1; }
# the arguments end up in route/ping commands: accept nothing but IPv6 hex + colons
echo "$PREFIX" | grep -Eq '^[0-9A-Fa-f:]{4,40}$' || { echo "bad prefix" >&2; exit 1; }
for a in "$@"; do echo "$a" | grep -Eq '^[0-9A-Fa-f:]{6,45}$' || { echo "bad address: $a" >&2; exit 1; }; done
[ "$#" -le 6 ] || { echo "at most 6 addresses" >&2; exit 1; }

OUT="/tmp/thread-path-test-$(date +%Y%m%d-%H%M%S).txt"
exec > >(tee "$OUT") 2>&1
echo "== thread-path-test $(date '+%F %T')  prefix $PREFIX::/64  via $IFACE"

# netstat folds trailing zero groups into "::" (fd2f:9328:6d3:0 -> fd2f:9328:6d3::/64);
# without that the existing route is not found and gets deleted instead of restored
NETSTAT_NET="$(echo "$PREFIX" | tr 'A-F' 'a-f' | sed -E 's/(:0+)+$//')::/64"
orig_gw=$(netstat -rn -f inet6 | awk -v p="$NETSTAT_NET" -v ifc="$IFACE" '$1 == p && $NF == ifc {print $2}' | head -1)
default_gw=$(netstat -rn -f inet6 | awk -v ifc="$IFACE" '$1 == "default" && $NF == ifc {print $2}' | head -1)
echo "existing route for the prefix: ${orig_gw:-none} | default gateway: ${default_gw:-none}"

restore() {
    route delete -inet6 "$PREFIX::/64" > /dev/null 2>&1
    [ -n "$orig_gw" ] && route add -inet6 "$PREFIX::/64" "$orig_gw" > /dev/null 2>&1
    echo "route table restored (${orig_gw:-no specific route})"
}
trap restore EXIT

# ping every target in parallel; print "ok/2 rtt" per target
probe() {
    local tmp; tmp=$(mktemp -d)
    local i=0 a
    for a in "$@"; do
        ( ping6 -c 2 -i 1 "$a" > "$tmp/$i" 2>&1 ) &
        i=$((i + 1))
    done
    wait
    i=0
    for a in "$@"; do
        local got rtt
        got=$(grep -oE '[0-9]+ packets received' "$tmp/$i" | awk '{print $1}')
        rtt=$(grep -oE 'min/avg/max[^=]*= [0-9.]+/[0-9.]+' "$tmp/$i" | awk -F'[=/ ]+' '{print $(NF)}')
        printf ' %s/2%s' "${got:-0}" "${rtt:+ ${rtt}ms}"
        i=$((i + 1))
    done
    rm -rf "$tmp"
}

echo
printf '%-44s %-19s' "path" "MAC"; for a in "$@"; do printf ' | %s' "${a##*:}"; done; echo

route delete -inet6 "$PREFIX::/64" > /dev/null 2>&1
printf '%-44s %-19s' "baseline (default route)" "-"; probe "$@"; echo

for gw in $(ndp -rn 2>/dev/null | awk -v ifc="%$IFACE" '$1 ~ ifc {print $1}'); do
    mac=$(ndp -an 2>/dev/null | awk -v g="$gw" '$1 == g {print $2}' | head -1)
    label="${gw%%\%*}"; [ "$gw" = "$default_gw" ] && label="$label (UniFi gateway)"
    route delete -inet6 "$PREFIX::/64" > /dev/null 2>&1
    route add -inet6 "$PREFIX::/64" "$gw" > /dev/null 2>&1 || { printf '%-44s %-19s route add failed\n' "$label" "${mac:--}"; continue; }
    printf '%-44s %-19s' "$label" "${mac:--}"; probe "$@"; echo
done
echo
echo "Result also saved in $OUT"
