#!/bin/bash
# Experiment 2 (non-video traffic): a video call. Calls are steady, two-way
# UDP, much like QUIC video; does the classifier mistake one for video, and
# does it get priority? Two headless browsers with Chromium's fake camera and
# microphone join the same Jitsi room on a public server, with peer-to-peer
# off so the media goes through the server and crosses the router (two
# browsers on one machine would otherwise talk to each other directly).
#
#   a call alone on each of HOSTS (5 min each), then a call + Twitch side by
#   side on the first host (6 min): the video should be tagged, the call not.
# jitsi.riot.im works headless; meet.ffmuc.net never started its video there
# (2026-12-17), so it is no longer the default.
#
# Unshaped, priority as a dry run. Run on the Linux box from the repo root, in tmux:
#   bash src/live_capture/run_video_call.sh
cd "$(dirname "$0")/../.." || exit 1
source .venv/bin/activate
export PYTHONUNBUFFERED=1
ROUTER=root@192.168.1.1
MODEL=${MODEL:-model/final_shape_streaming.json}
# URL-fragment settings Jitsi reads at load: no pre-join screen, no peer-to-peer.
CFG='config.prejoinConfig.enabled=false&config.p2p.enabled=false&config.startWithVideoMuted=false&config.startWithAudioMuted=false'
room() { echo "https://$1/csc5991-call-$2#$CFG&userInfo.displayName=%22$3%22"; }

pick_channel() {
  for ch in ${TWITCH_CHANNEL:-} summit1g xqc zackrawrr tfue hasanabi kaicenat jynxzi; do
    curl -s --max-time 15 -A "Mozilla/5.0" "https://www.twitch.tv/$ch" | grep -q '"isLiveBroadcast":true' && { echo "$ch"; return; }
  done
}

gro=$(ssh $ROUTER 'ethtool -k eth1 | grep generic-receive; ethtool -k lan2 | grep generic-receive')
echo "$gro"
if echo "$gro" | grep -q ": on"; then
  echo "GRO is ON at the router -- turn it off first:"
  echo "  ssh $ROUTER 'ethtool -K eth1 gro off; ethtool -K lan2 gro off'"
  exit 1
fi
ssh $ROUTER 'sh /root/csc5991/qos.sh down; sh /root/csc5991/netem.sh down' > /dev/null 2>&1

{
HOSTS=${HOSTS:-"jitsi.riot.im"}
CALL_HOST=${HOSTS%% *}
for host in $HOSTS; do
  id=$(date +%s)
  echo "===== video call alone on $host ($(date +%H:%M)) ====="
  python src/live_capture/stream_and_check.py --service other --fake-media --minutes 5 --router $ROUTER --model $MODEL \
    --url "$(room $host $id a)" --second-url "$(room $host $id b)"
done
ch=$(pick_channel)
if [ -n "$ch" ]; then
  id=$(date +%s)
  echo "===== video call ($CALL_HOST) + twitch/$ch ($(date +%H:%M)) ====="
  python src/live_capture/stream_and_check.py --service twitch --url "https://www.twitch.tv/$ch" --fake-media --minutes 6 \
    --router $ROUTER --model $MODEL --second-url "$(room $CALL_HOST $id a)" --third-url "$(room $CALL_HOST $id b)"
else
  echo "no Twitch channel live; skipping call + Twitch"
fi
echo "===== ALL DONE ($(date +%H:%M)) ====="
} 2>&1 | tee live_runs/video_call.log
