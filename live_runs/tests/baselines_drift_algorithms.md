# Baseline, feature drift and algorithm comparison — 2026-12-16

Three offline analyses for the thesis, all from data already collected: whether a simple rule without a model
would do the job, how far the features moved between the 2018–19 training data and live 2026 traffic, and how
other learning algorithms compare with XGBoost on the deployed 28 features.

## 1. No-ML baseline: tagging by traffic volume alone

`src/scripts/replay_tagging_rules.py` replays tagging rules over every live run in git history (91 usable runs,
10.8 h, 105 sustained video streams, plus the download, idle and light-traffic runs). A "no model" rule uses the
same structure as the deployed one (5 of the last 8 windows, ports 443/80, ≤25 Mbit/s) but counts a window when
the connection carried enough bytes, whatever the classifier says.

| Rule | Streams tagged | Median / p90 delay | False tags (downloads + other) |
|---|---:|---:|---:|
| **Model: 5 of 8 @0.93, ≥0.3 MB (deployed)** | **92 %** | 40 / 70 s | **28** (26 + 2) |
| No model: ≥0.3 MB | 96 % | 40 / 50 s | 67 (47 + 20) |
| No model: ≥1 MB | 81 % | 40 / 70 s | 38 (38 + 0) |
| No model: ≥2 MB | 56 % | 50 / 70 s | 35 |
| No model: 1–12 MB (0.8–10 Mbit/s) | 81 % | 40 / 70 s | 29 (29 + 0) |
| No model: 1–12 MB, 8 in a row | 59 % | 70 / 80 s | 22 |

- **The classifier earns its place.** With the same volume floor, the volume rule tags 2.4× as much non-video
  traffic; tuned to the model's false-tag count (0.8–10 Mbit/s), it misses every low-bitrate stream (Twitch at
  160p/360p, YouTube below ~0.8 Mbit/s) and tags 81 % of streams instead of 92 %. The volume thresholds were tuned
  on these same runs, which flatters the baseline.
- Neither approach keeps bulk downloads out (26–29 false tags either way): a download at a few Mbit/s looks like
  video by volume, and to this closed-world model too.
- Fix found on the way: at a forced low Twitch quality, the stream carries <1 MB per window, and the replay's
  ground truth had counted it as a non-video connection; 9 of the model's 10 "other" false tags were in fact the
  160p/360p stream, correctly tagged. The tables in `window_size_results.md` use the corrected ground truth.

## 2. Feature drift: 2018–19 training data vs. live 2026

`src/scripts/feature_drift.py` (output `benchmarks/feature_drift.csv`) compares each feature's distribution in the
training windows of a service with the live router windows of the same service (`eval_*_stats.csv` from git
history: plain single-stream runs, GRO off, Twitch ≥720p; 29 Twitch, 23 YouTube QUIC, 8 YouTube TCP runs). The
measure is the Kolmogorov–Smirnov statistic D (0 = same distribution, 1 = no overlap), against a noise floor: D
between two random halves of the training sessions (~0.01).

| Service | Deployed 28 shape features: median D | Noise floor |
|---|---:|---:|
| Twitch | 0.46 | 0.014 |
| YouTube QUIC | 0.47 | 0.010 |
| YouTube TCP | 0.40 | 0.014 |

**Every feature group moved, the deployed shape features included.** The largest, interpretable shifts:

| Shift | Training → live | D | Likely cause |
|---|---|---:|---|
| Upload/download packet ratio | 0.51–0.60 → 0.16–0.28 | 0.81–0.94 | clients acknowledge far less often (ACK thinning in TCP and QUIC stacks) |
| Largest TCP packet (YouTube TCP) | 1,514 → 1,466 B | 0.68 | smaller MTU on today's network path (capture point) |
| Largest QUIC packet | 1,392 → 1,292 B | 0.69 | QUIC packet sizing changed since 2018 (gQUIC → IETF QUIC) |
| Largest upload packet (YouTube) | 715–1,252 → 1,292–1,466 B | 0.82–0.97 | larger client requests/QUIC handshakes |
| Smallest gap between packets | ~0.04 ms → 0 | 0.72–0.83 | timestamp resolution of the capture |
| Longest pause within a window (Twitch) | ~1.6 s → ~0.1 s | 0.74 | Twitch now delivers continuously (low-latency streaming) instead of in segment bursts |
| Twitch download rate | 2.9 → 8.5 Mbit/s | 0.61 | 1080p today vs. lower qualities in the 2018–19 data |

Fingerprint features (receive window, RTT, TCP flags, retransmission/out-of-order) were recorded live only in seven
YouTube QUIC runs (2026-11-16; later runs computed just the model's 28 features), where most of them are near zero
because QUIC has no TCP header. Their drift on TCP video, where the fingerprint models failed (Twitch 0.06–0.38),
therefore can't be measured directly from the saved runs.

- **The drift claim needs care.** The data does not show "fingerprint features drifted, shape features did not":
  the shape features moved as much (D ≈ 0.4–0.5). What the live tests show is that the model built on shape
  features still classifies correctly under this drift, while the models that also used fingerprint features did
  not. Plausible reasons: shape features shift mostly in scale (the services still differ from each other in the
  same direction), whereas fingerprint values such as receive windows and flag patterns are set by the client OS,
  server stacks and capture point, and a model splitting on exact values of them breaks when those change.
- Several shifts come from the measurement setup (MTU, timestamp resolution) rather than the services, which
  supports training on data captured where the model will run.

## 3. Algorithm comparison on the deployed 28 features

`src/compare_algorithms.py` (output `benchmarks/algorithm_comparison.csv`): every model trains on the fit sessions,
uses the validation sessions for early stopping or its one setting, and is reported on the test sessions (same
split as everything else). Standard hyperparameters, not tuned per algorithm.

| Model | Test accuracy | Macro F1 | Model size | Fit time | Batch predict (1 thread) |
|---|---:|---:|---:|---:|---:|
| **XGBoost** (791 rounds × 5 trees, depth 8) | **0.963** | **0.965** | 69 MB | 97 s | 74 µs/row |
| LightGBM (68 rounds, 127 leaves) | 0.958 | 0.960 | 4.7 MB | 15 s | 22 µs/row |
| CatBoost (2,000 rounds, depth 8) | 0.958 | 0.959 | 25 MB | 476 s | 5 µs/row |
| Random forest (200 trees) | 0.957 | 0.958 | 565 MB | 78 s | 21 µs/row |
| Neural network (128-64, log-scaled inputs) | 0.942 | 0.941 | 0.16 MB | 170 s | 1.2 µs/row |
| Decision tree (depth 20, chosen on val) | 0.939 | 0.939 | 2.1 MB | 90 s | 0.1 µs/row |
| Logistic regression (log-scaled inputs) | 0.724 | 0.694 | <0.01 MB | 62 s | 0.4 µs/row |

- **Tree ensembles are all within 0.6 points of each other** (0.957–0.963); XGBoost is the most accurate, and it
  is the one with a Go evaluator on the router (`live_capture_go/xgbmodel`), where one prediction takes ~2 ms
  (median over 146 live runs) and the deployed copy is 27 MB (refit on fit + validation with 321 rounds).
- **LightGBM would be the smaller choice** (0.5 points less accurate, 5 MB), worth considering if the router's
  memory became the constraint.
- **The classes are not linearly separable in these features** (logistic regression 0.72); a single tree or a
  small neural network reaches 0.94, so most of the gap to the ensembles is the last few points.
- Single-row prediction times in the CSV (0.5–8 ms) are mostly Python call overhead, not model cost.
