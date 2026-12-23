"""Group B: delivery-pattern features, computed from the original session pcaps.

The 2018-19 sessions' dump.pcap files hold every packet's timestamp, true
length, direction and protocol, which is all these features need, so they are
computed from the same dataset rather than collected anew. Windows line up with
session_statistics_10_second_window_no_applayer.csv: time zero is the session's
first parsed packet (as in core/window_features.py), packet direction comes from
the same FlowTracker, and rows are keyed by (session_id, window_index) for a join.

Features per 10 s window (download direction unless marked up_):
  down_burst_count            bursts: runs of download packets with gaps < 100 ms
  down_burst_bytes_min/max/mean
  down_burst_duration_mean/max  (s)
  down_burst_gap_mean/max     silence between consecutive bursts (ms)
  down_burst_largest_share    largest burst's share of the window's download bytes
  down_idle_fraction          share of the window's 100 ms slots with no download bytes
  down_slot_cv                coefficient of variation of download bytes per 100 ms slot
  down_slot_peak_to_mean      busiest slot / mean slot
  down_fullsize_share         share of download packets >= 90 % of the window's largest
                              (relative, so the MTU change seen live doesn't shift it)
  up_request_count            upload "requests": groups of upload packets with payload
                              >= 150 B (larger than ACKs), packets < 100 ms apart = one
  up_request_interval_mean/max  time between consecutive requests (ms)
All are cheap on a router: running counters plus 100 slot counters per window.

Run on the Linux box from the repo root:
  taskset -c 10-31 ~/.venv/bin/python src/scripts/delivery_features.py --workers 20
  (--limit N for a quick try). Output: delivery_features_10_second_window.csv
"""
import argparse
import os
import sys
import time
from concurrent.futures import ProcessPoolExecutor, as_completed

import numpy as np
import pandas as pd

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "core"))
from flow_tracker import FlowTracker  # noqa: E402
from packet_parser import parse_packet  # noqa: E402
from pcap_reader import read_packets  # noqa: E402

W = 10.0          # window length (s)
SLOT = 0.1        # slot length for idle/variability (s)
BURST_GAP = 0.1   # a gap this long ends a burst (s)
REQ_MIN = 150     # upload payload this large counts as a request (B)
REQ_GAP = 0.1     # request packets closer than this are one request (s)
FEATURES = ["down_burst_count", "down_burst_bytes_min", "down_burst_bytes_max", "down_burst_bytes_mean",
            "down_burst_duration_mean", "down_burst_duration_max", "down_burst_gap_mean", "down_burst_gap_max",
            "down_burst_largest_share", "down_idle_fraction", "down_slot_cv", "down_slot_peak_to_mean",
            "down_fullsize_share", "up_request_count", "up_request_interval_mean", "up_request_interval_max"]


def runs(ts, gap):
    """Start/end indices of runs of timestamps separated by < gap."""
    if len(ts) == 0:
        return np.array([], int), np.array([], int)
    breaks = np.flatnonzero(np.diff(ts) >= gap)
    starts = np.r_[0, breaks + 1]
    ends = np.r_[breaks, len(ts) - 1]
    return starts, ends


def window_features(dts, dlen, uts, upay, w_start):
    f = dict.fromkeys(FEATURES, np.nan)
    nslots = int(round(W / SLOT))
    if len(dts):
        s, e = runs(dts, BURST_GAP)
        cum = np.r_[0, np.cumsum(dlen)]
        bbytes = cum[e + 1] - cum[s]
        bdur = dts[e] - dts[s]
        f["down_burst_count"] = len(s)
        f["down_burst_bytes_min"], f["down_burst_bytes_max"], f["down_burst_bytes_mean"] = bbytes.min(), bbytes.max(), bbytes.mean()
        f["down_burst_duration_mean"], f["down_burst_duration_max"] = bdur.mean(), bdur.max()
        if len(s) > 1:
            gaps = (dts[s[1:]] - dts[e[:-1]]) * 1000
            f["down_burst_gap_mean"], f["down_burst_gap_max"] = gaps.mean(), gaps.max()
        f["down_burst_largest_share"] = bbytes.max() / dlen.sum()
        slot = np.minimum(((dts - w_start) / SLOT).astype(int), nslots - 1)
        per_slot = np.bincount(slot, weights=dlen, minlength=nslots)
        mean = per_slot.mean()
        f["down_idle_fraction"] = float((per_slot == 0).mean())
        f["down_slot_cv"] = per_slot.std() / mean if mean > 0 else np.nan
        f["down_slot_peak_to_mean"] = per_slot.max() / mean if mean > 0 else np.nan
        f["down_fullsize_share"] = float((dlen >= 0.9 * dlen.max()).mean())
    else:
        f["down_burst_count"] = 0
        f["down_idle_fraction"] = 1.0
    req_ts = uts[upay >= REQ_MIN]
    if len(req_ts):
        s, _ = runs(req_ts, REQ_GAP)
        f["up_request_count"] = len(s)
        if len(s) > 1:
            iv = np.diff(req_ts[s]) * 1000
            f["up_request_interval_mean"], f["up_request_interval_max"] = iv.mean(), iv.max()
    else:
        f["up_request_count"] = 0
    return f


def session_rows(session_dir):
    sid = os.path.basename(session_dir.rstrip("/"))
    packets = [p for p in (parse_packet(raw) for raw in read_packets(os.path.join(session_dir, "dump.pcap"))) if p is not None]
    if not packets:
        return sid, []
    tracker = FlowTracker()
    ts = np.empty(len(packets))
    ln = np.empty(len(packets))
    pay = np.empty(len(packets))
    up = np.empty(len(packets), bool)
    for i, p in enumerate(packets):
        _, direction, _ = tracker.process(p)
        ts[i], ln[i], pay[i], up[i] = p.timestamp, p.wire_len, p.payload_size, direction == "up"
    t0 = ts[0]
    rel = ts - t0
    widx = (rel // W).astype(int)
    rows = []
    for w in range(widx.max() + 1):
        m = widx == w
        d, u = m & ~up, m & up
        row = window_features(rel[d], ln[d], rel[u], pay[u], w * W)
        row.update(session_id=sid, window_index=w)
        rows.append(row)
    return sid, rows


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--source-dir", default="/mnt/NAS/salmo-trutta/traces")
    ap.add_argument("--sessions-from", default="session_statistics_10_second_window_no_applayer.csv",
                    help="only the sessions in this dataset (controlled experiments are already excluded there)")
    ap.add_argument("--output", default="delivery_features_10_second_window.csv")
    ap.add_argument("--workers", type=int, default=20)
    ap.add_argument("--limit", type=int, default=0)
    args = ap.parse_args()

    sessions = pd.read_csv(args.sessions_from, usecols=["session_id"], dtype=str).session_id.unique()
    done = set()
    if os.path.exists(args.output):
        done = set(pd.read_csv(args.output, usecols=["session_id"], dtype=str).session_id.unique())
    todo = [s for s in sessions if s not in done]
    if args.limit:
        todo = todo[:args.limit]
    print(f"{len(sessions)} sessions in the dataset, {len(done)} already done, {len(todo)} to do", flush=True)
    header = not os.path.exists(args.output)
    t0, n, failed = time.time(), 0, 0
    with ProcessPoolExecutor(max_workers=args.workers) as pool:
        futures = {pool.submit(session_rows, os.path.join(args.source_dir, s)): s for s in todo}
        for fut in as_completed(futures):
            try:
                sid, rows = fut.result()
            except Exception as exc:
                failed += 1
                print(f"failed {futures[fut]}: {exc}", flush=True)
                continue
            if rows:
                pd.DataFrame(rows)[["session_id", "window_index", *FEATURES]].to_csv(args.output, mode="a", header=header, index=False)
                header = False
            n += 1
            if n % 200 == 0:
                rate = n / (time.time() - t0)
                print(f"{n}/{len(todo)} sessions, {rate:.1f}/s, ~{(len(todo) - n) / rate / 60:.0f} min left", flush=True)
    print(f"done: {n} sessions, {failed} failed, {time.time() - t0:.0f}s", flush=True)


if __name__ == "__main__":
    main()
