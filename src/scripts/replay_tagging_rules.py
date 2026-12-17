"""Replay candidate priority-tagging rules over every recorded live run.

live-router tags a connection after its own label is the same streaming service at >= 0.93 for 5
windows in a row (quiet windows skipped; <= 25 Mbit/s; >= 100 packets). This replays that rule and
variants ("k of the last m scored windows", lower confidence, a minimum volume per window) over every
_flows.csv in git history, scoring how many sustained video streams get tagged (and how fast) and how
many non-video connections get tagged by mistake. Ground truth comes from what each run played
(eval_summary.csv); GRO-affected runs and mixes with two TCP streams are excluded.

    python src/scripts/replay_tagging_rules.py [scratch dir]     # run from the repo root
"""
import sys
import glob, os, collections, pandas as pd, numpy as np
summ = pd.read_csv("live_runs/eval_summary.csv").drop_duplicates("tag", keep="last").set_index("tag")

def truth_for(tag, f):
    """Return {flow_id: True (video) / False (not video)} for connections we can attribute, or None to skip the run."""
    if tag not in summ.index:
        return None, "no summary"
    r = summ.loc[tag]
    g = lambda k, d=None: r[k] if k in r and pd.notna(r[k]) else d
    if (g("windows_with_packets_over_1514B", 0) or 0) > 2:
        return None, "GRO"
    if (g("window_seconds", 10) or 10) != 10:
        return None, "not 10 s windows"
    service = tag.split("_")[0]
    second, third = str(g("second_url", "") or ""), str(g("third_url", "") or "")
    tcp_streams = (service == "twitch") + bool(g("disable_quic", False)) + ("twitch" in second) + bool(g("second_disable_quic", False)) \
                  + ("twitch" in third) + bool(g("third_disable_quic", False))
    downloads = int(g("competing_downloads", 0) or 0)
    agg = f.groupby("flow_id").agg(proto=("protocol", "first"), port=("server_port", "first"), n=("window_index", "count"),
                                   total=("bytes", "sum"), med=("bytes", "median"))
    t = {}
    if service == "idle":
        return {k: False for k in agg.index}, "idle"
    if service == "youtube" and not g("disable_quic", False) and tcp_streams == 0:
        for k, a in agg.iterrows():
            if a.proto == "udp":
                t[k] = bool(a.total >= 2e6 and a.n >= 3)
                if not t[k] and a.total >= 0.5e6:   # ambiguous mid-size UDP: skip
                    del t[k]
            else:
                t[k] = False                          # video is QUIC; every TCP connection is page/background/download
        return t, "youtube-quic"
    if service == "twitch" and tcp_streams == 1 and downloads == 0 and not second and not third:
        # at a forced low quality (160p-480p, 0.3-1.5 Mbit/s) the stream carries < 1 MB per window:
        # it is then the busiest long-lived TCP connection
        low = str(g("twitch_quality", "") or "")[:3] in ("160", "360", "480")
        tcp = agg[(agg.proto == "tcp") & (agg.n >= 5)]
        busiest = tcp.total.idxmax() if low and len(tcp) else None
        for k, a in agg.iterrows():
            if a.proto == "tcp" and a.n >= 5 and (a.med >= 1e6 or k == busiest):
                t[k] = True                           # the stream's connection(s)
            elif a.total < 2e6 or a.med < 1e6:
                t[k] = False                          # page side connections (chat, emotes), tiny UDP
        return t, "twitch"
    return None, "ambiguous mix"

def could_be(proto, port, label):
    if port not in (443, 80):
        return False
    return proto == ("udp" if label == "youtube_quic" else "tcp")

def simulate(f, need=5, of=5, conf=0.93, cap_bytes=25e6 / 8 * 10, min_bytes=0, min_packets=100, use_model=True):
    """Replay live-router's per-connection rule; returns {flow_id: tag window index}.
    need-of-`of`: `need` confident same-label windows among the connection's last `of` scored windows
    (of == need is the live rule: in a row; quiet windows don't count or reset).
    use_model=False is the no-ML baseline: a window counts if the connection (port 443/80, either
    transport) carried between min_bytes and cap_bytes in it, whatever its label."""
    tags, hist = {}, collections.defaultdict(list)
    for w, g in f.groupby("window_index"):
        for r in g.itertuples():
            k = r.flow_id
            if not use_model:
                if k in tags or r.packets < min_packets or r.server_port not in (443, 80):
                    continue
                ok = min_bytes <= r.bytes <= cap_bytes
                hist[k].append("video" if ok else None)
            else:
                if k in tags or r.packets < min_packets or not could_be(r.protocol, r.server_port, r.predicted_label):
                    continue
                ok = r.confidence >= conf and r.bytes <= cap_bytes and r.bytes >= min_bytes
                hist[k].append(r.predicted_label if ok else None)
            last = hist[k][-of:]
            if last[-1] is not None and sum(1 for x in last if x == last[-1]) >= need:
                if of == need and any(x != last[-1] for x in last):   # in-a-row rule: must be unbroken
                    continue
                tags[k] = w
    return tags


def recover_flows(out_dir):
    """Every live_runs/eval_*_flows.csv ever committed (raw run files are deleted after each write-up),
    written to out_dir."""
    import subprocess
    os.makedirs(out_dir, exist_ok=True)
    paths = sorted(set(subprocess.run(["git", "log", "--all", "--name-only", "--format=", "--", "live_runs/eval_*_flows.csv"],
                                      capture_output=True, text=True).stdout.split()))
    for p in paths:
        c = subprocess.run(["git", "log", "--all", "-1", "--format=%h", "--diff-filter=A", "--", p], capture_output=True, text=True).stdout.strip()
        data = subprocess.run(["git", "show", f"{c}:{p}"], capture_output=True).stdout
        if data:
            open(os.path.join(out_dir, os.path.basename(p)), "wb").write(data)
    return out_dir


S = recover_flows(sys.argv[1] if len(sys.argv) > 1 else "/tmp/csc5991_flows")
runs = []
for path in sorted(glob.glob(os.path.join(S, "eval_*_flows.csv"))):
    tag = os.path.basename(path)[5:-10]
    f = pd.read_csv(path)
    if f.empty:
        continue
    truth, kind = truth_for(tag, f)
    runs.append((tag, f, truth, kind))
print("runs:", collections.Counter(k for _, _, t, k in runs))
usable = [(t, f, tr, k) for t, f, tr, k in runs if tr]
print("usable runs:", len(usable), "| hours:", round(sum(f.window_index.max() + 1 for _, f, _, _ in usable) * 10 / 3600, 1))


def first_window(f):
    return f.groupby("flow_id").window_index.min()

rules = {
    "old: 5 in a row @0.93": dict(need=5, of=5, conf=0.93),
    "5 in a row @0.93 + min 0.2 MB": dict(need=5, of=5, conf=0.93, min_bytes=0.2e6),
    "5 of 8 @0.93 + min 0.2 MB (deployed 12-01)": dict(need=5, of=8, conf=0.93, min_bytes=0.2e6),
    "5 of 8 @0.93 + min 0.3 MB": dict(need=5, of=8, conf=0.93, min_bytes=0.3e6),
    "5 of 8 @0.93 + min 0.35 MB": dict(need=5, of=8, conf=0.93, min_bytes=0.35e6),
    "5 of 8 @0.90 + min 0.3 MB": dict(need=5, of=8, conf=0.90, min_bytes=0.3e6),
    "5 of 8 @0.85 + min 0.35 MB": dict(need=5, of=8, conf=0.85, min_bytes=0.35e6),
    # less evidence (2026-12-16): offline, 2 in a row tags in 20 s with the deployed rule's wrong-label rate
    "4 of 6 @0.93 + min 0.3 MB": dict(need=4, of=6, conf=0.93, min_bytes=0.3e6),
    "3 of 4 @0.93 + min 0.3 MB": dict(need=3, of=4, conf=0.93, min_bytes=0.3e6),
    "3 in a row @0.93 + min 0.3 MB": dict(need=3, of=3, conf=0.93, min_bytes=0.3e6),
    "2 in a row @0.93 + min 0.3 MB": dict(need=2, of=2, conf=0.93, min_bytes=0.3e6),
    "2 in a row @0.97 + min 0.3 MB": dict(need=2, of=2, conf=0.97, min_bytes=0.3e6),
    "2 in a row @0.99 + min 0.3 MB": dict(need=2, of=2, conf=0.99, min_bytes=0.3e6),
    "3 in a row @0.97 + min 0.3 MB": dict(need=3, of=3, conf=0.97, min_bytes=0.3e6),
    # no-ML baselines (2026-12-16): the same rule on traffic volume alone, no classifier
    "NO MODEL: 5 of 8, min 0.3 MB": dict(need=5, of=8, min_bytes=0.3e6, use_model=False),
    "NO MODEL: 5 of 8, min 1 MB": dict(need=5, of=8, min_bytes=1e6, use_model=False),
    "NO MODEL: 5 of 8, min 2 MB": dict(need=5, of=8, min_bytes=2e6, use_model=False),
    "NO MODEL: 5 of 8, min 3 MB": dict(need=5, of=8, min_bytes=3e6, use_model=False),
    "NO MODEL: 5 of 8, 1-12 MB (0.8-10 Mbit/s)": dict(need=5, of=8, min_bytes=1e6, cap_bytes=12e6, use_model=False),
    "NO MODEL: 8 in a row, 1-12 MB": dict(need=8, of=8, min_bytes=1e6, cap_bytes=12e6, use_model=False),
}
rows = []
for name, kw in rules.items():
    sus = sus_tag = 0; delays = []; short = short_tag = 0
    fp = collections.Counter(); hours = 0
    for tag, f, truth, kind in usable:
        tags = simulate(f, **kw); fw = first_window(f); n = f.groupby("flow_id").size()
        r = summ.loc[tag]; dl = int(r.competing_downloads) if "competing_downloads" in r and pd.notna(r.competing_downloads) else 0
        hours += (f.window_index.max() + 1) * 10 / 3600
        for k, is_video in truth.items():
            if is_video:
                if n[k] >= 6:
                    sus += 1
                    if k in tags: sus_tag += 1; delays.append((tags[k] - fw[k]) * 10)
                else:
                    short += 1; short_tag += k in tags
            elif k in tags:
                mb = f[f.flow_id == k].bytes.median() / 1e6
                if dl and kind == "youtube-quic" and f[f.flow_id == k].protocol.iloc[0] == "tcp":
                    fp["download"] += 1
                elif kind == "idle" and dl:
                    fp["download"] += 1
                elif mb < 0.2:
                    fp["tiny page conn"] += 1
                else:
                    fp["other"] += 1
    rows.append({"rule": name, "sustained streams tagged": f"{sus_tag}/{sus} ({100*sus_tag/sus:.0f}%)",
                 "median / p90 delay": f"{int(np.median(delays))} / {int(np.percentile(delays, 90))} s",
                 "short conns tagged": f"{short_tag}/{short}",
                 "false: downloads": fp["download"], "false: tiny": fp["tiny page conn"], "false: other": fp["other"]})
pd.set_option("display.width", 250)
print(pd.DataFrame(rows).to_string(index=False))
