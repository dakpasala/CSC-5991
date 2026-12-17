# Window size: accuracy vs. how fast priority comes — 2026-12-16

The 28-feature `final_shape_streaming` model retrained on 8, 4, 2 and 1-second windows (the same 19,468 sessions
and session split, from `session_statistics_<N>_second_window_no_applayer.csv`), then run live on the router with a
matching `-window-seconds`. The priority rule is unchanged (5 of the last 8 windows at ≥0.93); its per-window
minimums (100 packets, 0.3 MB per 10 s) now scale with the window length. Raw runs are in git
commit `1b30231` (`live_runs/eval_*_20261216_19[5-9]*`, `eval_*_20261216_2*`).

## Offline (test sessions, chosen on validation)

| Window | Test accuracy | Macro F1 | Model (capped at 321 rounds = 1,605 trees) | Uncapped: accuracy / size |
|---:|---:|---:|---:|---:|
| 10 s | 0.964 | – | 27 MB | (deployed model) |
| 8 s | 0.955 | 0.956 | 37 MB | 0.957 / 92 MB |
| 4 s | 0.927 | 0.928 | 40 MB | 0.930 / 140 MB |
| 2 s | 0.837 | 0.851 | 42 MB | 0.843 / 229 MB |
| 1 s | 0.703 | 0.717 | 46 MB | 0.710 / 248 MB |

With more (shorter) training windows, early stopping kept adding trees, up to 248 MB. Capping every model at the
10 s model's tree count costs ≤0.7 points and keeps them router-sized, so the capped models were deployed. Log:
`benchmarks/window_size_training[_capped].log` on the Linux box; `train_xgboost_ablation.py --window-seconds N
--final benchmarks/feature_sets/shape_streaming.txt --max-rounds 321`.

## Live (`src/live_capture/run_window_size.sh`; 1 run per cell, 5 min, unshaped, dry-run priority, GRO off)

Vimeo (Big Buck Bunny, 720p, ~3 Mbit/s, TCP; unseen service, reads as `youtube_tcp`) and Twitch (summit1g, auto
quality). "Own label" = the video connection's label in windows where it carried ≥0.3 MB per 10 s.

| Window | Vimeo own label `youtube_tcp` (≥0.93) | Vimeo tagged | Twitch own label `twitch` (≥0.93) | Twitch tagged | CPU Vimeo / Twitch | RSS |
|---:|---|---:|---|---:|---|---:|
| 10 s | 1.00 (0.97) | 52 s | 0.52 (0.45)* | 51 s | 0.8 / 1.9 % | 38–39 MB |
| 8 s | 0.94 (0.72) | 57 s | 1.00 (0.97) | 40 s | 0.8 / 2.7 % | 49 MB |
| 4 s | 1.00 (0.44) | 69 s | 0.85 (0.83)* | 28 s | 0.9 / 2.3 % | 48 MB |
| 2 s | 0.98 (0.27) | **never** | 0.99 (0.97) | **12 s** | 1.0 / 2.9 % | 48 MB |
| 1 s | 0.52 (0.02) | **never** | 0.98 (0.47) | 52 s | 1.2 / 3.2 % | 55 MB |

\* Twitch's auto quality started below 1080p (~4.9 Mbit/s) for the first 150 s (10 s run) and 40 s (4 s run); those
windows read `youtube_tcp`, the known low-bitrate Twitch effect, and switched to `twitch` once it reached 1080p
(~8.3 Mbit/s). Every tag in every run went to the video connection (0 other tags); no capture drops.

- **Shorter windows only speed up priority for continuous, high-bitrate streams.** Twitch at 1080p sends steadily,
  so even 2-second windows look alike and stay confident: tagged at 12 s instead of ~50 s.
- **Segment-based video loses confidence below ~8 s.** Vimeo fetches a segment every few seconds, so a short window
  holds either a burst or nothing, and its confidence falls (≥0.93 in 97 % of windows at 10 s, 44 % at 4 s, 2 % at
  1 s). At 4 s priority came *later* (69 s), and at 2 s and 1 s never. YouTube fetches segments the same way, so it
  likely behaves like Vimeo (not testable: YouTube blocks the headless browser).
- **Router cost barely changes:** CPU rises from ~0.8 to ~1.2 % (Vimeo) and ~1.9 to ~3.2 % (Twitch) with 10× more
  predictions; memory grows with the model file (27 → 46 MB).
- **Conclusion:** 8–10 s windows are the practical floor for this model. The way to faster priority is to keep 10
  seconds of traffic per decision and decide more often (sliding windows), which keeps the 10 s model's accuracy;
  that is the next experiment.

Caveat: one run per cell, and Twitch's starting quality varied between runs.

## Sliding windows, and what really sets the delay (offline + replay, 2026-12-16)

`src/scripts/sliding_windows.py` (Linux box; output `benchmarks/sliding_window_check.csv`,
`benchmarks/sliding_window_rules.csv`) rebuilds a 10-second window ending at every second of every validation and
test session from the 1-second dataset, scores it with the 10 s model, and simulates tagging rules on the
per-second predictions. Rules are chosen on validation with a fit-split-only copy of the model
(`final_shape_streaming_fitonly.json`, test 0.963) and reported on test.

**The rebuild is exact for counts, bytes, sizes and `frac_udp`, approximate for flow counts and inter-arrival
max/mean** (the 1 s rows don't record which flows repeat across slices or the gaps across slice boundaries; the
best variant, chosen on validation, matches those features in only 15–40 % of the real aligned windows). The model
scores 0.945 on rebuilt aligned windows vs. 0.965 on the real ones (test), so sliding windows start ~2 points
behind; on the router they would be computed exactly from packets.

Test sessions (3,894), confidence ≥ 0.93; time from session start; "wrong label" = tagged with the wrong service:

| Rule | Priority after (median) | Sessions tagged | Wrong label |
|---|---:|---:|---:|
| 10 s windows, 5 of 8 (deployed) | 50 s | 98.6 % | 0.08 % |
| 10 s windows, 3 in a row | 30 s | 98.7 % | 0.05 % |
| 10 s windows, 2 in a row | 20 s | 99.8 % | 0.10 % |
| sliding (10 s every 1 s), 10 in a row | 19 s | 99.7 % | 1.41 % |
| sliding, 15 in a row | 27 s | 98.5 % | 0.26 % |
| sliding, 20 in a row | 34 s | 97.8 % | 0.03 % |

- **Sliding windows don't beat plain 10 s windows.** At the same delay they make ~14× more labelling mistakes,
  because consecutive sliding windows share 90 % of their traffic: ten confident updates in a row are not ten
  independent pieces of evidence. No sliding rule matched the deployed rule's wrong-label and tag rates on
  validation.
- **The ~50 s comes from the rule, not the window.** Offline, "2 windows in a row" tags in 20 s at the deployed
  rule's error rate, but the offline data holds only video, so it cannot show the cost that matters: non-video
  connections tagged as video.

That cost comes from the live runs. `src/scripts/replay_tagging_rules.py` replays rules over every live run in git
history (91 usable runs, 10.8 h, 105 sustained video streams, including the download, idle and light-traffic
runs; GRO-affected runs and other window lengths excluded; at a forced low Twitch quality the stream is the busiest
TCP connection, so 160p/360p streams count as video). Delay is from the connection's first window; all with
≥0.3 MB per window and the 25 Mbit/s cap:

| Rule | Streams tagged | Median / p90 delay | False tags (downloads + other) |
|---|---:|---:|---:|
| 5 of 8 @0.93 (deployed) | 92 % | 40 / 70 s | 28 (26 + 2) |
| 4 of 6 @0.93 | 94 % | 30 / 60 s | 42 (32 + 10) |
| 3 of 4 @0.93 | 96 % | 20 / 40 s | 48 (33 + 15) |
| 3 in a row @0.93 | 94 % | 20 / 42 s | 46 (33 + 13) |
| 3 in a row @0.97 | 86 % | 20 / 30 s | 33 (25 + 8) |
| 2 in a row @0.93 | 99 % | 10 / 27 s | 68 (42 + 26) |
| 2 in a row @0.99 | 88 % | 10 / 58 s | 38 (24 + 14) |

- **Faster priority is a policy trade-off.** Halving the delay (40 → 20 s) costs ~70 % more false tags, mostly
  bulk downloads the closed-world model reads as video; "2 in a row" more than doubles them. The deployed
  5 of 8 stays (decided 2026-12-16): starting priority 20 s sooner rarely matters with a 30 s+ player buffer.
- **For the thesis:** detection speed is bounded by how much evidence the rule needs to keep downloads out, not by
  window length or update rate; a model that recognizes downloads (an open-world "other" class) is what would allow
  a faster rule.
