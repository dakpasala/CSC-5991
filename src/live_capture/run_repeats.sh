#!/bin/bash
# Repeat the headline live-accuracy runs, so the thesis can report a mean and
# spread instead of single runs. Each round plays, 10 minutes each:
#   youtube_quic  a YouTube video over QUIC (Sintel by default, YT_VIDEO to change)
#   youtube_tcp   the same video with --disable-quic
#   twitch        a live Twitch channel (quality on auto)
# Rounds are interleaved (quic, tcp, twitch, quic, tcp, twitch, ...) so drift
# over the session doesn't land on one service. Unshaped, priority as a dry
# run, GRO checked first. Run on the Linux box from the repo root, in tmux:
#
#   bash src/live_capture/run_repeats.sh                       # 4 rounds, all three
#   ROUNDS=3 SERVICES="youtube_quic youtube_tcp" bash ...      # skip Twitch (e.g. overnight)
#   TWITCH_CHANNEL=tfue bash ...                               # another channel
#
# Twitch needs the channel live for every Twitch run; a run on an offline
# channel just fails (saved as _nostart) and the loop moves on.
# Output: live_runs/repeats.log, plus the usual eval_* files per run.
cd "$(dirname "$0")/../.." || exit 1
source .venv/bin/activate
export PYTHONUNBUFFERED=1
ROUTER=root@192.168.1.1
ROUNDS=${ROUNDS:-4}
SERVICES=${SERVICES:-"youtube_quic youtube_tcp twitch"}
TWITCH_CHANNEL=${TWITCH_CHANNEL:-hasanabi}
MINUTES=${MINUTES:-10}
# Sintel (14.8 min). Since mid-December 2026 YouTube stops many videos ~45 s in
# for this headless, signed-out browser ("Something went wrong", even in a fresh
# browser): the earlier 113-minute test video, Big Buck Bunny and others now do.
# Sintel, Tears of Steel (R6MlUcmOul8) and Costa Rica 4K (LXb3EKWsInQ) still
# played for 90+ s on 2026-12-16. Override with YT_VIDEO=<id>.
YT_URL=https://www.youtube.com/watch?v=${YT_VIDEO:-eRsGyueVLvQ}

gro=$(ssh $ROUTER 'ethtool -k eth1 | grep generic-receive; ethtool -k lan2 | grep generic-receive')
echo "$gro"
if echo "$gro" | grep -q ": on"; then
  echo "GRO is ON at the router -- turn it off first:"
  echo "  ssh $ROUTER 'ethtool -K eth1 gro off; ethtool -K lan2 gro off'"
  exit 1
fi
ssh $ROUTER 'sh /root/csc5991/qos.sh down' > /dev/null

COMMON="--minutes $MINUTES --router $ROUTER --model model/final_shape_streaming.json"
{
for round in $(seq 1 "$ROUNDS"); do
  for svc in $SERVICES; do
    echo "===== round $round/$ROUNDS: $svc ($(date +%H:%M)) ====="
    case $svc in
      youtube_quic) python src/live_capture/stream_and_check.py --service youtube --url "$YT_URL" $COMMON ;;
      youtube_tcp)  python src/live_capture/stream_and_check.py --service youtube --url "$YT_URL" --disable-quic $COMMON ;;
      twitch)       python src/live_capture/stream_and_check.py --service twitch --url "https://www.twitch.tv/$TWITCH_CHANNEL" $COMMON ;;
      *) echo "unknown service $svc" ;;
    esac
  done
done
echo "===== ALL DONE ($(date +%H:%M)) ====="
} 2>&1 | tee live_runs/repeats.log
