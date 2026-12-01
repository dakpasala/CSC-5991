#!/bin/bash
# Content variety: does the per-connection classifier work on YouTube in
# general, not just on the one 113-minute video every earlier test used?
# One 4-minute dry run per video (unshaped, no background traffic), each
# scored like any other run (live_runs/eval_youtube_*). Run on the Linux box
# from the repo root, inside tmux:
#
#   bash src/live_capture/run_content_variety.sh
#
# Output also goes to live_runs/content_variety.log.
#
# The live streams' video IDs change when a channel restarts its stream:
# check them first (https://www.youtube.com/@LofiGirl/live etc. redirect to
# the current one) and update them below. Use the resolved watch?v= URL, not
# the /live page -- the eval script treats a URL change as "the video moved
# on" and restarts it.
cd "$(dirname "$0")/../.." || exit 1
source .venv/bin/activate
export PYTHONUNBUFFERED=1
ssh root@192.168.1.1 'sh /root/csc5991/qos.sh down' > /dev/null

VIDEOS=(
  "aqz-KE-bpKQ  animation 60fps    Big Buck Bunny (Blender)"
  "R6MlUcmOul8  live-action VFX    Tears of Steel (Blender)"
  "Y-rmzh0PI3c  animation          Cosmos Laundromat (Blender)"
  "LXb3EKWsInQ  nature 4K60        Costa Rica in 4K"
  "dQw4w9WgXcQ  music video        Rick Astley"
  "9bZkp7q19f0  music video        PSY - Gangnam Style"
  "kJQP7kiw5Fk  music video        Despacito"
  "aircAruvnKk  lecture/graphics   3Blue1Brown - neural networks"
  "4t4AQ15yj1M  live (static)      Lofi Girl live"
  "53SxFKpbKDE  live (news)        Sky News live"
)

{
for entry in "${VIDEOS[@]}"; do
  id=${entry%% *}
  echo "===== $entry ($(date +%H:%M)) ====="
  python src/live_capture/stream_and_check.py --service youtube \
    --url "https://www.youtube.com/watch?v=$id" --minutes 4 \
    --router root@192.168.1.1 --model model/final_shape_streaming.json
done
echo "===== ALL DONE ($(date +%H:%M)) ====="
} 2>&1 | tee live_runs/content_variety.log
