# Experiment 3: bad network conditions — added delay and packet loss (2026-12-16)

Does the classifier still recognize video, and does the video still get priority, when the path adds latency
or loses packets? `router/netem.sh` (kernel `netem`, installed on the router as `kmod-netem` on 2026-12-16;
test runs only) adds delay or loss to everything the router sends to the client on `lan2`, the download
direction. `live-router` captures on the same interface after the queue, so it sees the traffic as the client
receives it. `src/live_capture/run_network_impairment.sh`: each condition runs Twitch (summit1g, auto quality)
and Vimeo (720p, chunked TCP video; unseen service, reads as `youtube_tcp`) for 5 minutes; unshaped otherwise,
priority as a dry run, GRO off. One run per cell. The rule was removed at the end (verified: `lan2` showed no
netem afterwards).

## Twitch (~8.3 Mbit/s, 1080p in every condition)

| Condition | Own label `twitch` | Windows ≥0.93 | Got priority | Whole-window accuracy |
|---|---:|---:|---:|---:|
| none | 1.00 | 0.84 | at 60 s | 0.93 |
| +50 ms delay | 0.55 (rest `youtube_tcp`) | 0.97 | at 70 s | 0.89 |
| +100 ms delay | 0.94 | 0.12 | **never** | 1.00 |
| +200 ms delay | 0.75 | 0.38 | at 50 s | 0.96 |
| 1 % loss | 1.00 | 0.97 | at 60 s | 0.89 |
| 2 % loss | 0.97 | 0.84 | at 60 s | 0.89 |
| 5 % loss | **0.36** (rest `youtube_tcp`) | 0.24 | **never** | 0.68 |

## Vimeo (~3 Mbit/s, 720p in every condition)

| Condition | Own label `youtube_tcp` | Windows ≥0.93 | Got priority |
|---|---:|---:|---:|
| none | 1.00 | 1.00 | at 52 s |
| +50 ms | 1.00 | 1.00 | at 53 s |
| +100 ms | 1.00 | 0.97 | at 50 s |
| +200 ms | 1.00 | 0.87 | at 50 s |
| 1 % loss | 1.00 | 1.00 | at 50 s |
| 2 % loss | 1.00 | 1.00 | at 50 s |
| 5 % loss | 1.00 | 1.00 | at 50 s |

Neither video's bitrate or resolution changed under any condition (the players kept up; ~5 s of not-playing
in every run is startup), so what changed was only how the traffic looks, not how much of it there was. One other
connection was tagged in one run (Twitch, +50 ms); `live-router` CPU stayed at 0.7–2.9 %.

## Findings

- **Chunked TCP video is robust to bad conditions.** Vimeo kept its label in every window under every condition
  and got priority within ~50 s each time.
- **Twitch's own label is sensitive to latency and heavy loss.** Twitch at 1080p is identified by its steady,
  continuous delivery; added delay and loss change the timing statistics (gaps between packets, burst shape),
  and the label drifts toward `youtube_tcp` or loses confidence. At +100 ms and at 5 % loss it never reached 5 of
  8 confident windows, so it would not have received priority. Mild conditions (1–2 % loss, +50 ms) left
  detection intact or nearly so.
- The delay results are not monotonic (+100 ms worse than +200 ms), which, with one run per cell, says the
  effect is real but noisy; repeats would be needed to give exact thresholds.
- **For the thesis:** the model was trained on traffic captured under the 2018–19 testbed's network conditions;
  features built on timing inherit the path's latency and loss. Recognition of a service whose signature is
  timing (Twitch) degrades on slow or lossy paths, while a mislabel between video services (`twitch` →
  `youtube_tcp`) still leaves priority possible if confidence stays high. Limitation: one run per condition;
  impairment was added only in the download direction.

Raw run files (eval_*, logs) are in git commit `48c216c`.
