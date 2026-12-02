# Scaling, stress and robustness tests on the router — 2026-11-30 / 12-01

How far the per-connection classifier and `live-router` go: more video streams, one stream against more
and more background traffic, many kinds of content, a viewer who pauses and switches, and long runs. All
runs use `final_shape_streaming`, no shaping (`qos.sh down`), and priority as a dry run (tagging
decisions logged, nothing marked).

> **GRO was on for part of these runs.** The router had rebooted on ~2026-11-26, and GRO (which merges
> TCP packets before capture; it must be off, and turns back on at every reboot) was on until 20:25 on
> 2026-11-30. QUIC (UDP) isn't merged, so the YouTube-over-QUIC results are unaffected. **TCP-heavy runs
> before 20:25 are not valid:** download statistics, Twitch / YouTube-over-TCP labels, and the
> line-rate CPU and drop numbers. Those runs were redone with GRO off (section 6), and the invalid numbers
> are marked below. See section 5 for how it showed up.

Raw files were deleted after this summary. They are in git history: scaling and stress at `9ba043e`,
the capture-fix rerun at `5e05ae5`, content variety at `13c9658`, the first soak at `b9ade74`, the
behavior run and first Twitch check at `9d8d63d`, the GRO-off Twitch check and redo runs at `f9768d7`, and the leak-fix soak at `57afdf9`
(`live_runs/eval_*_20261130_*` and the `.log` files).

## 1. More streams: 1 → 10 YouTube streams, nothing else (valid: QUIC)

`--streams N` plays N copies of the 113-minute video (`0xhzwDXfLds`), each in its own headless browser
on the Linux box, started 5 s apart. 5 minutes per step.

| Streams | All started? | Busy video connections' own label | Tags | Whole-window accuracy | Traffic | `live-router` CPU | RAM |
|---:|---|---|---:|---:|---:|---:|---:|
| 1 | ✅ | `youtube_quic` 100 %, all ≥0.93 | 2 | 0.96 | 1.3 Mbit/s | 0.7 % | 38.3 MB |
| 2 | ✅ | 100 % | 2 | 1.00 | 2.8 | 1.0 % | 39.0 MB |
| 4 | ✅ | 100 % | 5 | 1.00 | 5.2 | 1.8 % | 39.5 MB |
| 6 | ✅ | 100 % | 6 | 1.00 | 8.5 | 2.7 % | 41.0 MB |
| 8 | ✅ | 100 % | 10 | 1.00 | 10.2 | 3.3 % | 42.2 MB |
| 10 | ✅ | 100 % | 11 | 1.00 | 13.9 | 4.3 % | 43.4 MB |

- **Every busy video connection got its own correct label at ≥0.93, at every step,** and every tag was
  `youtube_quic`: no false tags. Tags slightly exceed the stream count because a reload or a connection
  switch opens a new connection, which is tagged in its turn.
- **Cost grows linearly and stays small:** about +0.4 % of one core and +0.5 MB per stream.
- **YouTube didn't block 10 simultaneous sessions** from one address. A few reloads per run, mostly at
  startup.

## 2. Many kinds of content (valid: QUIC)

`src/live_capture/run_content_variety.sh`: 10 YouTube videos, 4 minutes each.

| Video | Kind | Bitrate | Video connection's own label | Tagged | Whole-window accuracy |
|---|---|---:|---|---:|---:|
| Big Buck Bunny | 60fps animation | 1.5 Mbit/s | `youtube_quic` 17/17 | 121 s | 0.78 |
| Tears of Steel | live-action VFX | 1.1 | 18/18 | 180 s | 0.79 |
| Cosmos Laundromat | animation | 1.5 | 20/20 | 191 s | 0.73 |
| Costa Rica in 4K | nature, detailed | 2.2 | 18/18 | 222 s | 0.88 |
| Rick Astley | music video | 0.6 | 10/10 | 50 s | 0.64 |
| Gangnam Style | music, fast cuts | 1.4 | 12/12 | 50 s | 0.68 |
| Despacito | music video | 1.7 | 19/19 | 204 s | 0.76 |
| 3Blue1Brown | lecture, mostly static | 0.8 | 23/23 | 51 s | 1.00 |
| Lofi Girl | live stream, near-static | 0.9 | 26/26 | 51 s | 1.00 |
| Sky News | live stream, news | 1.6 | 14/14 | 64 s | 0.68 |

- **Every busy video connection, in all 10 videos, was labeled `youtube_quic` at ≥0.93,** with exactly
  one tag per video and no false tags. Live streams, very low bitrates and detailed 4K content all work:
  the result isn't specific to the one test video.
- **The whole-window label was weaker (0.64–0.88)** than on the long test video. The wrong windows had a
  lower UDP share: the page's own TCP traffic (thumbnails, recommendations, ads) weighs more in short
  runs. (GRO was on, so those TCP side flows were merged; the per-connection label is unaffected.)
- **Late tags (120–220 s) followed playback trouble** (40–86 s not playing at startup, then a reload and
  a new connection). With a clean start, the tag came at 50 s, the earliest the streak allows.

## 3. A viewer who pauses, skips and switches (valid: QUIC)

`--behavior default` on the 113-minute video, 10 minutes: pause for 150 s at 90 s, resume, skip ahead
10 minutes at 330 s, switch to Big Buck Bunny in the same tab at 450 s.

| Phase | Video connection (`youtube_quic` 1.00 every window) | Priority |
|---|---|---|
| Playing | 1–2.4 MB per window | tagged at 54 s |
| **Paused 150 s** | kept downloading 0.2–1.2 MB per window (YouTube buffers ahead while paused) | stayed on: never idle |
| Resumed | normal | stayed on |
| **Skipped ahead** | re-buffering burst on the **same connection** | stayed on |
| **Switched video** | the new video came over the **same connection** | stayed on, no re-tag |

One QUIC connection carried the whole session, so priority never lapsed. Restarting a video in a
**fresh browser** (what the eval script does when a video ends) opens new connections and costs a new
5-window streak; real viewing in one tab doesn't. An idle release would need a pause long enough for the
player's buffer to fill.

## 4. One stream against more and more background traffic

YouTube plays alone for 60 s, then the background starts: bulk downloads (`--competing-downloads`, over
6 speed-test servers) or many small requests (`--light-traffic`). `capture_drops` in the perf file
counts packets the kernel dropped from `live-router`'s capture socket.

### First pass (GRO on: download and CPU/drop numbers invalid)

| Background | Video's own label | Downloads tagged | CPU | RAM | Tracked connections | Drops |
|---|---|---:|---:|---:|---:|---:|
| nothing | 29/29 | – | 0.7 % | 38.7 MB | 97 | 1.6 % (bursts) |
| 2 / 4 downloads | 25/25, 28/28 | 0 | *35–38 %* | 39 MB | 67–98 | *0.9–1.3 %* |
| 8 / 16 downloads | 26/26, 30/30 | 0 | *79–90 %* | 39–41 MB | 76–489 | *8–12 %* |
| 60 / 120 / 200 light loops | all correct | – | *5–15 %* | 61 / 81 / 120 MB | 4,799 / 9,057 / 14,268 | 1.3–3.2 % |

Still valid from this pass: the video's (QUIC) label held at every load; memory grows ~5.7 KB per
tracked connection under churn (61 → 120 MB from 60 → 200 loops), with the router at ~96 MB used of
~986 MB overall; the burst and startup drops at low load (below).

### Capture fixes

- **Startup:** every run lost ~5,000–8,000 packets in window 0, because the capture socket opened before
  the model loaded. Now it opens after.
- **Bursts:** the default socket buffer (~200 KB, ~150 full-size packets) overflowed in gigabit bursts,
  losing 1–3 % even at a few Mbit/s average. `-capture-buffer-mb` (default 8) raises it with
  `SO_RCVBUFFORCE` (root; `pcapgo.EthernetHandle`'s socket is reached by reflection, since gopacket's
  ring-buffer `afpacket` needs cgo). `live-router` prints the granted size at startup (`16.0 MB`,
  Linux reports double).
- With the fixes, at idle: **0 drops** (was 1.6 % plus the window-0 loss). The line-rate figures from that
  rerun (0.0004–0.21 % at "~880–910 Mbit/s", 70–90 % CPU) were measured **with GRO on** and are
  superseded by section 6.

## 5. How GRO showed up

- The 90-minute soak (GRO on): Twitch's single connection was labeled `youtube_tcp`/`netflix` in every
  window for 90 minutes (never `twitch`, mean confidence 0.76) and was never tagged.
- A 5-minute Twitch check right after: still `youtube_tcp` 31/31, with an **average downloaded packet of
  3,740 B**, impossible for Ethernet (≤1,514 B). `ethtool -k` showed GRO on for `eth1` and `lan2`;
  router uptime 3 days 23 h.
- The eval script had been counting `windows_with_packets_over_1514B` all along: 538 of 541 in the soak,
  ~24 of 31 in each download run, 0–10 in the QUIC runs. It now prints `⚠ MERGED PACKETS` on every
  affected window and a banner with the fix, and `run_gro_redo.sh` refuses to start with GRO on.

| Twitch (hasanabi), 5 min | GRO on | **GRO off** |
|---|---:|---:|
| Windows with merged packets | 28 of 31 | **0** |
| Average download packet | 3,740 B | **1,366 B** |
| Upload/download packets | 0.45 | **0.15** |
| Whole-window accuracy | 0.14 (`netflix`) | **0.96** (`twitch` 27/28) |
| Twitch connection's own label | `youtube_tcp` 31/31 | **`twitch` 30/31** |

## 6. Redone with GRO off (`src/live_capture/run_gro_redo.sh`)

### Line-rate load: the real cost

| Background | Traffic | Packets/s | `live-router` CPU (mean / peak) | RAM | Capture drops (worst window) | Video's own label | Downloads tagged |
|---|---:|---:|---:|---:|---:|---|---:|
| nothing | ~1 Mbit/s | 82 | 0.3 / 0.7 % | 37.9 MB | **0** | 31/31 | – |
| 8 downloads | **~680 Mbit/s** | **~69,000** | **156 / 161 %** | 39.0 MB | **2.4 %** (5.2 %) | 24/24 | 0 |
| 16 downloads | **~660 Mbit/s** | **~67,000** | **151 / 156 %** | 43.2 MB | **1.6 %** (5.4 %) | 21/21 | 1 (13.7 Mbit/s, under the cap) |

- **With real (unmerged) packets, the router works much harder:** ~67–69k packets/s needs **~1.5 of its
  4 cores** for `live-router`, and ~2 % of packets are still missed. The GRO-on figures (70–90 % CPU,
  ≤0.2 % drops) undercounted the packets by merging them.
- **~670 Mbit/s is the realistic ceiling here:** with GRO off the router also forwards every packet
  individually.
- **The classifier still held:** the video was recognized in every busy window. One download, slowed to
  13.7 Mbit/s, passed the cap and was tagged (the known weakness).

### 60-minute household soak

YouTube over QUIC (113-minute video) + YouTube over TCP (Big Buck Bunny, restarted in a fresh browser
each time it ends) + Twitch (hasanabi) + 8 light-traffic loops.

| Stream | Its own label | Tagged |
|---|---|---|
| Twitch (one connection, 9.1 Mbit/s, all hour) | **`twitch` 301/303** (294 ≥0.93) | at 60 s, kept all hour |
| YouTube QUIC (3 connections as YouTube rotated) | **`youtube_quic` 346/346** | each connection as it appeared |
| YouTube TCP | `youtube_tcp` on its busy connections | at 50 s and 3,190 s; some loops between untagged (fresh-browser restarts) |
| Side connections (one small one all hour, others) | mostly `youtube_tcp`, rarely ≥0.93 | never |

- Playback smooth (YouTube TCP 720p in 712/718 polls, Twitch 1080p in 692/706); `live-router` 4.2 %
  CPU, **0 drops**, 44.8 MB at the end.
- **Memory leak:** RSS 37.7 → 44.8 MB, with the tracked-flow count rising linearly (108 → 8,934): the
  window statistics remembered every connection ever seen (~250 B each), so memory would grow without
  bound over days. **Fixed afterwards** with `-flow-idle-evict` (default 10 min): idle flows are
  forgotten at window close. Checked offline on the 7 recorded sessions with `live-router`'s settings
  (10 min, port-based direction): all 394 windows identical (those sessions are ~10 minutes, so this
  mainly shows it doesn't disturb anything). Measured live in the next soak (below).

### 60-minute soak with the leak fix

Same mix, `live-router` with `-flow-idle-evict 10m`, GRO off (0 merged packets).

| Every 5 min | 0 | 5 | 10 | 15 | 20 | … | 60 |
|---|---:|---:|---:|---:|---:|---|---:|
| Tracked connections | 66 | 760 | 1,506 | 1,568 | 1,561 | ~1,530–1,590 | 1,537 |
| `live-router` RAM (MB) | 38.4 | 41.1 | 41.3 | 41.3 | 42.3 | ~41.4–42.7 | 42.1 |

- **The leak is fixed:** the connection count levels off at ~1,550 once the 10-minute timeout starts
  forgetting connections (the previous soak climbed to 8,934), and memory is flat at ~41–43 MB.
  2.5 % CPU, 28 dropped packets in the hour.

| Stream | Main connection | Own label | Tagged |
|---|---|---|---|
| YouTube QUIC | one connection all hour, 0.6 Mbit/s | `youtube_quic` 360/360 | at 50 s, all hour |
| **Twitch, at 720p this time** | one connection all hour, **3.6 Mbit/s** | **`youtube_tcp` 358/358**, all ≥0.93 | at 50 s, as `youtube_tcp` |
| YouTube TCP | first loop's connection, 34 windows | `youtube_tcp`, 14 at ≥0.93 | not tagged; later loops' fetches indistinguishable from the light-traffic connections in the logs |

- **Twitch at lower quality looks like YouTube over TCP.** At 1080p (~9 Mbit/s) its connection is
  `twitch` (301/303 in the previous soak); at 720p (3.6 Mbit/s) it was `youtube_tcp` in every window, at
  high confidence. An earlier Twitch run showed the same flip when the stream carried less data. The
  model leans on bitrate to tell the TCP services apart. Priority was unaffected: the connection was
  tagged in 50 s and kept it all hour, under the wrong service name.
- YouTube TCP went mostly untagged again because the harness restarts it in a fresh browser (new
  connections each loop). An owner log from `ss -tunp` on the Linux box (`flow_id` → browser) would
  attribute connections exactly; not built.

## 7. Twitch quality sweep (2026-12-01, GRO off)

`src/live_capture/run_twitch_quality.sh`: one channel (twitch.tv/nickeh30), forced to each quality with
`--twitch-quality` (sets the player's remembered choice in localStorage; checked beforehand: 160p and
480p held from the first second, while auto picked 720p in the headless browser), 5 minutes each,
unshaped dry runs. Every run played the requested resolution. Raw files at `0426ae4`.

| Quality | Bitrate | Twitch connection's own label | ≥0.93 | Tagged as | Whole-window accuracy |
|---|---:|---|---:|---|---:|
| 160p30 | 0.28 Mbit/s | `youtube_tcp` 29/29 | 29 | `youtube_tcp` (50 s) | 0.86 |
| 360p30 | 0.70 | `youtube_tcp` 30/30 | 30 | `youtube_tcp` (50 s) | 0.39 |
| 480p30 | 1.43 | `youtube_tcp` 30/30 | 30 | `youtube_tcp` (50 s) | 0.50 |
| 720p30 | 3.45 | **`twitch` 29/30** | 26 | `twitch` (60 s) | 0.89 |
| 720p60 | 3.44 | **`twitch` 28/29** | 27 | `twitch` (50 s) | 0.93 |
| source (1080p) | 8.34 | **`twitch` 29/30** | 30 | `twitch` (60 s) | 0.89 |

- **A sharp flip with bitrate:** at ≤480p (≤1.4 Mbit/s) Twitch is read as `youtube_tcp` in every window,
  confidently; at ≥720p (≥3.4 Mbit/s) it is `twitch`. On this channel the threshold is between 1.4 and
  3.4 Mbit/s.
- **The same flip on a second channel** (twitch.tv/hasanabi, `0426ae4`→`f45f359`; one run crashed on a
  localStorage error and was rerun after adding retries):

  | Quality | Bitrate | hasanabi's own label | ≥0.93 | Tagged |
  |---|---:|---|---:|---|
  | 160p / 360p / 480p | 0.32 / 0.76 / 1.55 Mbit/s | `youtube_tcp` 30/30 each | 26–30 | as `youtube_tcp`, 50–60 s |
  | 720p30 | 3.65 | `twitch` 29/30 | **16** | **not tagged** |
  | 720p60 | 3.65 | `twitch` 29/30 | **9** | **not tagged** |
  | source (1080p) | 8.88 | `twitch` 29/30 | 30 | as `twitch`, 50 s |

  So the flip point (between ~1.5 and ~3.5 Mbit/s) is **not** channel-specific. The leak-fix soak's
  hasanabi-at-720p reading as `youtube_tcp` came from something in that run (the mix with other streams,
  or that broadcast), not from the channel.
- **A correctly recognized stream can go untagged:** at 720p, hasanabi's confidence hovered just under
  0.93 (16 and 9 windows above it), never 5 in a row, so it got no priority in 5 minutes. See section 8.
- **Priority worked at every quality** (tagged at 50–60 s), under the right service name only from 720p.
- **A small false tag in 5 of 6 runs:** a tiny UDP connection appearing 2.5–4 minutes in (~0.05 MB and
  ~120–190 packets per window, ~40 kbit/s; likely a page connection, not video) was labeled
  `youtube_quic` and passed the streak: just over the 100-packet threshold, with almost no data. The
  lowest real video here (160p) carries ~0.35 MB per window, so a minimum volume of ~0.2 MB per window
  would separate them (not yet built; to be checked by replaying all recorded runs first).

## 8. Replaying candidate tagging rules over every recorded run (offline)

`src/scripts/replay_tagging_rules.py` recovers every `_flows.csv` ever committed (90 runs), replays
`live-router`'s per-connection rule and variants, and scores them against what each run played:
53 usable runs, 5.4 hours (17 GRO-affected and 12 ambiguous mixes excluded). **Sustained streams** are
video connections with ≥6 scored windows (62); shorter ones (29, mostly startup or replacement QUIC
connections) can't build a 5-window streak by construction and are counted separately.

| Rule | Sustained streams tagged | Median / p90 delay | Short conns tagged | False: tiny page conns | False: other | False: slow downloads |
|---|---:|---:|---:|---:|---:|---:|
| **live: 5 in a row @0.93** | 58/62 (94 %) | 40 / 50 s | 5/29 | 6 | 1 | 27 |
| 5 in a row @0.90 | 58/62 | 40 / 50 s | 5/29 | 7 | 1 | 38 |
| 5 of 8 @0.93 | 59/62 | 40 / 54 s | 5/29 | 8 | 1 | 36 |
| 5 of 8 @0.90 | 60/62 | 40 / 53 s | 5/29 | 8 | 1 | 47 |
| live + min 0.2 MB/window | 57/62 | 40 / 50 s | 3/29 | **0** | **0** | 23 |
| **5 of 8 @0.93 + min 0.2 MB** | **59/62 (95 %)** | 40 / 54 s | 3/29 | **0** | **0** | 30 |
| 5 of 8 @0.90 + min 0.2 MB | 60/62 | 40 / 53 s | 3/29 | 0 | 0 | 42 |
| 4 of 6 @0.93 + min 0.2 MB | 60/62 | 30 / 61 s | 13/29 | 0 | 8 | 34 |
| 4 of 6 @0.90 + min 0.2 MB | 60/62 | 30 / 42 s | 13/29 | 0 | 8 | 46 |

- **The streams the live rule misses:** two Twitch runs under heavy shaping (12 and 100 Mbit; the shaper
  distorts the features) and the two hasanabi-720p runs (confidence just under 0.93).
- **A minimum volume of 0.2 MB per window removes every tiny/other false tag** (the Twitch-page UDP
  connections, ~0.05 MB/window). Alone it costs one YouTube stream that fetched little per window once
  buffered (median 0.46 MB, some windows 0.09); "5 of the last 8" recovers it (tagged at 120 s).
- **"5 of 8 @0.93 + min 0.2 MB"** tags one more sustained stream than the live rule (hasanabi 720p30, at
  190 s), with **no tiny or other false tags**, at the cost of 3 more slow-download tags (30 vs. 27).
- **Lowering the confidence or loosening the window always adds slow-download tags.** All of those come
  from two shaped runs (5 and 25 Mbit with 16–32 downloads), where downloads crawl at video-like rates:
  the known closed-world weakness, which no streak rule removes.
- **Adopted as `live-router`'s default on 2026-12-01** (`-priority-streak 5 -priority-streak-of 8
  -priority-min-mb 0.2`): "5 of the last 8 scored windows at ≥0.93, each with ≥0.2 MB". It was chosen on
  these recorded runs, so it needed live runs it wasn't tuned on (below).

### Validation, and a second step to 0.3 MB

**Round 1: hasanabi sweep with the 0.2 MB rule live** (`c41aa95`). The 720p30 stream the old rule
missed was tagged (at 110 s), but a long-running Twitch page connection (chat/emotes, ~0.1–0.8 MB per
window, labeled `youtube_tcp`) was tagged in 3 of 6 runs: it cleared 0.2 MB often enough to reach
5 of 8. 720p60 was still missed (confidence mostly 0.80–0.90).

The replay tool's ground truth then counted Twitch-run connections only if they were under 2 MB in
total, which missed such long-running page connections; it now also counts any non-stream connection
averaging <1 MB per window as non-video. Rescored over every recorded run including round 1
(58 runs, 5.9 h):

| Rule | Streams tagged | Page/other false tags | Tiny false tags | Slow-download tags |
|---|---:|---:|---:|---:|
| old: 5 in a row @0.93 | 60/65 | 9 | 8 | 27 |
| 5 of 8 @0.93, ≥0.2 MB (round 1) | 61/65 | 10 | 1 | 30 |
| **5 of 8 @0.93, ≥0.3 MB** | **61/65** | **6** | **0** | **26** |
| 5 of 8 @0.93, ≥0.35 MB | 60/65 | 5 | 0 | 26 |

**Round 2: nickeh30 sweep** (`29c6de4`; ran live with 0.2 MB, replayed for each rule; not used to choose
0.3 MB, so a fresh test):

| Rule | Streams tagged | Other connections tagged |
|---|---:|---:|
| old: 5 in a row @0.93 | 6/6 | 10 (mostly ~0.05 MB/window page UDP) |
| 5 of 8, ≥0.2 MB | 6/6 | 3 (0.20–0.48 MB/window) |
| **5 of 8, ≥0.3 MB** | **6/6** | **1** (a 0.48 MB/window page connection) |

**`-priority-min-mb 0.3` is the default since 2026-12-01 16:34.** The lowest real stream seen (Twitch
160p) carries ~0.40 MB per window. Remaining limits: a page connection averaging ~0.5 MB per window can
still pass, and a stream whose confidence sits at 0.80–0.90 (hasanabi 720p60) still isn't tagged.

**Round 3: the rule live, in the 60-minute household soak** (`cdb917e`; YouTube QUIC + YouTube TCP +
Twitch + 8 light-traffic loops, GRO off):

| Connection | Its own label | Tagged |
|---|---|---|
| YouTube QUIC (one connection, all hour) | `youtube_quic` 361/361, all ≥0.93 | at 50 s, all hour |
| Twitch (one connection, all hour, mostly 1080p) | `twitch` 327/361 | at 60 s, all hour |
| YouTube TCP (first loop) | `youtube_tcp` 39/39 | at 90 s, until the video ended (920 s) |
| A page connection all hour (~0.16 MB/window) | mostly `youtube_tcp`, 70 windows ≥0.93 | **no** (under 0.3 MB) |
| Another page connection (~0.04 MB/window) | `youtube_tcp` | no |

Exactly 3 tags, one per stream, and **no false tags in the hour**. The later YouTube TCP loops went
untagged: the harness restarts that video in a fresh browser (new connections each loop), unlike real
viewing in one tab (section 3). `live-router`: 4.2 % CPU, 0 capture drops, 42.7 MB at the end (flat),
0 merged packets.

## Findings

1. **The per-connection classifier scales and generalizes:** 1–10 simultaneous streams, 10 kinds of
   content including live streams, pause/skip/switch, and a 3-stream household hour: every video
   connection got its own correct label, with no false tags apart from downloads at video-like rates.
2. **Telling the TCP services apart depends on bitrate:** forced to each quality, Twitch is `youtube_tcp`
   at ≤480p (≤1.55 Mbit/s) and `twitch` at ≥720p (≥3.4 Mbit/s), the same on two channels. Streaming vs.
   not-streaming stays reliable; service identification is the weaker claim. At mid quality the
   confidence can sit just under the 0.93 bar, which delays or prevents the tag (section 8).
3. **GRO must be off, and it turns back on at every reboot.** With it on, TCP labels fail silently
   (Twitch read as `youtube_tcp` for 90 minutes) and the router's load is understated. The eval script
   now flags it.
4. **The real line-rate cost:** ~1.5 of the router's 4 cores at ~670 Mbit/s (~68k packets/s), with ~2 %
   capture drops even with an 8 MB buffer. At home-video rates it's a few percent of one core.
5. **Memory:** flat with streams (+0.5 MB each); ~5.7 KB per connection under churn; and, before the
   eviction fix, a slow leak of ~250 B per connection ever seen. With it, memory is flat over an hour.
6. **Priority follows real viewing:** a QUIC connection survives pause, skip and switch. Fresh-browser
   restarts (a test-harness artifact) are what cost the 5-window streak.
