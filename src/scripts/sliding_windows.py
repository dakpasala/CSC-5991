"""Sliding windows offline: 10 seconds of traffic per decision, a decision every second.

Rebuilds a 10-second window ending at every second of every session from the
1-second dataset (session_statistics_1_second_window_no_applayer.csv), scores
it with the 10-second final_shape_streaming model, and simulates priority
rules on the per-second predictions to see how fast a stream could be tagged.

The 28 shape features combine from ten 1-second slices as follows:
  - packet/byte counts, new flows: sums (exact); throughput = bytes * 8 / 10;
  - frac_udp: packet-weighted mean (exact; it is the UDP share of packets);
  - size min/max: min/max of the slices (exact); size means: packet-weighted (exact);
  - inter-arrival: within-slice gaps are known, the gap between the last packet
    of one slice and the first of the next is not ("within" ignores those gaps,
    "est" estimates each one assuming a slice's packets sit at its centre);
  - num_flows: a flow active in several slices can't be counted twice, so it is
    estimated ("first": new flows + the first slice's older flows; "maxold":
    new flows + the most older flows seen in any one slice).
So before using the rebuild, it is checked against the real 10-second windows
it should equal (those starting at 0, 10, 20 s, ...), feature by feature and by
the model's accuracy on them; the variant is chosen on validation sessions.

Rules are chosen on validation sessions with a model fit on the fit split only
(train_xgboost_ablation.py --no-refit: the deployed model was refit on fit+val,
so its validation predictions are in-sample), and reported on test sessions.
The data has video sessions only, so a rule's errors here are tags with the
wrong label; false tags on non-video traffic need the live tests.

Run on the Linux box from the repo root:
  taskset -c 0-9 ~/.venv/bin/python src/scripts/sliding_windows.py
Output: benchmarks/sliding_window_check.csv (rebuild vs. real),
        benchmarks/sliding_window_rules.csv (every rule, val and test).
"""
import argparse
import json
import os
import sys
import time

import numpy as np
import pandas as pd
import xgboost as xgb

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from train_xgboost_ablation import split_sessions  # noqa: E402

W = 10  # slices per window
DIRS = ("up", "down")
STATS = ("min", "max", "mean")
SIZES = ("payload_size", "packet_size")


def load(path, sessions=None):
    cols = ["label", "session_id", "window_index", "num_flows", "num_new_flows", "num_continuing_flows", "frac_udp"]
    for d in DIRS:
        cols += [f"{d}_packet_count", f"{d}_byte_count"]
        cols += [f"{d}_{m}_{s}" for m in (*SIZES, "interarrival_time") for s in STATS]
    t = time.time()
    df = pd.read_csv(path, usecols=cols, dtype={"session_id": str})
    if sessions is not None:
        df = df[df.session_id.isin(sessions)]
    df = df.sort_values(["session_id", "window_index"], kind="stable").reset_index(drop=True)
    print(f"{path}: {len(df)} rows, {df.session_id.nunique()} sessions ({time.time() - t:.0f}s)", flush=True)
    return df


def rebuild(df, interarrival="within", flows="first"):
    """One row per window of W consecutive 1-second slices, keyed by its last slice."""
    n = len(df)
    sid = df.session_id.to_numpy()
    wi = df.window_index.to_numpy()
    ok = np.zeros(n, bool)
    ok[W - 1:] = (sid[W - 1:] == sid[:n - W + 1]) & (wi[W - 1:] - wi[:n - W + 1] == W - 1)

    def rsum(x):
        c = np.concatenate([[0.0], np.cumsum(np.nan_to_num(x, nan=0.0))])
        out = np.full(n, np.nan)
        out[W - 1:] = c[W:] - c[:n - W + 1]
        return out

    def rmin(x):
        return pd.Series(x).rolling(W, min_periods=1).min().to_numpy()

    def rmax(x):
        return pd.Series(x).rolling(W, min_periods=1).max().to_numpy()

    def lag(x, j, fill=np.nan):
        out = np.full(n, fill, dtype=float)
        out[j:] = x[:n - j] if j else x
        return out

    out = {}
    total = np.zeros(n)
    for d in DIRS:
        cnt = df[f"{d}_packet_count"].to_numpy(float)
        total += cnt
        out[f"{d}_packet_count"] = rsum(cnt)
        out[f"{d}_byte_count"] = rsum(df[f"{d}_byte_count"].to_numpy(float))
        out[f"{d}_throughput_bps"] = out[f"{d}_byte_count"] * 8 / W
        for m in SIZES:
            mn = np.where(cnt > 0, df[f"{d}_{m}_min"], np.nan)
            mx = np.where(cnt > 0, df[f"{d}_{m}_max"], np.nan)
            mean = np.where(cnt > 0, df[f"{d}_{m}_mean"], 0.0)
            out[f"{d}_{m}_min"] = rmin(mn)
            out[f"{d}_{m}_max"] = rmax(mx)
            with np.errstate(invalid="ignore", divide="ignore"):
                out[f"{d}_{m}_mean"] = rsum(mean * cnt) / out[f"{d}_packet_count"]
        # inter-arrival (ms)
        gaps = np.clip(cnt - 1, 0, None)
        has = cnt >= 2
        ia_min = np.where(has, df[f"{d}_interarrival_time_min"], np.nan)
        ia_max = np.where(has, df[f"{d}_interarrival_time_max"], np.nan)
        span = np.where(has, df[f"{d}_interarrival_time_mean"], 0.0) * gaps  # first-to-last packet, ms
        gap_sum, gap_n = rsum(span), rsum(gaps)
        out_min, out_max = rmin(ia_min), rmax(ia_max)
        if interarrival == "est":
            # gap to the previous non-empty slice of the same session, assuming
            # each slice's packets are centred in it
            nonempty = cnt > 0
            idx = np.where(nonempty, np.arange(n), -1)
            prev = np.maximum.accumulate(lag(idx, 1, -1).astype(int))
            prev_ok = (prev >= 0) & nonempty
            prev_c = np.clip(prev, 0, None)
            prev_ok &= sid[prev_c] == sid
            cross = np.where(prev_ok, np.clip((wi - wi[prev_c]) * 1000.0 - (span + span[prev_c]) / 2, 0, None), np.nan)
            # a slice's cross gap belongs to the window only if its previous
            # non-empty slice is inside the window too
            add_sum, add_n, add_max = np.zeros(n), np.zeros(n), np.full(n, np.nan)
            ar = np.arange(n)
            for j in range(W):  # slice k = i - j, window starts at i - W + 1
                k = ar - j
                valid = k >= 0
                kc = np.clip(k, 0, None)
                inside = valid & prev_ok[kc] & (prev_c[kc] >= ar - W + 1)
                c = np.where(inside, cross[kc], np.nan)
                add_sum += np.nan_to_num(c)
                add_n += inside
                add_max = np.fmax(add_max, c)
            gap_sum, gap_n = gap_sum + add_sum, gap_n + add_n
            out_max = np.fmax(out_max, add_max)
        with np.errstate(invalid="ignore", divide="ignore"):
            out[f"{d}_interarrival_time_mean"] = np.where(gap_n > 0, gap_sum / gap_n, np.nan)
        out[f"{d}_interarrival_time_min"] = np.where(gap_n > 0, out_min, np.nan)
        out[f"{d}_interarrival_time_max"] = np.where(gap_n > 0, out_max, np.nan)

    frac = df.frac_udp.to_numpy(float)
    with np.errstate(invalid="ignore", divide="ignore"):
        out["frac_udp"] = rsum(np.where(total > 0, frac, 0.0) * total) / rsum(total)
    new = df.num_new_flows.to_numpy(float)
    cont = df.num_continuing_flows.to_numpy(float)
    out["num_new_flows"] = rsum(new)
    if flows == "first":
        old = lag(cont, W - 1)
    else:  # maxold: older-than-window flows active in slice k >= continuing_k - new flows earlier in the window
        old = np.full(n, -np.inf)
        new_before = np.zeros(n)
        for j in range(W - 1, -1, -1):  # slice k = i - j, oldest first
            old = np.fmax(old, lag(cont, j) - new_before)
            new_before = new_before + lag(new, j, 0.0)
        old = np.clip(old, 0, None)
    out["num_flows"] = out["num_new_flows"] + old
    out["num_continuing_flows"] = old

    res = pd.DataFrame(out)
    res["session_id"] = sid
    res["label"] = df.label.to_numpy()
    res["end_s"] = wi + 1  # seconds since session start when this window closes
    res["window_index_10s"] = (wi - (W - 1)) // W
    res["aligned"] = (wi - (W - 1)) % W == 0
    return res[ok].reset_index(drop=True)


class Model:
    def __init__(self, path):
        self.booster = xgb.Booster()
        self.booster.load_model(path)
        base = os.path.splitext(path)[0]
        self.features = json.load(open(base + ".features.json"))
        self.classes = np.array(json.load(open(os.path.join(os.path.dirname(path), "classes.json"))))

    def predict(self, X):
        p = self.booster.predict(xgb.DMatrix(X[self.features].to_numpy(np.float32), missing=np.nan, feature_names=self.features))
        return self.classes[p.argmax(1)], p.max(1)


def simulate(df, need, of, conf):
    """When each session is first tagged under 'same label at >= conf in `need`
    of the last `of` windows': (end_s, label) per session, NaN/None if never.
    df is sorted by session then time and has pred/conf columns."""
    sid = df.session_id.to_numpy()
    n = len(df)
    first = np.r_[0, np.flatnonzero(sid[1:] != sid[:-1]) + 1]
    session_start = np.repeat(first, np.diff(np.r_[first, n]))
    ar = np.arange(n)
    lo = np.maximum(ar - of + 1, session_start)
    lab = df.pred.to_numpy()
    good = df.conf.to_numpy() >= conf
    hit = np.zeros(n, bool)
    for c in np.unique(lab):
        x = (lab == c) & good
        cs = np.r_[0, np.cumsum(x)]
        hit |= x & (cs[ar + 1] - cs[lo] >= need)
    h = df[hit].groupby("session_id", sort=False).first()
    sessions = pd.unique(sid)
    return h.end_s.reindex(sessions), h.pred.reindex(sessions)


def rule_row(name, split, df, need, of, conf, truth):
    t, lab = simulate(df, need, of, conf)
    tagged = t.notna()
    wrong = tagged & (lab != truth.reindex(lab.index))
    return dict(rule=name, split=split, need=need, of=of, conf=conf, sessions=len(t),
                tagged_frac=round(tagged.mean(), 4), wrong_label_frac=round(wrong.mean(), 4),
                t_p25=t.quantile(.25), t_median=t.median(), t_p75=t.quantile(.75))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--csv1", default="session_statistics_1_second_window_no_applayer.csv")
    ap.add_argument("--csv10", default="session_statistics_10_second_window_no_applayer.csv")
    ap.add_argument("--model", default="XGBoostModels/10s_no_applayer/final_shape_streaming.json")
    ap.add_argument("--fit-model", default="XGBoostModels/10s_no_applayer/final_shape_streaming_fitonly.json")
    ap.add_argument("--max-sessions", type=int, default=0, help="per split, for a quick try (0 = all)")
    args = ap.parse_args()

    labels = pd.read_csv(args.csv10, usecols=["session_id", "label"], dtype={"session_id": str}).groupby("session_id").label.first()
    train, test = split_sessions(labels, 0.2, 0)
    fit, val = split_sessions(labels.loc[train], 0.15, 0)
    splits = {"val": list(val), "test": list(test)}
    if args.max_sessions:
        splits = {k: v[:args.max_sessions] for k, v in splits.items()}
    keep = set(splits["val"]) | set(splits["test"])
    print(f"{len(labels)} sessions; val {len(splits['val'])}, test {len(splits['test'])}", flush=True)

    deployed, fitonly = Model(args.model), Model(args.fit_model)
    one = load(args.csv1, keep)
    ten_feat = pd.read_csv(args.csv10, usecols=["session_id", "window_index", "label", *deployed.features], dtype={"session_id": str})
    ten_feat = ten_feat[ten_feat.session_id.isin(keep)].sort_values(["session_id", "window_index"]).reset_index(drop=True)
    ten_feat["end_s"] = (ten_feat.window_index + 1) * W

    # 1. Check the rebuild against the real 10-second windows.
    checks, built = [], {}
    for ia in ("within", "est"):
        for fl in ("first", "maxold"):
            t0 = time.time()
            r = rebuild(one, ia, fl)
            built[(ia, fl)] = r
            al = r[r.aligned].merge(ten_feat.drop(columns=["label", "end_s"]), left_on=["session_id", "window_index_10s"], right_on=["session_id", "window_index"],
                                    suffixes=("", "_real"))
            row = dict(interarrival=ia, flows=fl, aligned_windows=len(al))
            for f in deployed.features:
                a, b = al[f].to_numpy(float), al[f + "_real"].to_numpy(float)
                both = ~np.isnan(a) & ~np.isnan(b)
                close = np.isclose(a[both], b[both], rtol=0.01, atol=1e-6)
                row[f"match_{f}"] = round((close.sum() + (np.isnan(a) & np.isnan(b)).sum()) / len(a), 4)
            for split, sess in splits.items():
                part = al[al.session_id.isin(sess)]
                for mname, m in (("fitonly", fitonly), ("deployed", deployed)):
                    real = part[[f + "_real" for f in m.features]].set_axis(m.features, axis=1)
                    row[f"{split}_acc_real_{mname}"] = round((m.predict(real)[0] == part.label).mean(), 4)
                    row[f"{split}_acc_rebuilt_{mname}"] = round((m.predict(part)[0] == part.label).mean(), 4)
            checks.append(row)
            print({k: v for k, v in row.items() if not k.startswith("match_")}, f"({time.time() - t0:.0f}s)", flush=True)
    os.makedirs("benchmarks", exist_ok=True)
    chk = pd.DataFrame(checks)
    chk.to_csv("benchmarks/sliding_window_check.csv", index=False)
    print(chk.filter(like="match_").T.to_string(), flush=True)
    # choose the variant on validation: rebuilt accuracy closest to the real windows'
    gap = (chk.val_acc_rebuilt_fitonly - chk.val_acc_real_fitonly).abs()
    best = chk.loc[gap.idxmin()]
    print(f"chosen on val: interarrival={best.interarrival}, flows={best.flows}", flush=True)
    r = built[(best.interarrival, best.flows)]

    # 2. Per-second predictions, and rules.
    rows = []
    truth = labels
    for split, sess in splits.items():
        part = r[r.session_id.isin(sess)].copy()
        tf = ten_feat[ten_feat.session_id.isin(set(part.session_id))].copy()
        for mname, m in (("fitonly", fitonly), ("deployed", deployed)):
            if split == "val" and mname == "deployed":
                continue  # in-sample
            part["pred"], part["conf"] = m.predict(part)
            tf["pred"], tf["conf"] = m.predict(tf)
            print(f"{split}/{mname}: sliding window accuracy {(part.pred == part.label).mean():.4f} "
                  f"({len(part)} windows), tumbling {(tf.pred == tf.label).mean():.4f}", flush=True)
            base = rule_row("tumbling 10s, 5 of 8 @0.93 (deployed rule)", split, tf, 5, 8, 0.93, truth)
            base["model"] = mname
            rows.append(base)
            print(base, flush=True)
            for conf in (0.93, 0.97, 0.99):  # tumbling with shorter rules, for the same amount of evidence
                for need, of in ((1, 1), (2, 2), (2, 3), (3, 3), (3, 4), (4, 5), (4, 6), (5, 8)):
                    row = rule_row(f"tumbling 10s, {need} of {of} @{conf}", split, tf, need, of, conf, truth)
                    row["model"] = mname
                    rows.append(row)
            for conf in (0.9, 0.93, 0.95, 0.97, 0.99):
                for need, of in ((1, 1), (3, 3), (5, 5), (5, 8), (10, 10), (10, 15), (15, 15), (20, 20), (30, 30), (40, 50)):
                    row = rule_row(f"sliding 10s/1s, {need} of {of} @{conf}", split, part, need, of, conf, truth)
                    row["model"] = mname
                    rows.append(row)
            pd.DataFrame(rows).to_csv("benchmarks/sliding_window_rules.csv", index=False)

    res = pd.DataFrame(rows)
    v = res[(res.split == "val") & (res.model == "fitonly")]
    vb = v[v.rule.str.startswith("tumbling 10s, 5 of 8 @0.93 (")].iloc[0]
    ok = v[(v.wrong_label_frac <= vb.wrong_label_frac) & (v.tagged_frac >= vb.tagged_frac) & v.rule.str.startswith("sliding")]
    print("\nvalidation baseline:", vb.to_dict())
    if len(ok):
        pick = ok.sort_values(["t_median", "wrong_label_frac"]).iloc[0]
        print("chosen on val (fastest with no more wrong labels and no fewer tags than the baseline):", pick.rule)
        t = res[(res.split == "test") & ((res.rule == pick.rule) | res.rule.str.startswith("tumbling"))]
        print(t.to_string())
    else:
        print("no sliding rule matched the baseline's wrong-label and tag rates on val")


if __name__ == "__main__":
    main()
