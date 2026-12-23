# Experiment 1: Twitch under ever more load — does priority help, and where does the router give out? (2026-12-17)

Twitch (summit1g, auto quality, 1080p at ~8.3 Mbit/s) plays while the number of competing downloads doubles
from 0 to 512. Each level runs twice: A without priority, B with priority enforced (the Twitch connection gets
DSCP AF41 and cake's Video tier). `src/live_capture/run_load_sweep.sh`: cake at 500 Mbit/s on `lan2` (near the
~670 Mbit/s line rate, so the router does full work and the queue that fills is the router's), downloads are
port-8080 Ookla speed-test files (never tagged, so only the video sits in the Video tier) starting 60 s into
playback, after Twitch was tagged; 6 minutes per run, A/B order alternating; GRO off. One run per cell. YouTube
and Netflix were not tested (YouTube blocks the headless test browser since 2026-12-15; Netflix needs an account).

## Results (medians over the windows after the downloads started)

| Downloads (connected) | Link total | Twitch Mbit/s A / B | Twitch's own label A / B | Router CPU (`live-router`) | Capture drops (worst window) | Max window close |
|---:|---:|---|---|---:|---:|---:|
| 0 | 8 Mbit/s | 8.4 / 8.4 | 1.00 / 0.97 | 3 % | 0 % | 0.4 ms |
| 2 (1) | 110 Mbit/s | 8.4 / 3.6* | 1.00 / 0.94 | 29 % | 0 % | 0.6 ms |
| 4 (2) | 212 Mbit/s | 8.4 / 8.4 | 1.00 / 0.96 | 52 % | 0.01 % (0.2 %) | 1.3 ms |
| 8 (4) | 420 Mbit/s | 8.4 / 5.9* | 1.00 / 0.24* | 98 % | 0.04–0.5 % (1.5 %) | 2.2 ms |
| 16 (12) | 480 Mbit/s | 8.3 / 8.3 | 0.95 / 0.65 | 119 % | 0.4–1.1 % (3.3 %) | 1.2 ms |
| 32 (27) | 473 Mbit/s | 8.4 / – | 1.00 / 1.00 | 121 % | 0.7–1.1 % (5.3 %) | 0.5 ms |
| 64 (60) | 458 Mbit/s | 8.3 / 8.2 | 0.59 / 1.00 | 122 % | 1.8–2.4 % (4.1 %) | 0.8 ms |
| 128 (110) | 430 Mbit/s | 8.1 / 7.9 | 0.70 / 0.95 | 125 % | 3.8–4.5 % (16 %) | 1.6 ms |
| 256 (228) | 398 Mbit/s | 7.8 / 7.6 | 0.96 / 0.94 | 128 % | 7.6–8.2 % (91 %) | 6.9 ms |
| 512 (~310) | 368 Mbit/s | 7.6 / 7.4 | **0.27 / 0.38** | 132 % | **10.4–10.7 %** (62 %) | 4.1 ms |

\* Twitch's connection or bitrate changed mid-run in these B runs (a reconnect or a lower rendition for part of
the run; the label follows bitrate, as in the quality sweep); "–": the original connection closed before the
downloads started. CPU is `live-router`'s own share (100 % = one of the router's four cores); its memory stayed
flat at ~111 MB peak RSS in every run. Twitch played without a stall in every run (~5 s of startup only) and
was tagged for priority at 50–80 s in all 20 runs. Priority-marked traffic per B run: 135–460 MB (the video).

## Findings

- **Priority had nothing to protect.** Twitch kept ~8 Mbit/s and 1080p with or without priority, even with 512
  downloads filling the link (A and B differ by ≤0.2 Mbit/s apart from runs where Twitch itself changed). The
  link was full from 16 downloads on (~480 of 500 Mbit/s), so this is not a lack of congestion. The most likely reason is that the
  downloads come from distant speed-test servers (long round-trip times) while Twitch's CDN is close, and TCP
  gives the short-round-trip flow the larger share; Twitch also needs only ~8 Mbit/s of 500. Priority would matter for
  video competing with nearby, fast senders, or on a slower line (the 20 Mbit/s test in
  `qos_priority_results.md`, where Twitch kept 1080p only with priority).
- **The router's limit is packet capture, not memory or tagging.** `live-router` rose to ~1 core by 8 downloads
  (~420 Mbit/s) and leveled off at ~1.2–1.3 cores, while capture drops kept climbing with the number of
  connections: 0 % up to 8 downloads, ~1 % at 16–32, ~2 % at 64, ~4 % at 128, ~8 % at 256 and ~10 % at 512
  (worst windows 62–91 %). Memory was flat (~111 MB), and window processing stayed under 7 ms.
- **Where it "broke": classification fails once ~10 % of packets are missed.** At 256 downloads (~8 % drops)
  Twitch's label still held (0.94–0.96); at 512 (~10 %) it slid to `youtube_tcp` (0.27–0.38 `twitch`), because
  missing packets distort the statistics (gaps between packets, counts, burst shape). Priority still reached the
  video, since the tag was given before the load and a `youtube_tcp` label is still video.
- **Also at the limit:** the total throughput fell from ~480 to ~370 Mbit/s past 64 downloads, and only ~310 of
  512 downloads ever started: the test machine's default limit of 1,024 open files per process stopped the rest
  ("Too many open files" in the log for both 512 runs; fixed 2026-12-18 by raising the limit), and its
  playback-quality polls thinned out from 128 downloads on. So 512 is where the test setup, not only the router,
  reached its end; the 512 level is really ~310 concurrent downloads.

## Limitations

One run per cell; downloads only from distant servers; Twitch only. A follow-up would use a slower line or
nearby senders to put the video under real pressure, and repeat the 128–512 levels.

Raw run files (eval_*, logs) are in git commit `48c216c`.
