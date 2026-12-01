#!/bin/bash
# Redo the TCP-heavy runs that GRO spoiled (it was back on after the router
# rebooted ~2026-11-26; merged TCP packets made every TCP label and the
# line-rate CPU/drop numbers wrong). Run on the Linux box from the repo root,
# inside tmux:
#
#   bash src/live_capture/run_gro_redo.sh            # stress (0/8/16 downloads) + 60-min soak
#   bash src/live_capture/run_gro_redo.sh stress     # just the stress steps (~16 min)
#   bash src/live_capture/run_gro_redo.sh soak       # just the soak (~65 min)
#
# Output also goes to live_runs/gro_redo.log.
cd "$(dirname "$0")/../.." || exit 1
source .venv/bin/activate
export PYTHONUNBUFFERED=1
WHAT=${1:-all}

# Refuse to run with GRO on: the results would be wrong again.
gro=$(ssh root@192.168.1.1 'ethtool -k eth1 | grep generic-receive; ethtool -k lan2 | grep generic-receive')
echo "$gro"
if echo "$gro" | grep -q ": on"; then
  echo "GRO is ON at the router -- turn it off first:"
  echo "  ssh root@192.168.1.1 'ethtool -K eth1 gro off; ethtool -K lan2 gro off'"
  exit 1
fi
ssh root@192.168.1.1 'sh /root/csc5991/qos.sh down' > /dev/null

YT='--service youtube --url https://www.youtube.com/watch?v=0xhzwDXfLds --router root@192.168.1.1 --model model/final_shape_streaming.json'
{
if [ "$WHAT" = all ] || [ "$WHAT" = stress ]; then
  for d in 0 8 16; do
    echo "===== stress: downloads=$d ($(date +%H:%M)) ====="
    python src/live_capture/stream_and_check.py $YT --minutes 5 --competing-downloads $d
  done
fi
if [ "$WHAT" = all ] || [ "$WHAT" = soak ]; then
  echo "===== soak: YouTube QUIC + YouTube TCP + Twitch + 8 light loops, 60 min ($(date +%H:%M)) ====="
  python src/live_capture/stream_and_check.py $YT --minutes 60 \
    --second-url 'https://www.youtube.com/watch?v=aqz-KE-bpKQ' --second-disable-quic \
    --third-url 'https://www.twitch.tv/hasanabi' --light-traffic 8
fi
echo "===== ALL DONE ($(date +%H:%M)) ====="
} 2>&1 | tee live_runs/gro_redo.log
