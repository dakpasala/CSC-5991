"""How far each feature moved between the 2018-19 training data and live 2026 traffic.

For every feature, compares its distribution in the training windows of a service
(session_statistics_10_second_window_no_applayer.csv) with its distribution in the
live router runs of the same service (the eval_*_stats.csv files, recovered from git
history, since raw runs are deleted after each write-up). The measure is the
two-sample Kolmogorov-Smirnov statistic D (0 = same distribution, 1 = no overlap),
next to a noise floor: D between two random halves of the training sessions.

Live runs kept: 10-second windows, one stream, no competing downloads/light traffic/
behavior script/enforcement, GRO off (no packets over 1,514 B), Twitch at >= 720p;
windows with >= 100 packets, the first window skipped. YouTube runs are QUIC or TCP by
their majority frac_udp. Runs after 2026-11-16 computed only the deployed model's 28
features, so the fingerprint features (receive window, RTT, TCP flags,
retransmission/out-of-order) come from the ten 2026-11-16 runs that computed all of them.

Flag and retransmission counts scale with traffic volume, so they are also compared as
a share of the window's packets (e.g. down_ack_count / down_packet_count), along with
the upload/download packet ratio.

Run on the Linux box from the repo root:
  ~/.venv/bin/python src/scripts/feature_drift.py
Output: benchmarks/feature_drift.csv (one row per service and feature).
"""
import glob
import os
import subprocess

import numpy as np
import pandas as pd
from scipy.stats import ks_2samp

SHAPE = [l.strip() for l in open("benchmarks/feature_sets/shape_streaming.txt") if l.strip() and not l.startswith("#")]
FLAGS = ("syn", "ack", "rst", "psh", "urg")
OUT = "/tmp/csc5991_drift_stats"


def group(feature):
    if feature in SHAPE:
        return "shape (deployed)"
    if any(k in feature for k in ("recv_window", "rtt_ms", "retransmission", "out_of_order", *[f"_{f}_" for f in FLAGS])):
        return "fingerprint"
    if feature == "up_down_packet_ratio":
        return "fingerprint"
    return "shape (other)"


def add_ratios(df):
    for d in ("up", "down"):
        n = df[f"{d}_packet_count"].replace(0, np.nan)
        for f in FLAGS:
            if f"{d}_{f}_count" in df:
                df[f"{d}_{f}_share"] = df[f"{d}_{f}_count"] / n
        for f in ("retransmission", "out_of_order"):
            if f"{d}_{f}_count" in df:
                df[f"{d}_{f}_share"] = df[f"{d}_{f}_count"] / n
    df["up_down_packet_ratio"] = df.up_packet_count / df.down_packet_count.replace(0, np.nan)
    return df


def recover():
    os.makedirs(OUT, exist_ok=True)
    paths = sorted(set(subprocess.run(["git", "log", "--all", "--name-only", "--format=", "--", "live_runs/eval_*_stats.csv"],
                                      capture_output=True, text=True).stdout.split()))
    for p in paths:
        dst = os.path.join(OUT, os.path.basename(p))
        if os.path.exists(dst):
            continue
        c = subprocess.run(["git", "log", "--all", "-1", "--format=%h", "--diff-filter=A", "--", p], capture_output=True, text=True).stdout.strip()
        data = subprocess.run(["git", "show", f"{c}:{p}"], capture_output=True).stdout
        if data:
            open(dst, "wb").write(data)


def live_windows():
    summ = pd.read_csv("live_runs/eval_summary.csv").drop_duplicates("tag", keep="last").set_index("tag")
    keep, why = [], {}
    for p in sorted(glob.glob(os.path.join(OUT, "eval_*_stats.csv"))):
        tag = os.path.basename(p)[5:-10]
        service = tag.split("_")[0]
        if service not in ("youtube", "twitch"):
            why[tag] = "service"; continue
        try:
            f = pd.read_csv(p)
        except Exception:
            why[tag] = "unreadable"; continue
        if tag in summ.index:
            r = summ.loc[tag]
            g = lambda k, d=None: r[k] if k in r and pd.notna(r[k]) else d
            if (g("window_seconds", 10) != 10 or (g("competing_downloads", 0) or 0) > 0 or bool(g("light_traffic", False))
                    or str(g("second_url", "") or "") or (g("streams", 1) or 1) > 1 or str(g("behavior", "") or "")
                    or bool(g("enforce", False))):
                why[tag] = "not a plain single-stream run"; continue
            if str(g("twitch_quality", "") or "")[:3] in ("160", "360", "480"):
                why[tag] = "low Twitch quality"; continue
        big = ((f.get("down_packet_size_max", 0) > 1514) | (f.get("up_packet_size_max", 0) > 1514)).sum()
        if big > 2:
            why[tag] = "GRO"; continue
        f = f[(f.up_packet_count + f.down_packet_count) >= 100].iloc[1:]
        if len(f) < 5:
            why[tag] = "too few windows"; continue
        if service == "youtube":
            service = "youtube_quic" if f.frac_udp.mean() > 0.5 else "youtube_tcp"
        f = f.assign(label=service, run=tag)
        keep.append(f)
    print("live runs skipped:", pd.Series(why).value_counts().to_dict())
    live = add_ratios(pd.concat(keep, ignore_index=True))
    print("live runs kept:", live.groupby("label").run.nunique().to_dict(), "windows:", live.label.value_counts().to_dict())
    return live


def main():
    recover()
    live = live_windows()
    train = pd.read_csv("session_statistics_10_second_window_no_applayer.csv", dtype={"session_id": str})
    train = add_ratios(train[train.label.isin(live.label.unique())])
    features = [c for c in train.columns if c not in ("label", "session_id", "window_index", "window_start_s", "window_end_s")
                and c in live.columns and pd.api.types.is_numeric_dtype(train[c])]
    rng = np.random.default_rng(0)
    rows = []
    for label, tr in train.groupby("label"):
        lv = live[live.label == label]
        sessions = tr.session_id.unique()
        half = set(rng.choice(sessions, len(sessions) // 2, replace=False))
        a, b = tr[tr.session_id.isin(half)], tr[~tr.session_id.isin(half)]
        for feat in features:
            x, y = tr[feat].dropna(), lv[feat].dropna()
            if len(y) < 20 or len(x) < 20:
                continue
            rows.append(dict(label=label, feature=feat, group=group(feat), live_windows=len(y), live_runs=lv.loc[y.index, "run"].nunique(),
                             ks_d=round(ks_2samp(x, y).statistic, 3),
                             noise_floor_d=round(ks_2samp(a[feat].dropna(), b[feat].dropna()).statistic, 3),
                             train_median=x.median(), live_median=y.median()))
    res = pd.DataFrame(rows)
    os.makedirs("benchmarks", exist_ok=True)
    res.to_csv("benchmarks/feature_drift.csv", index=False)
    pd.set_option("display.width", 220)
    print("\nmedian KS D by feature group (noise floor in brackets):")
    print(res.groupby(["label", "group"]).agg(features=("feature", "count"), ks_d=("ks_d", "median"),
                                             noise_floor=("noise_floor_d", "median")).to_string())
    for label, g in res.groupby("label"):
        print(f"\n{label}: largest shifts")
        print(g.sort_values("ks_d", ascending=False).head(12)[["feature", "group", "ks_d", "noise_floor_d", "train_median", "live_median", "live_runs"]].to_string(index=False))
        print(f"{label}: deployed shape features")
        print(g[g.group == "shape (deployed)"].sort_values("ks_d", ascending=False)[["feature", "ks_d", "noise_floor_d", "train_median", "live_median"]].to_string(index=False))


if __name__ == "__main__":
    main()
