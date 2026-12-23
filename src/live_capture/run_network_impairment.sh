#!/bin/bash
# Bad network conditions: does the classifier still recognize video when the
# path adds latency or loses packets? router/netem.sh adds delay or loss to the
# download direction on lan2; each condition runs Twitch and Vimeo for 5 min
# (unshaped otherwise, priority as a dry run). Conditions: none, delay 50/100/200
# ms, loss 1/2/5 %. The netem rule is removed when the script ends, even on error.
#
# Needs kmod-netem on the router (installed 2026-12-16). Run on the Linux box from
# the repo root, in tmux, while the Twitch channel is live:
#   TWITCH_CHANNEL=summit1g bash src/live_capture/run_network_impairment.sh
cd "$(dirname "$0")/../.." || exit 1
source .venv/bin/activate
export PYTHONUNBUFFERED=1
ROUTER=root@192.168.1.1
MODEL=${MODEL:-model/final_shape_streaming.json}
MINUTES=${MINUTES:-5}
TWITCH_CHANNEL=${TWITCH_CHANNEL:-summit1g}
VIMEO=https://player.vimeo.com/video/1084537?autoplay=1\&muted=1
CONDITIONS=${CONDITIONS:-"0ms,0% 50ms,0% 100ms,0% 200ms,0% 0ms,1% 0ms,2% 0ms,5%"}
# Default: Twitch (live channel) and Vimeo. SERVICE=<name> VIDEO_URL=<url> runs only that video instead,
# e.g. with EVAL_ARGS="--attach 127.0.0.1:9222" for a signed-in service.
SERVICE=${SERVICE:-}
VIDEO_URL=${VIDEO_URL:-}
EVAL_ARGS=${EVAL_ARGS:-}
LOG=${LOG:-network_impairment}

gro=$(ssh $ROUTER 'ethtool -k eth1 | grep generic-receive; ethtool -k lan2 | grep generic-receive')
echo "$gro"
if echo "$gro" | grep -q ": on"; then
  echo "GRO is ON at the router -- turn it off first:"
  echo "  ssh $ROUTER 'ethtool -K eth1 gro off; ethtool -K lan2 gro off'"
  exit 1
fi
scp -q router/netem.sh $ROUTER:/root/csc5991/netem.sh || exit 1
ssh $ROUTER 'sh /root/csc5991/qos.sh down' > /dev/null
trap 'ssh $ROUTER "sh /root/csc5991/netem.sh down" > /dev/null; echo "netem removed"' EXIT

{
for c in $CONDITIONS; do
  delay=${c%,*}; loss=${c#*,}
  ssh $ROUTER "sh /root/csc5991/netem.sh up $delay $loss"
  if [ -n "$SERVICE" ]; then
    echo "===== delay $delay loss $loss: $SERVICE ${VIDEO_URL##*/} ($(date +%H:%M)) ====="
    # shellcheck disable=SC2086
    python src/live_capture/stream_and_check.py --service "$SERVICE" --url "$VIDEO_URL" $EVAL_ARGS --minutes "$MINUTES" \
      --router $ROUTER --model $MODEL
    continue
  fi
  echo "===== delay $delay loss $loss: twitch/$TWITCH_CHANNEL ($(date +%H:%M)) ====="
  python src/live_capture/stream_and_check.py --service twitch --url "https://www.twitch.tv/$TWITCH_CHANNEL" \
    --minutes "$MINUTES" --router $ROUTER --model $MODEL
  echo "===== delay $delay loss $loss: vimeo ($(date +%H:%M)) ====="
  python src/live_capture/stream_and_check.py --service other --url "$VIMEO" --minutes "$MINUTES" --router $ROUTER --model $MODEL
done
echo "===== ALL DONE ($(date +%H:%M)) ====="
} 2>&1 | tee "live_runs/$LOG.log"
