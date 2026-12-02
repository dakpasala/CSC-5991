#!/bin/bash
# Does priority give the video more bandwidth when the link is really full?
#
# Earlier attempts were spoiled two ways: the competing downloads got tagged
# too (squeezed to video-like rates they read as youtube_tcp and shared the
# Video tier), and shaping distorted Twitch's label. This design avoids both:
#   - the video is YouTube over QUIC, whose label stays youtube_quic at ~1.00
#     even under heavy shaping, so it reliably gets tagged;
#   - the load is 16 bulk downloads from Ookla speed-test servers on port
#     8080, which live-router never tags (it only considers 443/80), so the
#     Video tier holds only the video;
#   - the link is shaped to 20 Mbit: 17 flows leave ~1.2 Mbit/s each, below
#     the ~2.5 Mbit/s YouTube wants at 720p, so without priority it must give
#     ground, and with priority its packets go first.
# Two A/B pairs by default (A = no priority, B = --enforce); the second runs B
# first so drift over the session doesn't always favor one side. 12 minutes
# per run, downloads from COMPETING_AFTER seconds (default 60; the video is
# tagged at ~50 s). Override: COMPETING_AFTER=120 ORDER="B A A B" bash ...
# BEHAVIOR makes the viewer act while the link is full (skip ahead, switch
# video), forcing re-buffering under load -- where priority showed its effect.
#
# Run on the Linux box from the repo root, inside tmux:
#   bash src/live_capture/run_qos_benefit.sh
# Output: live_runs/qos_benefit.log, marking counters in
# live_runs/qos_benefit_counters.txt. Shaping is removed at the end, and on
# Ctrl+C.
cd "$(dirname "$0")/../.." || exit 1
source .venv/bin/activate
export PYTHONUNBUFFERED=1
ROUTER=root@192.168.1.1
RATE=${RATE:-20Mbit}
COMPETING_AFTER=${COMPETING_AFTER:-60}   # seconds after playback starts; 120+ keeps YouTube's startup errors out of the loaded period
ORDER=${ORDER:-"A B B A"}
BEHAVIOR=${BEHAVIOR:-}   # viewer actions on the video, e.g. "300:seek:900,480:switch:<url>" (see --behavior)
# The video: YouTube over QUIC by default. SERVICE=twitch VIDEO_URL=https://www.twitch.tv/<channel> runs a
# TCP video instead, which competes with the TCP downloads on equal terms (YouTube's QUIC re-buffers at
# 2-6 Mbit/s on its own, above its fair share, so priority showed no consistent effect for it).
# TWITCH_QUALITY (e.g. 720p30) forces a rendition; unset, the player adapts.
SERVICE=${SERVICE:-youtube}
VIDEO_URL=${VIDEO_URL:-https://www.youtube.com/watch?v=0xhzwDXfLds}
TWITCH_QUALITY=${TWITCH_QUALITY:-}

gro=$(ssh $ROUTER 'ethtool -k eth1 | grep generic-receive; ethtool -k lan2 | grep generic-receive')
echo "$gro"
if echo "$gro" | grep -q ": on"; then
  echo "GRO is ON at the router -- turn it off first:"
  echo "  ssh $ROUTER 'ethtool -K eth1 gro off; ethtool -K lan2 gro off'"
  exit 1
fi
trap "ssh $ROUTER 'sh /root/csc5991/qos.sh down' > /dev/null; echo 'shaping removed'" EXIT

# Ookla servers that served port-8080 downloads from the Linux box on 2026-12-01.
URLS="http://surfnetspeedtest.com.prod.hosts.ooklaserver.net:8080/download?size=25000000"
URLS="$URLS,http://speedtest.vastnetworks.com.prod.hosts.ooklaserver.net:8080/download?size=25000000"
URLS="$URLS,http://speedtest.sjc.sonic.net:8080/download?size=25000000"
URLS="$URLS,http://ospeed1.cruzio.com.prod.hosts.ooklaserver.net:8080/download?size=25000000"

{
for side in $ORDER; do
  ssh $ROUTER "RATE=$RATE sh /root/csc5991/qos.sh up" > /dev/null   # also resets the marking counter
  echo "===== $side ($([ $side = B ] && echo 'priority ENFORCED' || echo 'no priority')), $RATE, $SERVICE ${VIDEO_URL##*/}${TWITCH_QUALITY:+ $TWITCH_QUALITY}, 16 port-8080 downloads from ${COMPETING_AFTER}s${BEHAVIOR:+, viewer: $BEHAVIOR} ($(date +%H:%M)) ====="
  extra=()
  [ $side = B ] && extra+=(--enforce)
  [ -n "$BEHAVIOR" ] && extra+=(--behavior "$BEHAVIOR")
  [ -n "$TWITCH_QUALITY" ] && extra+=(--twitch-quality "$TWITCH_QUALITY")
  python src/live_capture/stream_and_check.py --service "$SERVICE" --url "$VIDEO_URL" \
    --minutes 12 --router $ROUTER --model model/final_shape_streaming.json \
    --competing-downloads 16 --competing-after $COMPETING_AFTER --competing-url "$URLS" "${extra[@]}"
  if [ $side = B ]; then
    echo "$(date +%H:%M) $(ssh $ROUTER 'nft list chain inet csc5991 forward_mark' | grep -o 'counter.*')" \
      | tee -a live_runs/qos_benefit_counters.txt
  fi
done
echo "===== ALL DONE ($(date +%H:%M)) ====="
} 2>&1 | tee live_runs/qos_benefit.log
