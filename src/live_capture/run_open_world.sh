#!/bin/bash
# Open-world test: video services the model was never trained on. The model is
# closed-world (it always names one of its five services), so there is no
# right label here; what matters is which label each video connection gets,
# how confidently, and whether the priority rule tags it.
#
# Services that played in the eval harness's headless Chromium on 2026-12-16:
#   vimeo     Big Buck Bunny on Vimeo's player (10 min, 720p, adaptive streaming)
#   peertube  a 45-minute talk on framatube.org (PeerTube, self-hosted, 1080p)
# (YouTube embeds, Dailymotion, the Internet Archive and Kick did not start.)
#
# Run on the Linux box from the repo root, in tmux:
#   bash src/live_capture/run_open_world.sh
# Output: live_runs/open_world.log, plus eval_other_* files per run.
cd "$(dirname "$0")/../.." || exit 1
source .venv/bin/activate
export PYTHONUNBUFFERED=1
ROUTER=root@192.168.1.1
ROUNDS=${ROUNDS:-2}
MINUTES=${MINUTES:-10}
VIMEO=https://player.vimeo.com/video/1084537?autoplay=1\&muted=1
PEERTUBE=https://framatube.org/videos/embed/66fcff64-d8f9-49c1-8deb-011b115786de?autoplay=1\&muted=1

gro=$(ssh $ROUTER 'ethtool -k eth1 | grep generic-receive; ethtool -k lan2 | grep generic-receive')
echo "$gro"
if echo "$gro" | grep -q ": on"; then
  echo "GRO is ON at the router -- turn it off first:"
  echo "  ssh $ROUTER 'ethtool -K eth1 gro off; ethtool -K lan2 gro off'"
  exit 1
fi
ssh $ROUTER 'sh /root/csc5991/qos.sh down' > /dev/null

{
for round in $(seq 1 "$ROUNDS"); do
  for name in vimeo peertube; do
    url=$VIMEO; [ $name = peertube ] && url=$PEERTUBE
    echo "===== round $round/$ROUNDS: $name ($(date +%H:%M)) ====="
    python src/live_capture/stream_and_check.py --service other --url "$url" \
      --minutes "$MINUTES" --router $ROUTER --model model/final_shape_streaming.json
  done
done
echo "===== ALL DONE ($(date +%H:%M)) ====="
} 2>&1 | tee live_runs/open_world.log
