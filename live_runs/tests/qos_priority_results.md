# Classifier-driven priority (QoS) on the router — 2026-11-18

The classifier's labels drive real traffic priority on the professor's OpenWrt router. Every run used
`final_shape_streaming` (28 traffic-shape statistics) and a YouTube video played by headless Chromium on
the Linux box behind the router, on the 113-minute video `https://www.youtube.com/watch?v=0xhzwDXfLds`.
The professor approved installing `cake` and adding nftables rules **for test runs only**. The setup is
removed after each session (`qos.sh down`).

Raw run files were deleted after this summary. They are in git history: the YouTube runs at commit
`74203fd` (`live_runs/eval_youtube_20261118_*`), the Twitch runs at `50a7aac`
(`live_runs/eval_twitch_20261119_*`), the 2026-11-21 QoS runs at `c7ac56a`
(`live_runs/eval_{twitch,youtube}_20261121_*`), and the multi-stream runs at `7c9db80`
(`live_runs/eval_youtube_20261121_{154340,155843,164600,175102}*`), and the false-positive baselines
at `9e6d61d` (`live_runs/eval_idle_2026112{2,3}_*`), and the 2 Mbit light-traffic A/B pairs at `7981684`
(`live_runs/eval_youtube_20261130_*`, plus `ab_repeats.log` and `nft_counters_2mbit.txt`).

## How priority is enforced

```
classifier labels a connection ──▶ live-router adds it to an nftables set ──▶ firewall rule marks its
                                                                              download packets DSCP AF41
video packets    ──▶ marked AF41  ──▶ cake (lan2, diffserv4): Video tier, sent first
download packets ──▶ unmarked     ──▶ cake: Best Effort, waits its turn
```

| Piece | What it does |
|---|---|
| `router/qos.sh up` | Installs `kmod-sched-cake` (first time only), and uses the router's own `tc-tiny`. Puts `cake` on `lan2` egress at `RATE` (default 100 Mbit) with `diffserv4 flowblind`. Creates nftables table `inet csc5991`: set `video_flows` (client IP . protocol . client port . server IP . server port, 3-min timeout) and one rule that marks server→client packets of a connection in the set with DSCP AF41. |
| `router/qos.sh down` / `status` | Removes both and touches nothing else (fw4 is untouched). / Shows them. |
| `live-router -priority-enforce` | Turns the dry-run decisions into real ones: `nft add element` on PRIORITY ON, refresh every window, `destroy element` on OFF, flush the set on exit. Refuses to start if the table is missing. |

Design choices:
- **Shaping on `lan2` egress, not WAN ingress:** ingress shaping runs before the firewall, so it would
  never see the marks.
- **`flowblind`:** `cake`'s normal per-connection fairness would protect a light video flow by itself.
  Turning it off leaves one shared queue, like a basic home router, so the only protection is the
  classifier's priority.
- **The Video tier is capped at about half the link**, so a wrongly tagged connection can never starve
  everything else.

## The tagging rule went through four versions

| Version | Rule | What broke it |
|---|---|---|
| 1. Window label | A window with ≥100 packets and ≥0.9 confidence; tag its heaviest connections on 443/80 with the label's transport. | The moment 16 downloads started, the *window* was labeled `netflix` at 0.999, and two downloads were tagged. |
| 2. Own label, 3 windows | Each connection is scored on **its own** packets (its own 28 statistics). Tag after its own label is the same service at ≥0.9, 3 windows in a row. | Downloads still got tagged after ~4 min: a download's own label was ≥0.9 in 31–40 % of its windows. |
| 3. Own label, **5 windows at ≥0.93** | The same, stricter. Chosen by replaying version 2's runs, where it tagged only the video. | At 5 Mbit, rate-limited downloads were labeled `youtube_tcp` at 0.98–1.00 window after window, and were tagged again. On a fast line (2026-11-21), 97 % of the bytes marked for the Video tier were downloads. |
| 4. Version 3 + **a 25 Mbit/s rate cap** (current default) | A window in which the connection carries more than 25 Mbit/s resets its streak (`-priority-max-mbps`). Players fetch at bounded rates; downloads on a fast line don't. | Download tags fell from 5 to 1 on a fast line. On a slow link, downloads slow to video-like rates and pass the cap (16 tagged at 25 Mbit). |

In versions 2–4, a scored window that is unconfident or names a different service resets the
streak, and a quiet window (the connection has <100 packets) neither counts nor resets it.

### Offline check before building per-connection scoring

Each connection of the 7 recorded sessions was scored on its own packets with the router's own feature
code. (These sessions may be in the training set, so the absolute numbers may be optimistic. The
comparison with whole windows is fair.)

| Session | Whole windows | Main connection alone |
|---|---:|---:|
| YouTube QUIC | 1.00 | 1.00 (99 % of bytes) |
| YouTube TCP ×2 | 1.00 | 1.00, 1.00 |
| Netflix ×2 | 1.00 | 1.00, 1.00 |
| Twitch | 0.98 | 0.94 |
| Amazon | 1.00 | 0.84 (video spread over ~12 connections) |

The dataset's sessions were one service at a time, so a single connection already looks like what the
model learned. No retraining was needed.

## Runs

### 1. 100 Mbit, 16 downloads at 60 s — window-label rule (v1)

| | A: dry run | B: enforced |
|---|---:|---:|
| Downloads tagged | 2 (window 6, `netflix` 0.999) | 2 (window 6, `netflix` 0.999) |
| Video buffer ahead, mean | 76.5 s | 64.3 s |
| Mean resolution | 674p | 689p |
| Not playing | 25 s | 25 s |
| `live-router` CPU | 25.8 % | 24.6 % |

The video stayed at 720p in both. 100 Mbit shared with the downloads still left it enough, so there was
no congestion effect to measure.

### 2. 20 Mbit, 16 downloads at 60 s — own label, 3 windows at ≥0.9 (v2)

| | A: dry run | B: enforced |
|---|---:|---:|
| Video tagged | 44 s | 35 s |
| Downloads tagged | 1 (at 250 s) | 2 (at 210 s, 250 s) |
| Download windows with own label ≥0.9 | 15 / 48 (31 %) | 19 / 48 (40 %) |
| Video Mbit/s, before → during downloads | 2.25 → 1.28 | 2.12 → 1.24 |
| Video buffer ahead, min | 77 s | 78 s |
| Resolution / not playing | 720p / 0 s | 720p / 0 s |
| CPU | 7.4 % | 7.8 % |

- No instant mistake this time: the downloads were tagged only after minutes.
- **Only 2 of the 16 downloads ran** (every window shows exactly 2 TCP connections, about 15–16 Mbit/s).
  The speed-test server probably limits connections per client; this wasn't confirmed.
- The video's rate dropped in both runs only because its buffer was full and YouTube fetched at playback
  speed. It never lacked bandwidth, so priority had nothing to improve.

### 3. 5 Mbit, downloads from 0 s — own label, 5 windows at ≥0.93 (v3)

| | A: dry run | B: enforced |
|---|---:|---:|
| Downloads tagged | 2 (`youtube_tcp` 0.98, 0.999) | 1 (`youtube_tcp` 0.997) |
| Not playing | 5 s | **127 s** |
| Video buffer ahead, mean | 99 s | 14 s |
| Resolution | 720p throughout | 720p / 360p, 4 YouTube errors |
| CPU | 3.6 % | 3.9 % |

B was worse, but mostly not because of priority:
1. **The first failure came before any tag.** At about 40 s, the two downloads took the whole 5 Mbit,
   YouTube showed "Something went wrong", and the page reloaded. In A, the video happened to hold about
   half the link. With one shared queue, this is luck.
2. **Every reload opens new video connections, and each starts its streak at 0.** With 5 windows needed,
   the video waited ~50 s for priority after every reload. It was tagged only at window 12, and that
   connection was replaced a minute later.
3. **A download was tagged and enforced**, and in windows 13–16 the downloads had the link to themselves.

The tuned threshold didn't hold. Throttled to ~1.5 Mbit/s each, a download looks like TCP YouTube. No
confidence threshold separates a rate-limited bulk transfer from a video stream by shape.

### 4. No shaping, 8 light-traffic loops — dry run, 10 min

`--light-traffic 8`: eight loops, each fetching a web page or a 100–300 KB chunk, then pausing 1–5 s.

| | Result |
|---|---:|
| Whole-window label accuracy (playing windows) | **0.22** |
| The video connection's own label | **`youtube_quic` in 54 / 54** busy windows, ≥0.9998 confidence |
| Light connections (scored on their own) | 317 |
| … with own label ≥0.93 (`netflix`, `youtube_tcp`) | 165 (52 %) |
| … lasting more than 1 window | **0** |
| Light connections tagged | **0** |
| CPU / RSS | 1.65 % / 41.1 MB |

- **The whole-window label fell apart:** the light traffic added 5–10 extra HTTPS connections per window,
  about as many packets as the video, and the UDP share fell from ~1.0 to 0.3–0.5. Training sessions
  were one service at a time, so the model never saw a mixed window.
- **The video connection's own label was perfect.**
- **The streak, not the packet threshold, is what kept light traffic out.** Light requests did reach
  100 packets (median 171, max 1,073), and half were labeled confidently. But every one was a fresh
  connection lasting exactly one window.

### 5. 5 Mbit, 8 light-traffic loops — enforced, 10 min

| | Result |
|---|---:|
| Tags | 1, the video's QUIC connection, at 50 s |
| Video / all light traffic / total | 0.78 / 0.81 / **1.6 of 5 Mbit/s** |
| Light throughput vs. run 4 (no shaping) | 0.81 vs. 0.80 Mbit/s: unchanged |
| Resolution / not playing / buffer ahead (mean) | 480p throughout / 5 s / 113 s |
| CPU / RSS | 2.34 % / 41.1 MB |

The link was never congested, so priority had nothing to decide. There is no dry-run counterpart at
5 Mbit yet. YouTube picked 480p at startup under the cap, probably conservatively, and stayed there.

## Findings

1. **Per-connection classification is what makes this work in a real network.** With concurrent
   traffic, the whole-window label dropped to 0.22, while the video connection's own label stayed at
   1.00. The earlier whole-window live results held only because the Linux box was otherwise quiet.
2. **The streak separates short-lived from long-lived traffic.** Everyday requests are never tagged,
   even when half of them get a confident streaming label.
3. **Long bulk HTTPS downloads are the remaining false positive.** On their own, they look like TCP
   video, most of all when rate-limited (`youtube_tcp` at 0.98–1.00). Thresholds delay that; they can't
   prevent it. The model is closed-world: it has no "other" class.
4. **The traffic that needs priority is the traffic the classifier confuses.** Light traffic doesn't
   compete with video (run 5); bulk downloads do, and those are exactly what gets mislabeled. A tagged
   download shares the Video tier with the real video and cancels the benefit.
5. **Cost stays small.** Per-connection scoring adds a few hundred bytes per active connection (RSS
   38 → 41 MB with hundreds of short connections). CPU tracks the packet rate: 1.7–2.3 % with light
   traffic, 3.6–7.8 % at 5–20 Mbit with downloads, ~25 % at 100 Mbit.
6. **No measured video-quality benefit from priority yet.** Either the link wasn't congested (runs 1, 2,
   5), or the comparison was spoiled by luck before priority acted, plus a tagged download (run 3).
   Single runs throughout.

## Twitch (2026-11-19): priority, and how shaping changes the traffic

All runs are dry runs (no `--enforce`) on `https://www.twitch.tv/kaicenat`, a live channel at 1080p
(about 8.5 Mbit/s on **one** TCP connection for the whole run; no rotation). Background traffic is
`--light-traffic 60`, starting 60 s in. Shaping is `router/qos.sh` at the given `RATE`.

### 10 minutes, no shaping, no background traffic

| | Result |
|---|---:|
| Window accuracy (playing) | 0.85 (`twitch` 50/59) |
| Video | 1080p throughout, 5 s not playing (startup) |
| The video connection's own label | `youtube_tcp` 1.00 at startup and when it carried 2–6 MB per window; `twitch` 0.97–1.00 at full rate (~10 MB per window) |
| Tags | The video connection at 50 s (as `youtube_tcp`), kept all run. Plus 3 small side connections of the page (0.05–2 MB per window, likely chat/ads/analytics), tagged at 170, 250 and 510 s. |
| CPU / RSS | 2.3 % / 38.9 MB |

- **Wrong service, right decision.** The video was tagged under `youtube_tcp`, but priority only needs
  "this is streaming", which is easier than telling the services apart.
- **Two gaps the side connections expose:** a connection of mostly tiny packets reaches 100 packets
  without carrying data; and since quiet windows don't reset the streak, an intermittent connection
  can collect 5 confident windows over many minutes (one did over 47 windows). Possible fixes, not
  built: a minimum volume per window (e.g., 0.5 MB) to count toward the streak, and "5 of the last 8
  windows" instead of "5 in a row, skipping quiet windows".

### 5 minutes each: shaping × background traffic

The shaping can be read from the data itself: the upload/download packet ratio (the client's ACKs per
download packet) and the smallest download packet gap.

| Shaping | Background | Up/down packets | Video connection's own label | Window accuracy | Video tagged? | CPU / RSS |
|---|---|---:|---|---:|---|---|
| None | none | 0.19 | `twitch` 26/31 (26 at ≥0.93) | **0.93** | yes | 2.7 % / 38 MB |
| None | 60 loops | 0.13 | `twitch` 26/31 (12 at ≥0.93) | 0.86 | yes | 5.0 % / 61 MB |
| **500 Mbit** | none | **0.24** | **`twitch` 26/31** (14 at ≥0.93) | **0.93** | yes | 2.2 % / 38 MB |
| 12 Mbit | none (2 runs) | 0.74 | `youtube_tcp` 32/32, 31/31 | 0.86, 0.57 | yes | 5.1–5.4 % / 38 MB |
| 12 Mbit | 60 loops | 0.52 | `youtube_tcp` 26/32, unconfident | 0.29 | **no** | 9.7 % / 58 MB |

Three more attempts produced nothing: one was stopped about 50 s in, and in two Twitch never loaded.

**What changes under heavy shaping** (Twitch alone, same 8.6 Mbit/s download, median of windows):

| Feature | Unshaped | 12 Mbit `cake` | Change |
|---|---:|---:|---:|
| Upload packets per window | 1,099 | 3,918 | 3.6× |
| Upload packet gap, mean | 9.1 ms | 2.5 ms | 0.28× |
| Upload payload, mean | 24 B | 7.6 B | 0.31× |
| Download packet gap, min | 0.009 ms | 0.021 ms | 2.3× |
| Download bytes | 10.84 MB | 10.82 MB | same |

**Why:** `cake` spreads Twitch's bursts out to the shaped rate, so packets reach the client spaced
apart, and the client ACKs far more often (about 1 per 2 download packets instead of 1 per 7). The
ACK pattern comes from the client, so moving the capture point wouldn't help.

**The model depends on upload features** (52 % of its total split gain; download 27 %, flow counts and
UDP share 21 %), but of two kinds:
- **request size** (`up_packet_size_max`, the top feature at 20 %; `up_payload_size_max`): the client's
  HTTP requests for segments, barely changed by shaping (1.07×);
- **ACK pattern** (`up_byte_count`, `up_packet_count`, `up_throughput_bps`, `up_payload_size_mean`,
  `up_packet_size_mean`, `up_interarrival_*`): changed 0.28–3.6×.

### Findings

1. **Heavy shaping flips Twitch's label** from `twitch` to `youtube_tcp`, in every window. Shaping
   alone still leaves a confident streaming label, so priority still tags the video. Shaping plus
   heavy background traffic made the label unconfident, and nothing was tagged.
2. **At a realistic rate, it doesn't.** A QoS router shapes at about 90–95 % of the line, so the queue
   forms in the router instead of at the ISP. At 500 Mbit (on a line that reached ~570 Mbit/s in these runs and ~790 later), the ACK ratio was
   0.24 (vs. 0.19 unshaped), the label `twitch`, and window accuracy 0.93, the same as unshaped. The
   12 Mbit flip is an artifact of forcing congestion with a low rate. Single run, and fewer windows
   reached ≥0.93 (14 vs. 26).
3. **Background traffic doesn't change the video connection's own label** (unshaped: `twitch` either
   way), only the whole-window label and, somewhat, the confidence.
4. **Twitch didn't need priority against light traffic:** at 12 Mbit with 60 loops it held 8.6 Mbit/s
   and 1080p, without priority. The light requests absorbed the shortfall.
5. **Memory grows with connection churn:** 58–61 MB with 60 loops (~200 connections per window) vs.
   38 MB without. Each connection's statistics are kept for 2 minutes after going idle; dropping them
   when the connection closes would fix it (not built).
6. **For the thesis:** the upload ACK pattern is a fingerprint of the client and the network's timing,
   like the receive window and the QUIC ACK ratio. Future work: a model without the ACK-pattern
   features (keeping request sizes), or training on traffic captured under shaping.

## 2026-11-21: congestion at realistic rates, multi-server downloads, and the rate cap

Twitch runs use `https://www.twitch.tv/hasanabi` (1080p, about 9 Mbit/s on one TCP connection). The
competing downloads were changed during the day: at first all 16 used one speed-test server, which let
only **2** run; from run 4 on they are spread round-robin over 6 servers (Hetzner Ashburn, Hillsboro,
Nuremberg, Falkenstein, Helsinki; OVH), restart if dropped, and report how many are connected. One
further attempt (Twitch never loaded) is excluded.

### Runs

| # | Setup | Video's own label | What was tagged | Video Mbit/s (before → during load) | Quality during load | CPU mean / peak |
|---|---|---|---|---|---|---|
| 1 | 100 Mbit, no load, 5 min | `netflix`/`twitch`, never ≥0.93 (up/down 0.52) | nothing | 9.2 | 1080p | 5 % |
| 2A | 100 Mbit, 16 downloads (only 2 ran, ~83 Mbit/s), dry run | not confident | **2 downloads** (`youtube_tcp` 0.98) | 9.2 → 9.2 | 1080p, 0 s stalled | 42 % / 48 % |
| 2B | same, **enforced** | not confident | **2 downloads** | 9.2 → 9.2 | 1080p, 0 s | 35 % / 41 % |
| 3 | Unshaped, no load, 5 min | `twitch` 30/31 (up/down 0.16) | the video at 140 s | 8.9 | 1080p | 3 % |
| 4 | Unshaped, 16 multi-server downloads (~565 Mbit/s, the full line) | `twitch`, but only 12/32 ≥0.93 | **4 downloads** (19–156 Mbit/s), not the video | 9.0 → 7.4–8.0 | 1080p, 0 s | **102 % / 131 %** |
| 5A | 540 Mbit, 16 downloads from 188 s (~405 Mbit/s), dry run | `twitch`; more confident under load | video at 230 s + **6 downloads** | 9.0 → 7.9 | 1080p, 0 s | 73 % / 116 % |
| 5B | same, **enforced** | `twitch` | video at 140 s + **5 downloads** | 9.0 → 8.2 | 1080p, 0 s | 71 % / 106 % |
| 6 | 5B + **25 Mbit/s cap**, enforced | `twitch` | video at **50 s** + **1 download** (16 Mbit/s) | 9.0 → 7.9 | 1080p, 0 s | 73 % / 110 % |
| 7A | YouTube QUIC, 25 Mbit, 32 downloads from 69 s (~24 Mbit/s, ~15 busy), dry run | `youtube_quic` | 4 video conns + **7 downloads** | 2.2 → 1.35 | 720p, buffer ~110 s | 14 % |
| 7B | same, **enforced** | `youtube_quic` | 5 video conns + **16 downloads** (0.1–12.5 Mbit/s) | 1.6 → 1.34 | 720p, buffer ~110 s | 14 % |

Both YouTube runs had one stall at startup (YouTube's player error, before the load began), not
congestion. Memory stayed at 38–42 MB for Twitch and 46–49 MB for YouTube with 32 downloads.

**Where the Video tier's bandwidth went (5B).** The marking counter after the run read **16.3 GB**
(10.9 M packets). Twitch carried about 0.5 GB after its tag; the 5 tagged downloads, about 330 Mbit/s
for ~380 s, account for ~15.8 GB. So **~97 % of the prioritized bytes were bulk downloads.** (The
counter wasn't recorded for run 6; from its tags, about 1.3 GB would be expected.)

**Replaying runs 4, 5A and 5B with the cap** reproduced their live tags exactly without it, and with it:
download tags 4 → 0, 6 → 0 (one tiny side connection remained), 5 → 1. The cap was checked on the runs it
was designed for; run 6 is its independent test, and it held (1 download, at 16 Mbit/s).

### Findings

1. **The shaping-rate effect holds for this channel too.** Up/down packets: 0.16 unshaped, 0.21–0.22 at
   540 Mbit, 0.52 at 100 Mbit. At 100 Mbit the video's own label never reached 0.93, so it was never
   tagged, while two downloads were.
2. **Congestion upstream of the router hurts the label too.** Unshaped with the full line busy (run 4),
   the queue builds at the ISP, and the video's confidence dropped (12/32 windows ≥0.93). With the queue
   in the router at 540 Mbit (run 5), its confidence went *up* (0.95–1.00), and it was tagged.
3. **Bulk downloads look like `youtube_tcp` at every load level** (0.94–0.99), and fill the Video tier:
   97 % of the marked bytes in 5B.
4. **The rate cap fixes it on fast lines** (5 download tags → 1), and makes the video's tag earlier, but
   **not on slow links**, where a download's fair share is a video-like rate (16 tagged in 7B).
5. **No measurable benefit from priority, because the video was never short of bandwidth.** On the fast
   line, 16 downloads at ~400 Mbit/s leave each flow ~25 Mbit/s, above Twitch's 9. At 25 Mbit, YouTube
   at 720p needed ~1.3 Mbit/s and got it (buffer full in both runs). Priority only matters when a
   stream's fair share falls below its bitrate.
6. **The strict streak delays Twitch.** Its confidence in quiet conditions hovers around 0.77–0.99, so
   dips below 0.93 kept resetting the streak: tagged at 50–230 s across runs.
7. **CPU scales with the packet rate:** ~3 % at 9 Mbit/s, 14 % at 25 Mbit, 35–42 % at ~95 Mbit/s,
   70–73 % at ~410 Mbit/s, and **over one core (102 % mean, 131 % peak) at ~560 Mbit/s**. (Later runs reached ~790 Mbit/s, with the capture dropping 8–12 % of packets: see `scaling_and_stress_results.md`.)
   At line rate, capture may drop packets, which would itself skew the features.

## 2026-11-21: several streams at once (per-connection classification)

Each video plays in its own headless browser on the Linux box (`--second-url`, `--third-url`, with
`--second-disable-quic` / `--third-disable-quic` to force TCP). All dry runs, no shaping. YouTube is the
113-minute video; Twitch is `hasanabi` (1080p, ~9 Mbit/s).

**Scoring.** A whole window can only carry one label, so each **busy connection-window** (≥0.5 MB) is
scored instead, against the label expected for its transport (`conn_udp_*`, `conn_tcp_*` in the
summary). With two TCP streams, a TCP connection counts as correct if it carries either TCP label, and
the connections are matched to streams by rate (Twitch ~9 Mbit/s, YouTube ~1.2–1.4). The logs hold no
IPs, so this match is inferred; an owner log built from `ss -tunp` on the Linux box (mapping `flow_id` to
its browser) would make it exact (not built).

| Run | Streams | Each video connection's own label | Tags | Whole-window label | Playback | CPU / RSS |
|---|---|---|---|---|---|---|
| 1 (10 min) | YouTube QUIC + YouTube TCP | QUIC `youtube_quic` **58/58**; TCP `youtube_tcp` **60/60** | the 2 videos (60 s, 150 s) | `youtube_quic` 0.93 (0.98 any YouTube), at `frac_udp` 0.50 | both 720p; 5 s startup | 0.9 % / 38 MB |
| 2 (5 min) | YouTube QUIC + Twitch | QUIC **31/31**; Twitch's main **30/31** | the 2 videos (both 60 s) | mostly `twitch` (20/28) | 720p / 1080p | 3.4 % / 39 MB |
| 3 (5 min) | YouTube QUIC + Twitch + 8 light-traffic loops | QUIC **32/32**; Twitch's main **30/30** | the 2 videos (50 s, 110 s) | mostly `twitch` (21/28) | 720p / 1080p, no stalls | 4.2 % / 41 MB |
| 4 (5 min) | YouTube QUIC + YouTube TCP + Twitch | QUIC **16/16**; YouTube TCP **21/24** (3 × `netflix`); Twitch **30/31** | the 3 videos (190 s, 250 s, 150 s), each under its own label | mostly `twitch` (23/28) | QUIC stalled once and reloaded (50 s); TCP 49/58 polls playing; Twitch 58/59 | 3.9 % / 40 MB |

- **Run 1 is the first live result for YouTube over TCP with `final_shape_streaming`:** 1.00 on its own
  connection, next to another stream.
- **Run 3:** 146 other connections (203 connection-windows) were scored, 87 of them at ≥0.93 with a
  streaming label; **0 were tagged** (most lasted a window or two; one lasted the whole run but never
  held ≥0.93 for 5 windows in a row).
- **Run 4:** the two TCP streams kept their own labels side by side (`twitch` at 8.9 Mbit/s,
  `youtube_tcp` at 1.4). Two long-lived small TCP connections (0.05 and 0.24 Mbit/s, likely page
  connections) were mostly labeled `youtube_tcp`, rarely ≥0.93, and were never tagged. The playback
  stalls are most likely YouTube's player or three browsers on one box: the line was unshaped and carried
  only ~12 Mbit/s.

### Findings

1. **Per-connection classification tells simultaneous streams apart**, across transports and across
   services, including two TCP services at once. Every video connection got its own correct label
   (0.88–1.00), and every stream got exactly one priority tag, with nothing else tagged.
2. **The whole-window label can't describe a mix.** It named the heavier service (Twitch) or, for two
   streams of the same service, still the right one (0.93 at half UDP). It is no basis for priority in a
   multi-stream household.
3. **The cost is delay.** The 5-window streak plus reconnects (a reload opens a new connection, which
   starts over) and confidence dips around 0.93 meant 50–250 s before a stream was tagged.
4. **Cost on the router stays small:** under 5 % CPU and ~40 MB for three streams.

## 2026-11-22/23: false-positive baselines (no video)

`--service idle` plays nothing; any tag is a false positive. Dry runs, no shaping.

| Run | Traffic | Per window | Connections scored (≥100 packets) | Tags | CPU / RSS |
|---|---|---|---|---|---|
| Idle, 10 min | the Linux box's own background traffic | ~9 packets, 3 flows | 0 | **0** | 0.1 % / 25 MB |
| Downloads alone, 5 min | 16 multi-server downloads, from 0 s | ~560 Mbit/s (the full line), 12 busy connections | 12 (372 connection-windows; 185 at ≥0.93, all `youtube_tcp`) | **1**: a download at 15.7 Mbit/s, under the cap | **125 %** / 41 MB |
| Internet radio ×2, 10 min | 3 SomaFM 128 kbit/s MP3 streams (`--competing-url`) | ~0.10 MB, ~400 packets, 17 flows | 0 | **0** | 0.4 % / 38–39 MB |

- **Idle:** too little traffic for any connection to be scored, so nothing can be tagged. The window
  labels were arbitrary (`youtube_tcp`, `netflix`, `twitch` at 0.72 mean confidence): the closed-world
  model always names a class, which is harmless here.
- **Downloads alone:** every download's own label was `youtube_tcp`. The cap blocked the fast ones
  (63–156 Mbit/s each), but with 16 sharing the line, four ran at only ~10–12 Mbit/s, under the cap. One
  of those held ≥0.93 for 5 windows and was tagged (at 210 s). Without the cap, comparable runs tagged
  4–6.
- **Radio:** no audio connection reached 100 packets in a window, so none was scored. Only ~0.10 MB per
  window arrived in total, less than one 128 kbit/s stream (~0.16 MB): not all streams may have
  connected (the per-download status lines aren't in the saved log). A low-rate audio stream stays under
  the packet threshold either way. Whether the model treats audio like video is still untested; it
  needs a higher-rate source (e.g., 256 kbit/s streams, or several in parallel) and a check that each
  stream connects.

### The false-positive picture

| Traffic | Connections tagged |
|---|---|
| Idle | 0 |
| Light browsing (8 and 60 loops) | 0 |
| Side connections of video pages | 0–3 per run (tiny; harmless) |
| Low-rate audio | 0 (under the 100-packet threshold) |
| Bulk downloads, with the 25 Mbit/s cap | 1 per 5 min (a download at ~16 Mbit/s) |
| Bulk downloads, without the cap | 4–6 per run |

The one false positive left is a download running at a video-like rate.

## 2026-11-30: does priority give YouTube more bandwidth? (3 A/B pairs, light traffic)

> GRO was back on at the router during these runs (after a reboot on ~2026-11-26; see
> `scaling_and_stress_results.md`). The video is QUIC, which GRO doesn't merge, and only 0–1 windows per
> run had merged packets, so the conclusions stand; the light traffic's TCP statistics were affected.

YouTube over QUIC plus `--light-traffic 16` from the start (`--competing-after 0`), on a link shaped to
**2 Mbit** (`RATE=2Mbit`), 10 minutes per run. YouTube (~1.3 Mbit/s at 720p) plus the 16 loops
(~1.6 Mbit/s) were expected to exceed the link, so priority would have to decide who waits. A = dry run,
B = `--enforce`. Pairs 1–2 ran A then B; pair 3 ran B then A, so drift over the hour doesn't always
favor one side. `light_requests_completed` (new in the summary) counts the background requests finished.

| Pair | Side | Video tagged | False tags | Not playing | Mean resolution | Reached 480p | Light requests | Video Mbit/s while buffering | Everything on the link |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | A | 240 s | 0 | 77 s | 368p | 340 s | 1,489 | 1.06 | 1.83 Mbit/s |
| 1 | **B** | 170 s | 0 | 41 s | 415p | 240 s | 1,384 | 1.17 | 1.77 |
| 2 | A | 110 s | 0 | 5 s | 476p | 80 s | 1,440 | 1.12 | 1.81 |
| 2 | **B** | 90 s | 0 | 41 s | 398p | 50 s | 1,454 | 0.89 | 1.79 |
| 3 | A | 80 s | 0 | 5 s | 476p | 80 s | 1,461 | 1.10 | 1.80 |
| 3 | **B** | 100 s | 0 | 5 s | 480p | 50 s | 1,494 | 1.16 | 1.80 |

**Marking counters after each B:** 30.8 MB (24,586 packets), 38.7 MB (30,128), 44.9 MB (35,520). Only
YouTube's QUIC connections were tagged, so all of it was video. In pair 1, the counter is about two
thirds of the video's bytes after its first tag: the rest arrived on a replacement QUIC connection
before that one finished its own 5-window streak.

**B minus A:** light requests −7 %, +1 %, +2 %; time not playing −36 s, +36 s, 0 s; video while
buffering higher, lower, higher. The stalls in both A and B were YouTube's player errors (the video got
0 bytes while the light traffic still had room), not congestion. B reached 480p sooner in all three
pairs, but in pairs 2 and 3 it did so at 50 s, before its video was tagged (90 s, 100 s), so not because
of priority.

### Findings

1. **The mechanism is right every time:** the video tagged under its own label in all 6 runs, 0 false
   tags, and only video in the Video tier.
2. **No consistent benefit.** Pair 1's improvement (−7 % light requests, 36 s less stalling) didn't
   repeat; across the three pairs, B and A are within run-to-run noise.
3. **Why: the link was never actually full.** Everything together averaged ~1.8 of the 2 Mbit in every
   run. The light loops fetch then pause, using ~1.0–1.1 Mbit/s either way, and YouTube adapted to 480p
   (~0.7 Mbit/s once buffered). With no queue building, `cake` had nothing to reorder.
4. **For the thesis:** light background traffic doesn't contend with an adaptive player hard enough for
   priority to matter. Priority matters under sustained contention, i.e. bulk transfers, which is where
   the classifier confuses downloads with video.

## 2026-12-01: a full link with load that can't be tagged

`src/live_capture/run_qos_benefit.sh`. Earlier benefit tests were spoiled because the competing
downloads got tagged too (squeezed to video-like rates, they read as `youtube_tcp`) and because shaping
distorted Twitch's label. This design avoids both:
- **the video is YouTube over QUIC**, whose label holds under shaping;
- **the load is 16 bulk downloads from Ookla speed-test servers on port 8080**, which `live-router` never
  tags (it only considers 443/80), so the Video tier holds only the video;
- **the link is shaped to 20 Mbit:** 17 flows leave ~1.2 Mbit/s each, below what YouTube wants at 720p.

Four 12-minute runs, A B B A (A = dry run, B = `--enforce`), downloads from ~70 s, GRO off, tagging rule
"5 of 8 at ≥0.93, ≥0.3 MB". Raw files at `ec4e888`.

| Run | Video tagged | Downloads | Video while loaded | What the viewer got |
|---|---:|---:|---:|---|
| A1 (no priority) | 220 s | ~20 Mbit/s | 0.37 Mbit/s | startup errors, 3 reloads, then **no video at all for the last ~7 minutes** |
| B1 (priority) | 330 s | ~20 Mbit/s | 1.15 Mbit/s | the same startup errors and reloads; **once tagged, 720p for the rest of the run**, buffer up to ~115 s |
| **B2 (priority)** | **50 s** (before the load) | ~20 Mbit/s | 1.06 Mbit/s | **720p throughout, 0 s stalled, buffer ~112 s** |
| A2 (no priority) | 410 s | ~20 Mbit/s | 0.85 Mbit/s | startup errors and reloads, then **480p**, buffer filling only late |

- **Priority made a visible difference.** The cleanest case is B2, tagged before the downloads began: it
  played as if they weren't there, while both unprioritized runs failed (stopped entirely, or 480p).
- **The design held:** only YouTube's QUIC connection was tagged, in all four runs; no download could be.
  The Video tier carried 61.7 MB (B1) and 96.1 MB (B2), all video.
- **A starved video struggles to earn priority.** A1, B1 and A2 hit YouTube's usual startup error (~50 s,
  before the load), and the reloads opened new connections under load. A new connection needs 5 windows
  of ≥0.3 MB at ≥0.93 before it is tagged, but a video squeezed to ~1 Mbit/s carries little per window,
  so qualifying took minutes (B1: 330 s). Priority helps most when it is granted before congestion: a
  limitation of the minimum-volume rule.
- **Caveats:** two pairs; the startup errors confound A1, B1 and A2. The direction is consistent and the
  difference is large (720p and smooth vs. stopped or 480p), but it needs more pairs, with the load
  starting after the video's startup.
- `live-router`: ~12 % CPU, 0 drops, 0 merged packets.

### Round 2: load from 120 s, after the video's startup (`666002a`)

`COMPETING_AFTER=120 ORDER="B A A B"`. No startup errors or reloads in any run.

| Run | Video tagged | Video while loaded | Viewer while loaded |
|---|---:|---:|---|
| B1 (priority) | 52 s | 1.02 Mbit/s | 720p, 0 s stalled, buffer ~113 s |
| A1 (no priority) | 51 s | 1.07 Mbit/s | 720p, 0 s stalled, buffer ~113 s |
| A2 (no priority) | 51 s | 1.05 Mbit/s | 720p, 0 s stalled, buffer ~113 s |
| B2 (priority) | 52 s | 0.62 Mbit/s | 480p (YouTube's choice in its first seconds, before the load), 0 s stalled, buffer ~121 s |

Marking counters: 92.1 MB (B1), 55.2 MB (B2). Downloads ~19.6–20.0 Mbit/s throughout; 0 drops; ~11 % CPU.

**No difference.** By 120 s YouTube had buffered ~110 s ahead and from then on fetched only at playback
speed, ~1 Mbit/s at 720p for this video, which its fair share of the full link (~1.2 Mbit/s with 17
flows) already covers. Priority had nothing to add.

**What the two rounds together show:** the benefit in round 1 appeared only when the video had to
**(re)buffer while the link was full** (startup errors and reloads under load). Without priority that
recovery failed (A1 never played again, A2 fell to 480p); with priority B1 recovered to 720p once
tagged. In steady playback with a full buffer, the video doesn't need priority. So priority matters when
a stream must fill its buffer quickly under congestion: startup, seeking, switching videos. The next test
targets exactly that (`BEHAVIOR` in `run_qos_benefit.sh`: skip ahead and switch videos while loaded).

### Round 3: re-buffering on purpose while the link is full (`eaac55f`)

`COMPETING_AFTER=120 ORDER="A B B A" BEHAVIOR="300:seek:900,480:switch:<Big Buck Bunny>"`: at 300 s the
viewer skips 15 minutes ahead (a full re-buffer under load), at 480 s switches video (a fresh start under
load).

| Run | Resumed after the skip | Next 2 min | Resumed after the switch | Next 2 min |
|---|---:|---|---:|---|
| A1 (no priority) | 25 s | 720p, 0 s stalled | 22 s | 720p, 30 s stalled |
| B1 (priority) | 10 s | 720p, 10 s stalled | 14 s | 720p, 5 s stalled |
| B2 (priority) | 36 s | 720p, 5 s stalled | 117 s (stall + reload) | 15 s stalled |
| A2 (no priority) | 10 s | 720p, 0 s stalled | 16 s | 720p, 5 s stalled |

Marking counters: 90.4 MB (B1), 115.7 MB (B2), all video; the tag carried across the skip and the
switch (one QUIC connection), and in B1 a reload's old connection was released (idle) and the new one
tagged. YouTube's startup error and a reload hit A1 and B1 before the load began.

- **No consistent difference:** the fastest and slowest recoveries are split between A and B; the worst
  (B2's switch) had priority and was a player error plus reload.
- **Why: YouTube over QUIC re-buffers at 2–6 Mbit/s even without priority**, far above its ~1.2 Mbit/s
  fair share. When it needs data it grabs bandwidth aggressively and wins bursts against 16 TCP
  downloads on its own.
- **Round 1 revisited:** its dramatic difference (A1's video stopping entirely) most likely owed more to
  YouTube's startup errors than to priority.

**Across 6 pairs with YouTube over QUIC:** priority was applied correctly and only to video, but gave no
consistent, measurable benefit, in steady playback or when re-buffering: QUIC competes well enough on
its own. A TCP video (Twitch) competes with the TCP downloads on equal terms and is the remaining test
(`SERVICE=twitch` in `run_qos_benefit.sh`).

### Round 4: a TCP video — Twitch (2026-12-02, `d56dc38`)

`SERVICE=twitch VIDEO_URL=https://www.twitch.tv/tfue COMPETING_AFTER=120 ORDER="A B B A"`, quality on
auto. Same 20 Mbit link and 16 port-8080 downloads. The stream's own label read `youtube_tcp` (the
shaping effect on Twitch's features) but it was tagged as streaming in every run, and nothing else was.

**Pair 1, Twitch at 1080p (~7–8 Mbit/s before the load):**

| | A1 (no priority) | B1 (priority) |
|---|---|---|
| Stream tagged | 80 s | 120 s, just before the load |
| Stream while loaded | fell to ~1.7 Mbit/s | **held ~7.5–8.5 Mbit/s** |
| Resolution while loaded | 1080p → 720p → 160p → **480p** | **1080p throughout** |
| Downloads | 17.4 Mbit/s | 12.8 Mbit/s |
| Video-tier counter | – | 569 MB, all the stream |

**The clearest priority effect measured:** without priority the stream was squeezed to 480p; with it,
1080p held and the downloads gave way.

**Pair 2:** both runs dropped from 1080p to 720p at ~80 s, *before* the load, at the same moment (the
broadcast's output changed, not the network). At 720p (~3.9 Mbit/s) the stream held 720p with 0 s
stalled in both, with or without priority (Video-tier counter 276 MB in B2).

- **Priority helps a TCP video whose bitrate is well above what it can win in the full queue.** At
  ~8 Mbit/s the difference was 1080p vs. 480p; at ~3.9 Mbit/s the stream got enough without it (a stream
  fetching segments in bursts wins more than an equal 1/17 share in this single queue).
- `live-router`: tagging correct in all four runs, 0 merged packets.

**Confirmation, quality forced to source** (`TWITCH_QUALITY=chunked`, `ORDER="B A A B"`, `e2e1bab`). The
forced setting only sets the player's starting rendition; it still stepped down under pressure, so the
share of time at 1080p is the measure.

| Run | Stream tagged | Stream while loaded | Time at 1080p while loaded |
|---|---|---:|---:|
| Round 4 B1 (priority) | 120 s | ~8 Mbit/s | **100 %** |
| Confirm B1 (priority) | 50 s | 7.0 Mbit/s | **100 %**, 0 s stalled |
| Confirm A1 (no priority) | – | 6.7 Mbit/s | 78 % (dips to 720p) |
| Confirm A2 (no priority) | – | 6.3 Mbit/s | 67 % (dips to 720p/480p/360p) |
| Round 4 A1 (no priority) | – | 1.7 Mbit/s | ~25 % (fell to 480p and stayed) |
| Confirm B2 (priority) | **180 s** (new connection at ~130 s) | 4.0 Mbit/s | 15 % (stuck at 720p) |

Video-tier counters: 603 MB (Confirm B1), 264 MB (Confirm B2), matching the stream's traffic.

- **Tagged before the link fills, priority held 1080p:** 2 of 2 runs at 100 %, with the downloads giving
  way.
- **Without priority the stream always lost some quality,** from brief dips (78 %, 67 % at 1080p) to a
  collapse to 480p. Twitch over TCP wins a fair amount on its own (6.3–6.7 Mbit/s in two runs), but not
  reliably.
- **A reconnect under load defeats it (Confirm B2):** Twitch opened a new connection just as the
  downloads started; the new connection needed 5 qualifying windows (until 180 s) to be tagged, the
  player dropped to 720p in that gap, and it stayed at 720p after priority took effect. The qualifying
  period leaves a new connection unprotected for ~50 s, and the player's downgrade outlasts it.

**Overall (4 Twitch pairs):** priority clearly helps a high-bitrate TCP stream keep its quality on a full
link, as long as its connection is tagged before the congestion starts.

## Open questions (for the professor)

- **False positives on bulk downloads:** (a) accept and state as a limitation, (b) add a heuristic such
  as "one stream per device" (a device with a tagged QUIC YouTube connection doesn't also get TCP
  connections tagged as `youtube_tcp`/`netflix`; it would have blocked every download tag in run 3, but
  it is tuned on run 3), or (c) future work: an "other/bulk" class (open-set classification).
- **Reconnections:** let a new connection inherit priority faster (e.g., 1 confident window) when the
  device already has a tagged connection with the same label and transport.
- **Does priority help? (2026-12-01/02):** with untaggable port-8080 load filling a 20 Mbit link: for
  **Twitch at 1080p (~8 Mbit/s, TCP), yes**: tagged before the load, it kept 1080p 100 % of the time
  (2 of 2 runs); unprioritized it lost quality in every run (67–78 % at 1080p, once down to 480p). A
  reconnect under load left it untagged ~50 s and the player stayed at 720p. At ~3.9 Mbit/s (Twitch 720p) and for
  YouTube over QUIC (~1 Mbit/s, 6 pairs) there was no consistent benefit: those streams got what they
  needed without it. Earlier: none on a fast line with downloads, or at 2 Mbit with light traffic. A visible benefit needs a stream's fair share below its bitrate (e.g., YouTube 720p at ~1.3 Mbit/s
  against 32 downloads at `RATE=8Mbit`, ~0.5 Mbit/s per flow). But there, downloads are slow enough to
  pass the rate cap and get tagged too. Is "priority wasn't needed on a fast line, and can't separate
  video from downloads on a slow one" an acceptable conclusion?
- **Faster tagging for real streams:** the streak is tuned to keep downloads out, and takes 1–4 minutes
  on reloads and confidence dips. A shorter streak once a device already has a tagged stream, or
  "5 of the last 8 windows", would trade some of that safety back.
- **Netflix and Amazon:** need a login and DRM (Widevine), which the headless Chromium likely lacks.
- **Shaping rate in experiments:** congestion forced with a low rate (12 Mbit) changes the TCP
  traffic the classifier sees. Realistic rates (~90–95 % of the line) don't. Forcing congestion with
  load instead of a low rate avoids the artifact.
- Fair queuing (normal `cake`, `fq_codel`) also protects a light video flow without any classifier; a
  reviewer may ask about it.

## Reproduce

```bash
# Mac, repo root
MODEL=XGBoostModels/10s_no_applayer/final_shape_streaming.json ./deploy_router.sh   # also copies qos.sh

# Router setup (test runs only), from the Linux box
ssh root@192.168.1.1 'RATE=5Mbit sh /root/csc5991/qos.sh up'

# Linux box, ~/CSC-5991: A (dry run), then B (add --enforce)
python src/live_capture/stream_and_check.py --service youtube --url 'https://www.youtube.com/watch?v=0xhzwDXfLds' \
  --minutes 10 --router root@192.168.1.1 --model model/final_shape_streaming.json \
  --light-traffic 8 --competing-after 0            # or: --competing-downloads 16 [--competing-after 180]

ssh root@192.168.1.1 'nft list chain inet csc5991 forward_mark'   # bytes marked AF41 after B
                                                                  # (counts since the last qos.sh up)
ssh root@192.168.1.1 'sh /root/csc5991/qos.sh down'
```
