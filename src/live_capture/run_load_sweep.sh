#!/bin/bash
# Experiment: Twitch under ever more load, doubling the downloads until
# something gives. Two questions per load level:
#   - does priority work: with priority enforced vs. off, does Twitch keep its
#     throughput and 1080p while the downloads fill the link?
#   - does the router hold up: live-router CPU, memory, capture drops, tagging.
#
# Link: cake at RATE (default 500 Mbit, near the ~670 Mbit/s line rate), so the
# router does full work and the congestion happens where priority can act
# (heavy shaping distorts Twitch's label, so the load comes from downloads, not
# a low RATE). Downloads: port-8080 Ookla speed-test files, which live-router
# never tags, so the Video tier holds only the video; they start 60 s into
# playback, after Twitch has been tagged. Each level runs twice (A = no
# priority, B = enforced), alternating which goes first.
#
# Run on the Linux box from the repo root, in tmux:
#   bash src/live_capture/run_load_sweep.sh
# Override: LEVELS="0 64 256" RATE=300Mbit MINUTES=6 TWITCH_CHANNEL=xqc ...
# Another service (signed-in Chrome, see run_signed_in_experiments.sh):
#   SERVICE=netflix VIDEO_URL=https://www.netflix.com/watch/<id> EVAL_ARGS="--attach 127.0.0.1:9222" LOG=load_sweep_netflix ...
# Output: live_runs/load_sweep.log, marking counters in live_runs/load_sweep_counters.txt.
# Shaping is removed at the end, and on Ctrl+C.
cd "$(dirname "$0")/../.." || exit 1
source .venv/bin/activate
export PYTHONUNBUFFERED=1
ROUTER=root@192.168.1.1
RATE=${RATE:-500Mbit}
MINUTES=${MINUTES:-6}
LEVELS=${LEVELS:-"0 2 4 8 16 32 64 128 256 512"}
SERVICE=${SERVICE:-twitch}   # twitch picks a live channel; anything else plays VIDEO_URL
VIDEO_URL=${VIDEO_URL:-}
EVAL_ARGS=${EVAL_ARGS:-}     # e.g. --attach 127.0.0.1:9222 --disable-quic
LOG=${LOG:-load_sweep}

pick_channel() {
  for ch in ${TWITCH_CHANNEL:-} summit1g xqc zackrawrr tfue hasanabi kaicenat jynxzi; do
    curl -s --max-time 15 -A "Mozilla/5.0" "https://www.twitch.tv/$ch" | grep -q '"isLiveBroadcast":true' && { echo "$ch"; return; }
  done
}

gro=$(ssh $ROUTER 'ethtool -k eth1 | grep generic-receive; ethtool -k lan2 | grep generic-receive')
echo "$gro"
if echo "$gro" | grep -q ": on"; then
  echo "GRO is ON at the router -- turn it off first:"
  echo "  ssh $ROUTER 'ethtool -K eth1 gro off; ethtool -K lan2 gro off'"
  exit 1
fi
ssh $ROUTER 'sh /root/csc5991/netem.sh down 2>/dev/null' > /dev/null
trap "ssh $ROUTER 'sh /root/csc5991/qos.sh down' > /dev/null; echo 'shaping removed'" EXIT

# Ookla servers that served port-8080 downloads from the Linux box on 2026-12-01.
URLS="http://surfnetspeedtest.com.prod.hosts.ooklaserver.net:8080/download?size=25000000"
URLS="$URLS,http://speedtest.vastnetworks.com.prod.hosts.ooklaserver.net:8080/download?size=25000000"
URLS="$URLS,http://speedtest.sjc.sonic.net:8080/download?size=25000000"
URLS="$URLS,http://ospeed1.cruzio.com.prod.hosts.ooklaserver.net:8080/download?size=25000000"

{
i=0
for n in $LEVELS; do
  order="A B"; [ $((i % 2)) = 1 ] && order="B A"
  i=$((i + 1))
  for side in $order; do
    if [ "$SERVICE" = twitch ]; then
      ch=$(pick_channel)
      if [ -z "$ch" ]; then echo "no Twitch channel live; stopping"; break 2; fi
      url="https://www.twitch.tv/$ch"
    else
      url=$VIDEO_URL; ch=$SERVICE
    fi
    ssh $ROUTER "RATE=$RATE sh /root/csc5991/qos.sh up" > /dev/null   # also resets the marking counter
    echo "===== $n downloads, $side ($([ $side = B ] && echo 'priority ENFORCED' || echo 'no priority')), $RATE, $SERVICE ${url##*/} ($(date +%H:%M)) ====="
    extra=()
    [ $side = B ] && extra+=(--enforce)
    [ "$n" -gt 0 ] && extra+=(--competing-downloads "$n" --competing-after 60 --competing-url "$URLS")
    # shellcheck disable=SC2086
    python src/live_capture/stream_and_check.py --service "$SERVICE" --url "$url" $EVAL_ARGS \
      --minutes "$MINUTES" --router $ROUTER --model "${MODEL:-model/final_shape_streaming.json}" "${extra[@]}"
    if [ $side = B ]; then
      echo "$(date +%H:%M) $n downloads: $(ssh $ROUTER 'nft list chain inet csc5991 forward_mark' | grep -o 'counter.*')" \
        | tee -a "live_runs/${LOG}_counters.txt"
    fi
    if ! ssh $ROUTER 'true'; then echo "router unreachable after $n downloads; stopping"; break 2; fi
  done
done
echo "===== ALL DONE ($(date +%H:%M)) ====="
} 2>&1 | tee "live_runs/$LOG.log"
