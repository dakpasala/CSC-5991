# Scaling and stress tests on the router — 2026-11-30

How far the per-connection classifier and `live-router` go before something gives: more video streams,
then one stream against more and more background traffic. All runs use `final_shape_streaming`, the
113-minute YouTube video (`https://www.youtube.com/watch?v=0xhzwDXfLds`) over QUIC, no shaping
(`qos.sh down`), and priority as a dry run (tagging decisions logged, nothing marked). 5 minutes per
run. Raw files were deleted after this summary; they are in git history at `9ba043e`
(`live_runs/eval_youtube_20261130_14*` and `_15*`, plus `stream_scaling.log`), and the rerun after the
capture fixes at `5e05ae5` (`eval_youtube_20261130_{153612,154124,154637}*`, `drops_rerun.log`).

## 1. More streams: 1 → 10 YouTube streams, nothing else

`--streams N` plays N copies of the video, each in its own headless browser on the Linux box, started
5 s apart.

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
  startup. The extra streams played in 80–90 % of polls, at 480p and 720p.

## 2. One stream against more and more background traffic

YouTube plays alone for 60 s, then the background starts: bulk downloads (`--competing-downloads`,
spread over 6 speed-test servers) or many small requests (`--light-traffic`). The new drop counter
(`capture_packets` / `capture_drops` in the perf file) shows whether `live-router` saw every packet.
Drops below exclude window 0 (see the startup note).

| Background | Traffic | Video's own label | Video tagged | Downloads tagged | CPU (mean / peak) | `live-router` RAM | Tracked connections | **Capture drops** |
|---|---:|---|---:|---:|---:|---:|---:|---:|
| nothing | ~2 Mbit/s | **29/29** | 110 s | – | 0.7 / 1.5 % | 38.7 MB | 97 | 1.6 % (bursts) |
| 2 downloads | ~310 Mbit/s | **25/25** | 140 s | **0** | 35 / 48 % | 38.8 MB | 98 | **0.9 %** |
| 4 downloads | ~275 Mbit/s | **28/28** | 50 s | **0** | 38 / 58 % | 39.1 MB | 67 | **1.3 %** |
| 8 downloads | ~760 Mbit/s | **26/26** | 50 s | **0** | 79 / 83 % | 39.1 MB | 76 | **8.0 %** |
| 16 downloads | ~790 Mbit/s | **30/30** (29 ≥0.93) | 50 s | **0** | 90 / 95 % | 40.8 MB | 489 | **12.3 %** |
| 60 light loops | 4 Mbit/s, ~215 conns/window | **30/30** | 50 s | – | 5 / 6 % | 61 MB | 4,799 | 3.2 % |
| 120 light loops | 9 Mbit/s, ~410 conns/window | **25/25** | 150 s | – | 10 / 11 % | 81 MB | 9,057 | 1.3 % |
| 200 light loops | 14 Mbit/s, ~660 conns/window | **25/25** | 160 s | – | 15 / 18 % | 120 MB | 14,268 | 1.4 % |

Router memory overall (`free -m` after each light-traffic run): ~89, ~93 and ~96 MB used of ~986 MB,
~840 MB available.

### Findings

1. **The classifier didn't break.** At every load, YouTube's own connection was labeled `youtube_quic`
   in every busy window (all but one at ≥0.93) and was tagged. Every download ran at 100+ Mbit/s,
   above the 25 Mbit/s cap, so **none was tagged**. The whole-window label collapsed under load
   (0.12–0.21), as expected.
2. **The capture is the limit.** At ~760–790 Mbit/s, `live-router` (80–90 % of one core) couldn't read
   fast enough and the kernel dropped **8–12 %** of its packet copies. Forwarding is unaffected (only
   the copy is lost), and the video's label still held, but the statistics are incomplete there.
3. **Burst drops even at low load (~1–3 %).** The capture socket used the kernel's default receive
   buffer (~200 KB, about 150 full-size packets). A video buffer refill or a download starting arrives
   at gigabit speed for a moment and overflows it, whatever the average rate.
4. **Startup artifact:** every run lost ~5,000–8,000 packets in window 0, because the capture socket
   opened before the model loaded (a few seconds of parsing with nobody reading). Window 0 is never
   scored.
5. **Connection churn costs ~5.7 KB per tracked connection** (60 → 200 loops: 4,800 → 14,300 connections,
   61 → 120 MB). Connections are dropped 2 minutes after going idle, so memory tracks the churn rate.
   Even at 200 loops the router had ~840 MB available.
6. **The line is faster than earlier estimates:** 16 downloads reached ~790 Mbit/s. The earlier "~570"
   came from runs where the speed-test servers, not the line, were the limit.

## 3. After the capture fixes: the drops are gone

Two changes to `live-router`:
- **The capture opens after the model loads** (no more window-0 pile-up).
- **`-capture-buffer-mb` (default 8):** the capture socket's receive buffer is raised with
  `SO_RCVBUFFORCE` (root). `pcapgo.EthernetHandle` doesn't expose its socket, so its descriptor is read
  by reflection; gopacket's ring-buffer `afpacket` capture would be the cleaner route but needs cgo.
  At startup `live-router` printed `capture buffer: 16.0 MB (kernel-reported)` (Linux reports double).

Rerun of the 0, 8 and 16-download steps (same setup, 5 min each):

| Background | Traffic | Packets offered | **Dropped before** | **Dropped after** | Worst window | CPU mean / peak | RAM |
|---|---:|---:|---:|---:|---:|---:|---:|
| nothing | ~1 Mbit/s | 48,000 | 1.6 % (+ ~5,000 in window 0) | **0** | 0 % | 0.5 / 1.9 % | 38.7 MB |
| 8 downloads | ~880 Mbit/s | 9.4 M | 8.0 % | **36 (0.0004 %)** | 0.009 % | 70 / 88 % | 39.0 MB |
| 16 downloads | ~910 Mbit/s | 11.9 M | 12.3 % | **0.21 %** | 0.73 % | 90 / 115 % | 41.5 MB |

- **The drops were a buffer problem, not CPU:** CPU is about the same as before, but with room for a
  burst, `live-router` catches up instead of the kernel discarding copies. At ~900 Mbit/s the
  statistics now see 99.8 % of packets (88 % before).
- **The line is faster than measured before:** ~880–910 Mbit/s. The earlier ~760–790 were themselves
  undercounted by the drops; the router's ports are likely gigabit.
- **Classification unchanged:** the video's own label was `youtube_quic` in every busy window (26/26,
  28/28, 31/31, all ≥0.93) and it was tagged each time (at 180, 51, 52 s).
- **One download was tagged** at 16 downloads: a connection running at 20–39 Mbit/s dipped just under
  the 25 Mbit/s cap for 5 windows at 0.93–0.97 (`youtube_tcp`). The same weakness as before: a download
  at a video-like rate.
- At 0 downloads the video took ~2 minutes to start properly (45 s not playing, YouTube's slow start),
  hence the later tag.
