#!/bin/bash
# Window-size experiment, live: the 28-feature model trained on 10, 8, 4, 2 and
# 1-second windows (each capped at the 10 s model's 1,605 trees so it fits in
# the router's memory), run with a matching live-router -window-seconds. For
# each window length: a Vimeo run (TCP video the model reads as youtube_tcp)
# and a Twitch run, 5 minutes each, unshaped, priority as a dry run. What it
# measures: accuracy, the video connection's own label, how fast priority is
# granted (5 of 8 windows, so ~5 window lengths), and router CPU and memory.
#
# The models must be on the router as model/final_shape_streaming_<N>s.json
# (deploy_router.sh with MODEL_NAME); 10 s uses model/final_shape_streaming.json.
# Run on the Linux box from the repo root, in tmux, while the Twitch channel is live:
#   TWITCH_CHANNEL=hasanabi bash src/live_capture/run_window_size.sh
cd "$(dirname "$0")/../.." || exit 1
source .venv/bin/activate
export PYTHONUNBUFFERED=1
ROUTER=root@192.168.1.1
WINDOWS=${WINDOWS:-"10 8 4 2 1"}
MINUTES=${MINUTES:-5}
TWITCH_CHANNEL=${TWITCH_CHANNEL:-hasanabi}
VIMEO=https://player.vimeo.com/video/1084537?autoplay=1\&muted=1

gro=$(ssh $ROUTER 'ethtool -k eth1 | grep generic-receive; ethtool -k lan2 | grep generic-receive')
echo "$gro"
if echo "$gro" | grep -q ": on"; then
  echo "GRO is ON at the router -- turn it off first:"
  echo "  ssh $ROUTER 'ethtool -K eth1 gro off; ethtool -K lan2 gro off'"
  exit 1
fi
ssh $ROUTER 'sh /root/csc5991/qos.sh down' > /dev/null

{
for w in $WINDOWS; do
  model=model/final_shape_streaming_${w}s.json
  [ "$w" = 10 ] && model=model/final_shape_streaming.json
  echo "===== ${w} s windows, vimeo ($(date +%H:%M)) ====="
  python src/live_capture/stream_and_check.py --service other --url "$VIMEO" --window-seconds "$w" \
    --minutes "$MINUTES" --router $ROUTER --model "$model"
  echo "===== ${w} s windows, twitch/$TWITCH_CHANNEL ($(date +%H:%M)) ====="
  python src/live_capture/stream_and_check.py --service twitch --url "https://www.twitch.tv/$TWITCH_CHANNEL" \
    --window-seconds "$w" --minutes "$MINUTES" --router $ROUTER --model "$model"
done
echo "===== ALL DONE ($(date +%H:%M)) ====="
} 2>&1 | tee live_runs/window_size.log
