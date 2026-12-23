#!/bin/bash
# Live A/B of two models on Twitch: the deployed final_shape_streaming (28
# features) vs. a candidate (default: final_shape_streaming_percentiles, 46),
# each at auto quality (1080p) and at a forced low quality (480p, which the
# deployed model reads as youtube_tcp), ROUNDS rounds with alternating order.
# Unshaped, priority as a dry run. Run on the Linux box from the repo root, in tmux:
#   bash src/live_capture/run_model_compare.sh
cd "$(dirname "$0")/../.." || exit 1
source .venv/bin/activate
export PYTHONUNBUFFERED=1
ROUTER=root@192.168.1.1
BASE=${BASE:-model/final_shape_streaming.json}
CANDIDATE=${CANDIDATE:-model/final_shape_streaming_percentiles.json}
ROUNDS=${ROUNDS:-2}
MINUTES=${MINUTES:-5}
QUALITIES=${QUALITIES:-"auto 480p30"}
LOG=${LOG:-model_compare}

pick_channel() {
  for ch in ${TWITCH_CHANNEL:-} summit1g xqc zackrawrr tfue hasanabi kaicenat jynxzi; do
    curl -s --max-time 15 -A "Mozilla/5.0" "https://www.twitch.tv/$ch" | grep -q '"isLiveBroadcast":true' && { echo "$ch"; return; }
  done
}
gro=$(ssh $ROUTER 'ethtool -k eth1 | grep generic-receive; ethtool -k lan2 | grep generic-receive')
if echo "$gro" | grep -q ": on"; then echo "GRO is ON at the router; turn it off first"; exit 1; fi
ssh $ROUTER 'sh /root/csc5991/qos.sh down; sh /root/csc5991/netem.sh down' > /dev/null 2>&1

{
for round in $(seq 1 "$ROUNDS"); do
  for q in $QUALITIES; do
    models="$BASE $CANDIDATE"; [ $((round % 2)) = 0 ] && models="$CANDIDATE $BASE"
    for m in $models; do
      ch=$(pick_channel); [ -z "$ch" ] && { echo "no Twitch channel live; stopping"; break 3; }
      echo "===== round $round, quality $q, model ${m##*/}, twitch/$ch ($(date +%H:%M)) ====="
      extra=(); [ "$q" != auto ] && extra+=(--twitch-quality "$q")
      python src/live_capture/stream_and_check.py --service twitch --url "https://www.twitch.tv/$ch" \
        --minutes "$MINUTES" --router $ROUTER --model "$m" "${extra[@]}"
    done
  done
done
echo "===== ALL DONE ($(date +%H:%M)) ====="
} 2>&1 | tee "live_runs/$LOG.log"
