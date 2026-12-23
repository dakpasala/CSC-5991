#!/bin/bash
# Downloads that look like video: HTTPS downloads held at a fixed rate
# (curl --limit-rate), the hardest non-video case for the classifier, since
# every false priority tag so far was a download running at a few Mbit/s.
#
#   Part A, no video: 3 downloads (different servers) at each rate, 1 to 32
#           Mbit/s, 5 min per rate -- which rates get tagged as video?
#   Part B, video + downloads: Twitch and Vimeo, each with 3 downloads at 4 and
#           at 8 Mbit/s starting 60 s into playback, 6 min -- does the stream
#           still get priority, and do the downloads get it too?
#
# Unshaped, priority as a dry run. Run on the Linux box from the repo root, in
# tmux, while the Twitch channel is live:
#   TWITCH_CHANNEL=summit1g bash src/live_capture/run_rate_limited_downloads.sh
cd "$(dirname "$0")/../.." || exit 1
source .venv/bin/activate
export PYTHONUNBUFFERED=1
ROUTER=root@192.168.1.1
MODEL=${MODEL:-model/final_shape_streaming.json}
TWITCH_CHANNEL=${TWITCH_CHANNEL:-summit1g}
VIMEO=https://player.vimeo.com/video/1084537?autoplay=1\&muted=1
# curl --limit-rate is in bytes/s: 125K = 1 Mbit/s
RATES=${RATES-"125K 250K 500K 1M 2M 4M"}   # RATES="" skips part A
VIDEO_RATES=${VIDEO_RATES-"500K 1M"}   # VIDEO_RATES="" skips part B
# Part B plays Twitch and Vimeo by default; SERVICE=<name> VIDEO_URL=<url> plays only that video
# (RATES="" skips part A), e.g. with EVAL_ARGS="--attach 127.0.0.1:9222" for a signed-in service.
SERVICE=${SERVICE:-}
VIDEO_URL=${VIDEO_URL:-}
EVAL_ARGS=${EVAL_ARGS:-}
LOG=${LOG:-rate_limited_downloads}

gro=$(ssh $ROUTER 'ethtool -k eth1 | grep generic-receive; ethtool -k lan2 | grep generic-receive')
echo "$gro"
if echo "$gro" | grep -q ": on"; then
  echo "GRO is ON at the router -- turn it off first:"
  echo "  ssh $ROUTER 'ethtool -K eth1 gro off; ethtool -K lan2 gro off'"
  exit 1
fi
ssh $ROUTER 'sh /root/csc5991/qos.sh down' > /dev/null

{
for rate in $RATES; do
  echo "===== part A: no video, 3 downloads at $rate/s each ($(date +%H:%M)) ====="
  python src/live_capture/stream_and_check.py --service idle --minutes 5 --router $ROUTER --model $MODEL \
    --competing-downloads 3 --download-rate "$rate" --competing-after 5
done
for rate in $VIDEO_RATES; do
  if [ -n "$SERVICE" ]; then
    echo "===== part B: $SERVICE ${VIDEO_URL##*/} + 3 downloads at $rate/s ($(date +%H:%M)) ====="
    # shellcheck disable=SC2086
    python src/live_capture/stream_and_check.py --service "$SERVICE" --url "$VIDEO_URL" $EVAL_ARGS \
      --minutes 6 --router $ROUTER --model $MODEL --competing-downloads 3 --download-rate "$rate" --competing-after 60
    continue
  fi
  echo "===== part B: twitch/$TWITCH_CHANNEL + 3 downloads at $rate/s ($(date +%H:%M)) ====="
  python src/live_capture/stream_and_check.py --service twitch --url "https://www.twitch.tv/$TWITCH_CHANNEL" \
    --minutes 6 --router $ROUTER --model $MODEL --competing-downloads 3 --download-rate "$rate" --competing-after 60
  echo "===== part B: vimeo + 3 downloads at $rate/s ($(date +%H:%M)) ====="
  python src/live_capture/stream_and_check.py --service other --url "$VIMEO" \
    --minutes 6 --router $ROUTER --model $MODEL --competing-downloads 3 --download-rate "$rate" --competing-after 60
done
echo "===== ALL DONE ($(date +%H:%M)) ====="
} 2>&1 | tee -a "live_runs/$LOG.log"
