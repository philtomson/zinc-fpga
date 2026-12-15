#!/bin/sh
# Talk to a program on ZINC (or under ocamlrun) from this computer, in a
# private network namespace, so that no root access is needed:
#
#   test/net/ping.sh board|sim|native PROG.byte [PING ARGS... | COMMAND...]
#
# With nothing, or arguments starting with -, it pings; otherwise it runs the
# command, e.g.  curl -s http://10.0.0.2/
#
# socat gives the namespace a TAP device, 10.0.0.1/24, and carries its frames
# to the program over UDP. The program is 10.0.0.2.
set -e
root=$(cd "$(dirname "$0")/../.." && pwd)
if [ -z "$ZINC_PING_NS" ]; then
  exec env ZINC_PING_NS=1 unshare --user --map-root-user --net "$0" "$@"
fi
how=$1
prog=$2
shift 2
[ $# -gt 0 ] || set -- -c 5 -W 20
case $1 in -*) set -- ping "$@" 10.0.0.2 ;; esac
ip link set lo up
sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1
socat TUN:10.0.0.1/24,tun-name=tap0,tun-type=tap,iff-no-pi,iff-up \
  UDP-DATAGRAM:127.0.0.1:7001,bind=127.0.0.1:7000 &
socat=$!
export ZINC_NET=udp:7001:7000
log=$(mktemp)
case $how in
  board) "$root/_build/default/bin/zinc.exe" run "$prog" >"$log" 2>&1 & ;;
  sim) "$root/tools/vsim/run.sh" "$prog" >"$log" 2>&1 & ;;
  native) CAML_LD_LIBRARY_PATH=$(dirname "$prog") ocamlrun "$prog" >"$log" 2>&1 & ;;
  *) echo "usage: $0 board|sim|native PROG.byte [PING ARGS...]" >&2; exit 2 ;;
esac
program=$!
trap 'kill $program $socat 2>/dev/null; wait $program 2>/dev/null; rm -f "$log"' EXIT
# Wait for the program to say it is listening.
for _ in $(seq 600); do
  grep -q listening "$log" && break
  kill -0 $program 2>/dev/null || break
  sleep 0.5
done
"$@" || echo "$1 failed ($?)"
echo "--- the program:"
grep -v '^\[hc' "$log" | tail -n 20
