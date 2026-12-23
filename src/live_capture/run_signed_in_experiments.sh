#!/bin/bash
# Experiments 1-3 for the signed-in services, in a real Google Chrome that the
# professor opens and signs in to with src/live_capture/signed_in_chrome.sh
# (run in the Linux box's desktop session). This runner (the student's account,
# which has the repo and the router key) waits for that Chrome to be ready, then
# drives it over remote debugging (stream_and_check.py --attach), exactly like
# the Twitch runs:
#   Experiment 1  run_load_sweep.sh              0 -> 512 downloads, priority off/on
#   Experiment 2  run_rate_limited_downloads.sh  video + 3 downloads at 4 and 8 Mbit/s
#   Experiment 3  run_network_impairment.sh      7 delay/loss conditions
# for each of SERVICES (default: netflix amazon youtube youtube_tcp). For YouTube
# over TCP, QUIC is blocked at the router (nftables drops forwarded UDP 443, so
# Chrome falls back to TCP on its own, as on a network that blocks QUIC); the
# rule is removed afterwards. (Restarting the professor's Chrome with QUIC off
# doesn't work across users: /tmp refuses writes to another user's file.) Before the long
# runs, each service gets a 2-minute check that it plays; a service that fails is
# skipped. Roughly 3.3 h per service. Then experiment 4 (OPEN_WORLD=1): one
# 10-minute run of each unseen free video service that plays (~2 h).
#
# Run on the Linux box from the repo root, in tmux, before or after the
# professor starts Chrome:
#   bash src/live_capture/run_signed_in_experiments.sh
# (NETFLIX_URL / AMAZON_URL / YOUTUBE_URL override the titles.)
# Output: live_runs/{load_sweep,rate_limited_downloads,network_impairment}_<service>.log and the usual eval_* files.
cd "$(dirname "$0")/../.." || exit 1
source .venv/bin/activate
export PYTHONUNBUFFERED=1
CTRL=/tmp/csc5991-chrome
ATTACH=127.0.0.1:9222
# 2026-12-18: netflix and youtube (QUIC) are done; the rerun covers Prime Video
# (the first link was a non-US version) and YouTube over TCP (the QUIC block had
# failed), then experiment 4.
# Prime Video refuses automated playback (2026-12-22: stalled in every run), so it is dropped.
# 2026-12-23: rerun of experiments 1-4 with the Group B model (delivery-pattern features).
SERVICES=${SERVICES:-"netflix youtube youtube_tcp"}
MODEL=${MODEL:-model/final_shape_streaming_delivery_capped.json}
export MODEL   # read by run_load_sweep.sh, run_rate_limited_downloads.sh, run_network_impairment.sh
# Header-only packet recording (stream_and_check.py --record-pcap) on every run
# except the load sweep (512 downloads would be gigabytes of headers).
RECORD=${RECORD:---record-pcap}
OPEN_WORLD=${OPEN_WORLD:-1}   # experiment 4: unseen free video services (0 = skip)
# Long titles, so a run never reaches the end of the video.
# Defaults: originals (always in the US catalog). The Irishman, 3 h 29 min; The Tomorrow War, 2 h 18 min.
NETFLIX_URL=${NETFLIX_URL:-https://www.netflix.com/watch/80175798}
# The Tomorrow War has several regional versions; the first one that plays here is used.
AMAZON_URLS=${AMAZON_URLS:-"https://www.amazon.com/gp/video/detail/0QC50DOPWIGFR8W31ALL8047FK https://www.primevideo.com/detail/0QC50DOPWIGFR8W31ALL8047FK https://www.primevideo.com/dp/amzn1.dv.gti.bdce5aa5-a3a5-498c-84d5-c70d6579f748 https://www.amazon.com/gp/video/detail/0L8V88NU7CFYRKM857QDN2O5B4 https://www.amazon.com/gp/video/detail/0LDJ88I10ZI2Y3RR0BED2V6YQ5"}
YOUTUBE_URL=${YOUTUBE_URL:-https://www.youtube.com/watch?v=0xhzwDXfLds}
ROUTER=root@192.168.1.1

status() { echo "$(date +%H:%M) $*"; echo "$(date +%H:%M) runner: $*" >> "$CTRL/status" 2>/dev/null; }

quic_block() {   # on | off: drop forwarded UDP 443 at the router (test runs only)
  # (The chain must not be called "fwd": that is an nftables keyword, and on
  # 2026-12-18 the rules silently failed, so the "TCP" runs were QUIC.)
  if [ "$1" = on ]; then
    ssh $ROUTER 'nft add table inet csc5991_noquic; nft add chain inet csc5991_noquic block_quic "{ type filter hook forward priority -10; }"; nft add rule inet csc5991_noquic block_quic udp dport 443 drop; nft add rule inet csc5991_noquic block_quic udp sport 443 drop'
    ssh $ROUTER 'nft list chain inet csc5991_noquic block_quic' | grep -q "udp sport 443 drop"
  else
    ssh $ROUTER 'nft delete table inet csc5991_noquic 2>/dev/null; true'
  fi
}
trap 'quic_block off' EXIT
quic_block off

echo "waiting for the signed-in Chrome (signed_in_chrome.sh) ..."
until [ -f "$CTRL/ready" ] && curl -s "http://$ATTACH/json/version" > /dev/null; do sleep 10; done
touch "$CTRL/status" 2>/dev/null
status "Chrome is ready: $(curl -s "http://$ATTACH/json/version" | grep -o '"Browser": *"[^"]*"')"

for svc in $SERVICES; do
  case $svc in
    netflix)     service=netflix; url=$NETFLIX_URL; mode=quic;   extra="" ;;
    amazon)      service=amazon;  url=$AMAZON_URLS; mode=quic;   extra="" ;;
    youtube)     service=youtube; url=$YOUTUBE_URL; mode=quic;   extra="" ;;
    youtube_tcp) service=youtube; url=$YOUTUBE_URL; mode=noquic; extra="--disable-quic" ;;
    *) status "unknown service $svc, skipped"; continue ;;
  esac
  if [ -z "$url" ]; then status "$svc: no URL given (set ${svc^^}_URL), skipped"; continue; fi
  if [ "$mode" = noquic ]; then
    if ! quic_block on; then status "$svc: couldn't block QUIC at the router, skipped"; quic_block off; continue; fi
  else
    quic_block off
  fi
  args="--attach $ATTACH $extra"

  played=
  for candidate in $url; do   # several candidates only for amazon
    status "$svc: checking that it plays (2 min): $candidate"
    python src/live_capture/stream_and_check.py --service $service --url "$candidate" $args $RECORD --minutes 2 \
      --router $ROUTER --model "$MODEL" > "live_runs/check_$svc.log" 2>&1
    if grep -q "^playing at" "live_runs/check_$svc.log"; then played=$candidate; break; fi
  done
  if [ -z "$played" ]; then status "$svc: did not play (see live_runs/check_$svc.log), skipped"; continue; fi
  url=$played
  if [ "$mode" = noquic ]; then   # make sure the video really came over TCP
    flows=$(ls -t live_runs/eval_youtube_tcp_*_flows.csv | head -1)
    udp=$(awk -F, 'NR==1{for(i=1;i<=NF;i++){if($i=="protocol")p=i; if($i=="bytes")b=i}} NR>1 && $b>=300000 && $p=="udp"{n++} END{print n+0}' "$flows")
    if [ "$udp" -gt 0 ]; then status "$svc: video still came over QUIC ($udp busy UDP windows), skipped"; continue; fi
  fi

  status "$svc: experiment 1 (load sweep, ~2.3 h)"
  SERVICE=$service VIDEO_URL=$url EVAL_ARGS="$args" LOG=load_sweep_$svc bash src/live_capture/run_load_sweep.sh
  status "$svc: experiment 2 (rate-limited downloads, ~15 min)"
  SERVICE=$service VIDEO_URL=$url EVAL_ARGS="$args $RECORD" RATES="" LOG=rate_limited_downloads_$svc \
    bash src/live_capture/run_rate_limited_downloads.sh
  status "$svc: experiment 3 (delay and loss, ~45 min)"
  SERVICE=$service VIDEO_URL=$url EVAL_ARGS="$args $RECORD" LOG=network_impairment_$svc bash src/live_capture/run_network_impairment.sh
  status "$svc: done"
done

quic_block off

# ---------------------------------------------------------------- experiment 4
# Video services the model was never trained on. For each: the first candidate
# that plays within a 1-minute check gets one 10-minute run (no other load,
# priority as a dry run). live_runs/open_world_runs.txt maps each run's tag to
# its service.
dailymotion_urls() {   # popular long Dailymotion news videos, family filter on (the run shows on the professor's screen)
  curl -s --max-time 15 "https://api.dailymotion.com/videos?channel=news&family_filter=true&sort=visited&limit=5&longer_than=15&fields=id" \
    | grep -o '"id":"[a-z0-9]*"' | cut -d'"' -f4 | sed 's|^|https://www.dailymotion.com/video/|' | tr '\n' ' '
}
if [ "$OPEN_WORLD" = 1 ]; then
  ssh $ROUTER 'sh /root/csc5991/qos.sh down; sh /root/csc5991/netem.sh down' > /dev/null 2>&1
  OPEN_LIST=(
    "pluto_tv|https://pluto.tv/us/live-tv"
    "tubi|https://tubitv.com/live"
    "plex|https://watch.plex.tv/live-tv"
    "roku_channel|https://therokuchannel.roku.com/live-tv"
    "cbs_news|https://www.cbsnews.com/live/"
    "abc_news|https://abcnews.go.com/Live"
    "nbc_news|https://www.nbcnews.com/now"
    "dailymotion|$(dailymotion_urls)"
    "kick|https://kick.com/xqc https://kick.com/hikaru"   # gaming and chess only
    "vimeo|https://player.vimeo.com/video/1084537?autoplay=1&muted=1"
    "internet_archive|https://archive.org/details/BigBuckBunny_124"
  )
  for entry in "${OPEN_LIST[@]}"; do
    name=${entry%%|*}; played=
    for candidate in ${entry#*|}; do
      status "experiment 4: $name: checking $candidate"
      python src/live_capture/stream_and_check.py --service other --url "$candidate" --attach $ATTACH --minutes 1 \
        --router $ROUTER --model "$MODEL" > "live_runs/check_open_$name.log" 2>&1
      if grep -q "^playing at" "live_runs/check_open_$name.log"; then played=$candidate; break; fi
    done
    if [ -z "$played" ]; then status "experiment 4: $name: did not play, skipped"; continue; fi
    status "experiment 4: $name: 10-minute run"
    python src/live_capture/stream_and_check.py --service other --url "$played" --attach $ATTACH $RECORD --minutes 10 \
      --router $ROUTER --model "$MODEL" 2>&1 | tee -a live_runs/open_world_signed_in.log
    tag=$(ls -t live_runs/eval_other_*_stats.csv | head -1 | sed 's|.*/eval_||; s|_stats.csv||')
    echo "$tag $name $played" >> live_runs/open_world_runs.txt
  done
fi

ssh $ROUTER 'sh /root/csc5991/qos.sh down; sh /root/csc5991/netem.sh down' > /dev/null 2>&1
status "all services finished"
touch "$CTRL/done"
echo "===== ALL DONE ($(date +%H:%M)) ====="
