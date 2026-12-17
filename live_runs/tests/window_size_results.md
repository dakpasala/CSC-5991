# Window size: accuracy vs. how fast priority comes — 2026-12-16

The 28-feature `final_shape_streaming` model retrained on 8, 4, 2 and 1-second windows (the same 19,468 sessions
and session split, from `session_statistics_<N>_second_window_no_applayer.csv`), then run live on the router with a
matching `-window-seconds`. The priority rule is unchanged (5 of the last 8 windows at ≥0.93); its per-window
minimums (100 packets, 0.3 MB per 10 s) now scale with the window length. Raw runs: git `1939be9`'s parent chain on
the Linux box / Mac commit after this file's, `live_runs/eval_*_20261216_19[5-9]*`, `eval_*_20261216_2*`.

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
