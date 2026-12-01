#!/bin/bash
# Twitch quality sweep: is Twitch recognized as `twitch` only above some
# bitrate? (In a 60-min soak, Twitch at 720p / 3.6 Mbit/s read as youtube_tcp
# in every window, while at 1080p / ~9 Mbit/s it is `twitch`.) One channel,
# forced to each quality in turn (--twitch-quality sets the player's
# remembered choice), 5 minutes each, unshaped dry runs. Run on the Linux box
# from the repo root, inside tmux, while the channel is live:
#
#   bash src/live_capture/run_twitch_quality.sh            # hasanabi
#   bash src/live_capture/run_twitch_quality.sh kaicenat   # another channel
#
# Output also goes to live_runs/twitch_quality.log. A rendition the channel
# doesn't offer falls back to auto: check each run's resolution.
cd "$(dirname "$0")/../.." || exit 1
source .venv/bin/activate
export PYTHONUNBUFFERED=1
CHANNEL=${1:-hasanabi}

gro=$(ssh root@192.168.1.1 'ethtool -k eth1 | grep generic-receive; ethtool -k lan2 | grep generic-receive')
echo "$gro"
if echo "$gro" | grep -q ": on"; then
  echo "GRO is ON at the router -- turn it off first:"
  echo "  ssh root@192.168.1.1 'ethtool -K eth1 gro off; ethtool -K lan2 gro off'"
  exit 1
fi
ssh root@192.168.1.1 'sh /root/csc5991/qos.sh down' > /dev/null

{
for q in 160p30 360p30 480p30 720p30 720p60 chunked; do
  echo "===== twitch.tv/$CHANNEL at $q ($(date +%H:%M)) ====="
  python src/live_capture/stream_and_check.py --service twitch --url "https://www.twitch.tv/$CHANNEL" \
    --twitch-quality $q --minutes 5 --router root@192.168.1.1 --model model/final_shape_streaming.json
done
echo "===== ALL DONE ($(date +%H:%M)) ====="
} 2>&1 | tee live_runs/twitch_quality.log
