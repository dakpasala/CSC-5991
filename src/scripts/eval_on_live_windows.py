"""Score models trained on the 2018-19 dataset against saved 2026 live traffic.

live-router saves every window's statistics (eval_*_stats.csv, the features the
deployed model uses) next to the ground truth of what was playing, so any model
whose features are among the saved columns can be tested on real 2026 traffic
without new runs. Windows used: runs with one video and no competing traffic --
the first minute of each load-sweep run (before the downloads start at ~70 s),
the delay/loss runs (by condition), and plain runs -- with at least 100 packets.
These are whole-window statistics, which approximate the per-connection labels
live-router acts on; with nothing else playing, the video is most of the window.

Ground truth: netflix_2026121[78]_* -> netflix; youtube_20261218_* and
youtube_tcp_20261218_* -> youtube_quic (the 12-18 "TCP" runs still used QUIC: the
router's QUIC block had failed); youtube_tcp_20261222_* -> youtube_tcp; Twitch runs
of 2026-12-16/17 (load sweep, delay/loss) recovered from git history -> twitch.

Run on the Linux box from the repo root:
  ~/.venv/bin/python src/scripts/eval_on_live_windows.py final_shape_streaming final_shape_novolume ...
"""
import glob
import json
import os
import subprocess
import sys

import numpy as np
import pandas as pd
import xgboost as xgb

MODEL_DIR = "XGBoostModels/10s_no_applayer"
TWITCH_COMMIT = "48c216c"   # night runs of 2026-12-16/17 (load sweep, delay/loss)
SCRATCH = "/tmp/csc5991_live_windows"


def twitch_stats():
    os.makedirs(SCRATCH, exist_ok=True)
    names = subprocess.run(["git", "show", "--name-only", "--format=", TWITCH_COMMIT], capture_output=True, text=True).stdout.split()
    out = []
    for n in names:
        if n.startswith("live_runs/eval_twitch_2026121") and n.endswith("_stats.csv"):
            dst = os.path.join(SCRATCH, os.path.basename(n))
            if not os.path.exists(dst):
                open(dst, "wb").write(subprocess.run(["git", "show", f"{TWITCH_COMMIT}:{n}"], capture_output=True).stdout)
            out.append(dst)
    return out


def truth(path):
    tag = os.path.basename(path)[5:-10]
    if tag.startswith("netflix_"):
        return "netflix"
    if tag.startswith("youtube_tcp_20261222"):
        return "youtube_tcp"
    if tag.startswith("youtube_"):
        return "youtube_quic"
    if tag.startswith("twitch_"):
        return "twitch"
    return None


def windows():
    paths = sorted(glob.glob("live_runs/eval_netflix_20261218_*_stats.csv") + glob.glob("live_runs/eval_youtube_20261218_*_stats.csv")
                   + glob.glob("live_runs/eval_youtube_tcp_2026121[8]_*_stats.csv") + glob.glob("live_runs/eval_youtube_tcp_20261222_*_stats.csv")
                   + twitch_stats())
    frames = []
    for p in paths:
        f = pd.read_csv(p)
        if f.empty:
            continue
        f = f[(f.up_packet_count + f.down_packet_count) >= 100]
        f = f[f.window_index >= 1]
        # load-sweep runs have downloads from ~70 s: keep only the windows before them
        if f.window_index.max() >= 30 and "down_byte_count" in f and (f.down_byte_count > 30e6).any():
            first_load = f[f.down_byte_count > 30e6].window_index.min()
            f = f[f.window_index < first_load]
        f = f.assign(truth=truth(p), run=os.path.basename(p)[5:-10])
        frames.append(f)
    return pd.concat(frames, ignore_index=True)


def main():
    models = sys.argv[1:] or ["final_shape_streaming"]
    w = windows()
    classes = np.array(json.load(open(os.path.join(MODEL_DIR, "classes.json"))))
    print("live windows:", w.groupby("truth").agg(windows=("run", "size"), runs=("run", "nunique")).to_dict("index"))
    rows = []
    for m in models:
        b = xgb.Booster()
        b.load_model(os.path.join(MODEL_DIR, f"{m}.json"))
        feats = json.load(open(os.path.join(MODEL_DIR, f"{m}.features.json")))
        missing = [c for c in feats if c not in w.columns or w[c].isna().all()]
        if missing:
            print(f"{m}: skipped, the saved windows lack {missing[:4]}{'...' if len(missing) > 4 else ''}")
            continue
        p = b.predict(xgb.DMatrix(w[feats].to_numpy(np.float32), missing=np.nan, feature_names=feats))
        w["pred"] = classes[p.argmax(1)]
        row = {"model": m, "features": len(feats)}
        for t, g in w.groupby("truth"):
            row[t] = round((g.pred == g.truth).mean(), 3)
            row[f"{t}_top_wrong"] = g[g.pred != g.truth].pred.value_counts().head(1).to_dict()
        row["mean_of_services"] = round(np.mean([row[t] for t in sorted(w.truth.unique())]), 3)
        rows.append(row)
    res = pd.DataFrame(rows)
    pd.set_option("display.width", 250)
    print(res.to_string(index=False))
    os.makedirs("benchmarks", exist_ok=True)
    res.to_csv("benchmarks/live_window_eval.csv", index=False)


if __name__ == "__main__":
    main()
