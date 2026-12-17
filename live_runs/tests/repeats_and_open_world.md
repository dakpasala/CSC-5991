# Repeated live runs and the open-world test — 2026-12-15/16

Two questions: how stable the headline live results are across repeated runs, and what the model does with
video services it was never trained on. All runs use `final_shape_streaming` on the router, unshaped, with
priority as a dry run (tagging decisions logged, nothing marked), GRO off (0 merged packets in every run).
Raw files are in git history: `33cb218`, `66df5ce` (2026-12-15) and `d4fd765` (2026-12-16),
`live_runs/eval_*_2026121[56]_*`.

## Repeated runs

`src/live_capture/run_repeats.sh` plays 10-minute runs, interleaving the services so drift over a session
doesn't land on one of them.

### YouTube stopped playing for the test browser

From 2026-12-15, YouTube stopped many videos about 45 seconds into playback for the harness's headless,
signed-out Chromium, with "Something went wrong. Refresh or try again later". It happened in 5 of 8 runs on
2026-12-15 (up to 3 reloads, 5–7 minutes lost per run) and in 7 of 8 the same evening, even after the script
was changed to restart in a fresh browser instead of reloading. A 2-minute probe on 2026-12-16 found the
earlier 113-minute test video, Big Buck Bunny, Cosmos Laundromat, 3Blue1Brown and Gangnam Style all stopping
at ~45 s, while Sintel, Tears of Steel and Costa Rica 4K played; an hour later Sintel stopped at 0:43 as well,
and YouTube's embedded player (`youtube.com/embed`, `youtube-nocookie.com/embed`) never started. This matches
YouTube's recent bot checks for unauthenticated playback. New YouTube runs were therefore not possible with
this setup, so the YouTube rows below combine every clean single-stream run with this model: unshaped, no
background load, GRO off, at least 20 playing windows (runs from 2026-11-30 and 2026-12-15).

### Results

| Service | Runs | Whole-window accuracy (playing windows) | Counting any YouTube label | The video connection's own label | Tagged after |
|---|---:|---|---|---|---|
| Twitch (hasanabi, auto quality, 1080p) | 6 | **0.971 ± 0.034** | – | **0.989 ± 0.008** | 67 s (50–90) |
| YouTube over QUIC | 11 (10 videos) | 0.862 ± 0.145 | 0.946 ± 0.074 | **1.000 in all 11** | – |
| YouTube over TCP | 4 | 0.900 ± 0.060 | 0.900 ± 0.060 | **0.970 ± 0.040** | – |

Twitch runs: 3 on 2026-12-15 and 3 on 2026-12-16 (a fourth on 2026-12-15 didn't start because the channel had
gone offline). One other connection was tagged across the six Twitch runs. `live-router`: ~3.1 % CPU and
38.6 MB on Twitch, 0.3–0.7 % CPU and 32–39 MB on YouTube.

- **The per-connection label is the stable number.** The video connection's own label was right in every busy
  window of all 11 YouTube QUIC runs, and in 97–99 % for YouTube TCP and Twitch.
- **The whole-window label varies more for YouTube**, mostly in the short content-variety runs, where the
  YouTube page's own TCP traffic (thumbnails, recommendations) weighs more in each window, and where reloads
  after player errors made YouTube fall back to TCP for part of the run (those windows read `youtube_tcp`;
  counting any YouTube label, QUIC runs score 0.946 ± 0.074). YouTube TCP's misses are `netflix`, the known
  Netflix/YouTube-TCP confusion from the offline test.

## Open-world test: services the model has never seen

The model is closed-world: it always names one of its five services. `--service other` plays any URL with no
expected label, and `src/live_capture/run_open_world.sh` runs the services that played in the harness.

A 90-second probe on 2026-12-16 (headless Chromium, no router) found which candidates play:

| Service | Played? |
|---|---|
| Vimeo (Big Buck Bunny, Vimeo's player) | yes, 720p |
| PeerTube (framatube.org, a 2-minute clip) | yes, 1080p; a 45-minute talk later never started in the eval runs |
| Dailymotion (2 videos), Internet Archive, Kick (3 channels) | no (never started; Kick likely blocks headless browsers) |
| YouTube embedded players | no (see above) |

**Vimeo, 2 runs of 10 minutes:**

| Run | Whole-window label | Vimeo's own connection (~3 Mbit/s, TCP) | Tagged |
|---|---|---|---|
| 1 | `youtube_tcp` 56/57 | `youtube_tcp` 58/58, 56 at ≥0.93 | at 50 s |
| 2 | `youtube_tcp` 56/57 | `youtube_tcp` 58/58, all ≥0.93 | at 53 s |

- **An unseen video service is read, consistently and confidently, as the closest known one.** Vimeo's adaptive
  streaming over TCP looks like YouTube over TCP to the model, so it gets priority within ~50 s, as a known
  service would. For QoS this is the desired behavior: what the model learned carries over to video in
  general. For identifying services it is a limitation: the label names a service that isn't there.
- Together with the earlier findings (Twitch at low bitrate reads as `youtube_tcp`; bulk downloads can too),
  `youtube_tcp` acts as the model's catch-all for TCP traffic shaped like adaptive streaming.
- Only one unseen service could be tested live; the others didn't play in the headless harness.

## For the thesis

- Report the repeat table as the headline live accuracy, with the per-connection label as the primary
  measure, since that is what priority uses.
- State the YouTube limitation: since mid-December 2026, YouTube stops playback after ~45 s for many videos in
  an unauthenticated headless browser, which limited later YouTube tests to runs made before then.
- The open-world result supports using the classifier for priority (unseen video still gets prioritized) and
  qualifies it for identification (unseen services get a known service's name).
