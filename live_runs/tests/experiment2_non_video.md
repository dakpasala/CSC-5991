# Experiment 2: does only video get priority? — non-video traffic (2026-12-16)

Experiment 1 asks whether video is protected; this one asks the reverse: how the system treats traffic that
is not video. Earlier parts (already written up elsewhere) are summarized at the end; this file adds the
rate-limited download runs and the video-call runs from the night of 2026-12-16. All runs: `final_shape_streaming`,
10 s windows, unshaped, priority as a dry run (tagging logged, nothing marked), GRO off, deployed rule
(5 of the last 8 windows at ≥0.93, ≥0.3 MB per window, ≤25 Mbit/s, ports 443/80).

## 2a. Downloads held at a video-like rate (`src/live_capture/run_rate_limited_downloads.sh`)

Every false priority tag before this came from a download running at a few Mbit/s. Here, HTTPS downloads from
speed-test servers were held at a fixed rate with `curl --limit-rate` (`stream_and_check.py --download-rate`),
three at a time from different servers.

### Downloads alone (no video), 5 min per rate

| Rate per download | Label of the downloads | Windows at ≥0.93 | Downloads tagged | Tagged after |
|---:|---|---:|---:|---:|
| 1 Mbit/s | `youtube_tcp` 90/90 | 97–100 % | **3 of 3** | 50–60 s |
| 2 Mbit/s | `youtube_tcp` 90/90 | 93–100 % | **3 of 3** | 50–70 s |
| 4 Mbit/s | `youtube_tcp` 90/90 | 3–100 % | 1 of 3 | 50 s |
| 8 Mbit/s | `youtube_tcp` 90/90 | 100 % | **3 of 3** | 50 s |
| 16 Mbit/s | `youtube_tcp` 87/90 | 13–100 % | 2 of 3 | 60 s |
| 32 Mbit/s | `youtube_tcp` 87/90 | 90–100 % | 0 of 3 (above the 25 Mbit/s cap) | – |

### Video and downloads together (downloads from 60 s, 6 min)

| Video | Downloads | Video's own label | Video tagged | Downloads tagged |
|---|---|---|---:|---:|
| Twitch 1080p (~8.3 Mbit/s) | 3 × 4 Mbit/s | `twitch` 37/37 | at 60 s | 2 of 3 (at 120 s) |
| Twitch 1080p | 3 × 8 Mbit/s | `twitch` 21/37, `youtube_tcp` 16/37* | at 60 s | 3 of 3 (at 120 s) |
| Vimeo 720p (~3 Mbit/s) | 3 × 4 Mbit/s | `youtube_tcp` 36/36 | at 60 s | 2 of 3 (at 120 s) |
| Vimeo 720p | 3 × 8 Mbit/s | `youtube_tcp` 36/36 | at 60 s | 3 of 3 (at 100–110 s) |

\* Twitch's own bitrate dipped to ~5 Mbit/s between 220 and 340 s, and its label followed (the known
low-bitrate Twitch effect); it was tagged at 60 s regardless.

- **A download held at a steady rate is indistinguishable from video to this model.** Every rate-limited download
  was labeled `youtube_tcp`, nearly always at high confidence, and 12 of 18 alone (10 of 12 next to a video) got
  priority within 50–120 s. Only the 25 Mbit/s cap stopped them, at 32 Mbit/s.
- **The video was always recognized and tagged first** (at 60 s, before any download), so priority still reached
  the video; it just wasn't exclusive to it.
- **Why:** with 28 statistics of sizes, counts and timing, a paced TCP transfer of large segments looks like
  adaptive TCP video, and `youtube_tcp` is the model's catch-all for steady TCP. Full-speed bulk downloads are
  mostly kept out by the rate cap and their burstiness; throttled ones are not. Throttled transfers do occur in
  homes (cloud backup and sync clients, game launchers and OS updates with bandwidth limits), so this is the main
  false-positive case.
- **Implication:** the closed-world model needs non-video training data (an "other" class) to reject these; that
  is future work (no new data collection in this thesis).

## 2b. A video call (`src/live_capture/run_video_call.sh`, 2026-12-17)

Two headless browsers with Chromium's fake camera and microphone (`stream_and_check.py --fake-media`) joined
the same Jitsi room on jitsi.riot.im, peer-to-peer off so the media went through Jitsi's server and crossed the
router; 5 minutes, 3 runs alone, then 1 run of a call next to Twitch (6 min, 2026-12-17 13:46). meet.ffmuc.net
never started its video in the headless browser, so all calls used jitsi.riot.im.

| Run | Call's connections (UDP to server port 30300) | Label | Windows ≥0.93 | Tagged |
|---|---|---|---:|---:|
| 1 | main stream ~0.5 Mbit/s each way, plus short ones at 0.2–0.7 Mbit/s | `youtube_quic` in every window | 94 % (main) | no |
| 2 | same | `youtube_quic` in every window | 87 % (main) | no |
| 3 | same | `youtube_quic` (one short connection `youtube_tcp`) | 93 % (main) | no |

**Call next to Twitch (summit1g, 1080p):**

| Connection | Rate | Label | Tagged |
|---|---:|---|---|
| Twitch video (0–160 s) | 8.3 Mbit/s | `twitch` 16/17 | at 60 s ✓ |
| Twitch video after a reconnect (150 s on) | 5.2 Mbit/s | `youtube_tcp` 15, `twitch` 7 | at 200 s ✓ (~50 s after the reconnect) |
| Call, two media streams (UDP 30300) | 2.1 Mbit/s each | `youtube_quic` 36/36, confidence 1.00 | no (port) |
| A small Twitch side connection | 0.35 Mbit/s | `youtube_tcp` 14, `twitch` 4 | at 300 s ✗ (tiny page connection passing the streak, seen before) |

- **The model reads a video call as YouTube over QUIC**, confidently (in all 4 runs): steady two-way UDP with large packets is
  what `youtube_quic` looks like to it. The main call stream also carries ~0.65 MB per window, above the 0.3 MB
  minimum.
- **It was never tagged only because of the port check** (priority considers ports 443/80 only, and Jitsi's media
  server uses UDP 30300). A call app that sends media over UDP 443, as many fall back to on restrictive
  networks, would most likely get video priority. Calls are latency-sensitive, so that would arguably be a
  welcome mistake for QoS, but it is still a misidentification.
- The whole-window label in these runs was mostly `netflix` (the call's two-way traffic plus page traffic), again
  showing why priority uses each connection's own label.

## Earlier parts of this experiment (see the linked write-ups)

| Traffic | Result | Source |
|---|---|---|
| Full-speed bulk downloads, up to 16 at once, alone and next to video | rarely tagged (1 in 5 min, a download slowed to ~14 Mbit/s); the 25 Mbit/s cap blocks fast ones | `scaling_and_stress_results.md` §4, §6 |
| Light browsing (8 loops of 100–300 KB requests), idle, internet radio | never tagged | `qos_priority_results.md` runs 4–5 |
| Unseen video (Vimeo) | labeled `youtube_tcp`, tagged in ~50 s (correct for QoS) | `repeats_and_open_world.md` |
| No-model baseline (volume only) | 2.4× the false tags at the same floor, or misses low-bitrate video | `baselines_drift_algorithms.md` §1 |

Raw run files (eval_*, logs) are in git commit `48c216c`.
Call runs of 2026-12-17 13:41-13:53: git commit `a251c76`.
