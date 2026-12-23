#!/bin/bash
# Overnight: Twitch experiments 1-3 with the Group B model (final_shape_streaming_delivery).
cd ~/CSC-5991
M=model/final_shape_streaming_delivery.json
pick() { for ch in summit1g xqc zackrawrr tfue hasanabi kaicenat jynxzi; do curl -s --max-time 15 -A Mozilla/5.0 https://www.twitch.tv/$ch | grep -q "\"isLiveBroadcast\":true" && { echo $ch; return; }; done; }
echo "===== B chain start $(date +%H:%M)"
MODEL=$M LOG=load_sweep_twitch_B bash src/live_capture/run_load_sweep.sh
ch=$(pick); echo "===== exp2 channel $ch $(date +%H:%M)"
[ -n "$ch" ] && MODEL=$M SERVICE=twitch VIDEO_URL=https://www.twitch.tv/$ch LOG=rate_limited_twitch_B bash src/live_capture/run_rate_limited_downloads.sh
MODEL=$M HOSTS=jitsi.riot.im bash src/live_capture/run_video_call.sh && cp live_runs/video_call.log live_runs/video_call_twitch_B.log
ch=$(pick); echo "===== exp3 channel $ch $(date +%H:%M)"
[ -n "$ch" ] && MODEL=$M SERVICE=twitch VIDEO_URL=https://www.twitch.tv/$ch LOG=network_impairment_twitch_B bash src/live_capture/run_network_impairment.sh
echo "===== B CHAIN DONE $(date +%H:%M)"
