#!/bin/bash
# Signed-in Google Chrome for the live experiments (Netflix, Prime Video,
# signed-in YouTube). Run this ONCE from a terminal in the Linux box's desktop
# session (at its screen or over remote desktop), as yourself:
#
#   bash signed_in_chrome.sh
#
# What it does:
#   1. installs Google Chrome if it is missing (asks for your sudo password);
#   2. opens Chrome with a separate test profile (not your personal one) on the
#      Netflix, Prime Video and YouTube sign-in pages;
#   3. waits while you sign in to all three, then press Enter;
#   4. tells the experiment runner (run_signed_in_experiments.sh, started
#      separately by the student) that Chrome is ready, and keeps Chrome
#      running: it restarts it with QUIC off or on when the runner asks (YouTube
#      over TCP vs. QUIC), and brings it back if it crashes. It also keeps the
#      machine from sleeping. You can lock the screen and leave.
#
# Leave this terminal open until it prints "All experiments finished" (it then
# closes the test Chrome). Ctrl+C stops it at any time.
#
# Security: while it runs, Chrome accepts remote control on 127.0.0.1:9222, so
# any user logged in to this machine could drive it, including its signed-in
# accounts. That is why it uses its own profile with only the streaming logins.
set -u
PORT=9222
PROFILE="$HOME/.config/csc5991-test-chrome"
CTRL=/tmp/csc5991-chrome         # shared with the runner (another user)
LOGIN_PAGES=(
  "https://www.netflix.com/login"
  "https://www.amazon.com/gp/video/storefront"
  "https://accounts.google.com/ServiceLogin?continue=https://www.youtube.com/"
)

if [ -z "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]; then
  echo "No desktop session found. Run this from a terminal inside the Linux box's desktop" >&2
  echo "(at its screen or over remote desktop), not over plain ssh." >&2
  exit 1
fi

# 1. Google Chrome (Chromium has no DRM, so Netflix and Prime can't play in it)
if ! command -v google-chrome >/dev/null; then
  echo "Installing Google Chrome (needs your sudo password) ..."
  deb=/tmp/google-chrome-stable_current_amd64.deb
  wget -q -O "$deb" https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb || { echo "download failed" >&2; exit 1; }
  sudo apt-get install -y "$deb" || { echo "install failed" >&2; exit 1; }
fi
echo "Using $(google-chrome --version)"

mkdir -p "$CTRL" && chmod 1777 "$CTRL" 2>/dev/null
rm -f "$CTRL/ready" "$CTRL/done" "$CTRL/mode_ok"
echo quic > "$CTRL/mode" && chmod 666 "$CTRL/mode" 2>/dev/null

CHROME_PID=
start_chrome() {   # $1 = quic | noquic, then optional URLs
  local mode=$1; shift
  local extra=()
  [ "$mode" = noquic ] && extra+=(--disable-quic)
  google-chrome --user-data-dir="$PROFILE" \
    --remote-debugging-port=$PORT --remote-debugging-address=127.0.0.1 \
    --no-first-run --no-default-browser-check \
    --autoplay-policy=no-user-gesture-required \
    --disable-background-timer-throttling --disable-renderer-backgrounding \
    --disable-backgrounding-occluded-windows \
    "${extra[@]}" "$@" > /dev/null 2>&1 &
  CHROME_PID=$!
  for _ in $(seq 1 30); do
    curl -s "http://127.0.0.1:$PORT/json/version" > /dev/null && break
    sleep 1
  done
  echo "$mode" > "$CTRL/mode_ok"
}
stop_chrome() {
  pkill -f -- "--user-data-dir=$PROFILE" 2>/dev/null
  for _ in $(seq 1 15); do pgrep -f -- "--user-data-dir=$PROFILE" > /dev/null || break; sleep 1; done
  pkill -9 -f -- "--user-data-dir=$PROFILE" 2>/dev/null
}
trap 'stop_chrome; rm -f "$CTRL/ready"; echo; echo "Stopped; test Chrome closed."; exit 0' INT TERM

# 2-3. sign in
stop_chrome
start_chrome quic "${LOGIN_PAGES[@]}"
cat <<EOF

=====================================================================
 A Chrome window opened with three tabs. Please sign in to:
   - Netflix          (pick the profile to use if it asks)
   - Prime Video      (amazon.com)
   - YouTube / Google
 Then come back here and press Enter.
=====================================================================
EOF
read -r _
date +%s > "$CTRL/ready" && chmod 644 "$CTRL/ready"
echo
echo "Thanks! The experiments will start shortly; this can take many hours."
echo "Leave this terminal and Chrome open. You can lock the screen."
echo

# 4. keep Chrome running, switch QUIC when asked, keep the machine awake
supervise() {
  local current=quic last_status=
  while [ ! -f "$CTRL/done" ]; do
    want=$(cat "$CTRL/mode" 2>/dev/null || echo quic)
    if [ "$want" != "$current" ] || ! curl -s "http://127.0.0.1:$PORT/json/version" > /dev/null; then
      echo "$(date +%H:%M) (re)starting Chrome with QUIC $([ "$want" = noquic ] && echo off || echo on)"
      stop_chrome
      start_chrome "$want"
      current=$want
    fi
    status=$(tail -1 "$CTRL/status" 2>/dev/null)
    if [ -n "$status" ] && [ "$status" != "$last_status" ]; then echo "$status"; last_status=$status; fi
    sleep 5
  done
}
if command -v systemd-inhibit > /dev/null; then
  export -f supervise start_chrome stop_chrome
  export CTRL PORT PROFILE
  systemd-inhibit --what=idle:sleep --who=csc5991 --why="live streaming experiments" bash -c supervise
else
  supervise
fi
stop_chrome
echo "All experiments finished. Test Chrome closed; thank you!"
