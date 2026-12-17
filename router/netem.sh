#!/bin/sh
# Network impairment for test runs only (needs kmod-netem): adds delay and/or
# packet loss to everything the router sends to the LAN client on $IFACE, i.e.
# the download direction. live-router captures on the same interface after the
# queue, so it sees the traffic as the client receives it.
#   sh netem.sh up <delay> <loss>    e.g. up 100ms 0%   or   up 0ms 2%
#   sh netem.sh down                 back to no queue (the default on lan2)
#   sh netem.sh status
# Conflicts with qos.sh (both own the root qdisc): run qos.sh down first.
IFACE=${IFACE:-lan2}
case "$1" in
    up)
        tc qdisc replace dev "$IFACE" root netem delay "${2:-0ms}" loss "${3:-0%}" limit 10000
        tc qdisc show dev "$IFACE" ;;
    down)
        tc qdisc del dev "$IFACE" root 2>/dev/null
        tc qdisc show dev "$IFACE" ;;
    status)
        tc qdisc show dev "$IFACE" ;;
    *)
        echo "usage: $0 up <delay> <loss> | down | status" >&2; exit 1 ;;
esac
