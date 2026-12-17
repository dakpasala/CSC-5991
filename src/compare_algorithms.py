"""Compare learning algorithms on the deployed 28 traffic-shape features (10-second windows).

Same data and session split as train_xgboost_ablation.py: every model trains on the
fit sessions, uses the validation sessions for early stopping / its one setting, and
is reported on the test sessions. Hyperparameters are standard ones, not tuned per
algorithm, so this compares model families at sensible settings.

For each model: test accuracy and macro F1, model size (serialized), and prediction
cost on one CPU thread, both per row in a batch and for a single row (the router
scores one window of one connection at a time).

Run on the Linux box from the repo root:
  taskset -c 0-9 ~/.venv/bin/python src/compare_algorithms.py --n-jobs 10
Output: benchmarks/algorithm_comparison.csv
"""
import argparse
import io
import os
import pickle
import time

import numpy as np
import pandas as pd
from sklearn.ensemble import RandomForestClassifier
from sklearn.impute import SimpleImputer
from sklearn.linear_model import LogisticRegression
from sklearn.metrics import accuracy_score, f1_score
from sklearn.neural_network import MLPClassifier
from sklearn.pipeline import make_pipeline
from sklearn.preprocessing import FunctionTransformer, StandardScaler
from sklearn.tree import DecisionTreeClassifier

from train_xgboost_ablation import load_splits


def pickled_size(model):
    return len(pickle.dumps(model))


def linear_prep():
    # every shape feature is a non-negative count, size or time: log1p tames the heavy tails
    return [SimpleImputer(strategy="median"), FunctionTransformer(np.log1p), StandardScaler()]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--csv", default="session_statistics_10_second_window_no_applayer.csv")
    ap.add_argument("--features", default="benchmarks/feature_sets/shape_streaming.txt")
    ap.add_argument("--n-jobs", type=int, default=10)
    ap.add_argument("--only", default="", help="comma-separated model names to run (default: all)")
    args = ap.parse_args()

    features = [l.strip() for l in open(args.features) if l.strip() and not l.startswith("#")]
    splits = load_splits(args.csv, "no_applayer", 0.2, 0.15, 0)
    X = {k: v[0][features].apply(pd.to_numeric, errors="coerce").astype(np.float32) for k, v in splits.items()}
    classes = sorted(splits["fit"][1].unique())
    enc = {c: i for i, c in enumerate(classes)}
    y = {k: v[1].map(enc).to_numpy() for k, v in splits.items()}
    print(f"{len(features)} features, classes {classes}", flush=True)

    import xgboost as xgb
    import lightgbm as lgb
    from catboost import CatBoostClassifier

    def fit_xgb():
        m = xgb.XGBClassifier(n_estimators=2000, learning_rate=0.1, max_depth=8, tree_method="hist", early_stopping_rounds=50,
                              eval_metric="mlogloss", n_jobs=args.n_jobs, random_state=0)
        m.fit(X["fit"], y["fit"], eval_set=[(X["val"], y["val"])], verbose=False)
        raw = m.get_booster().save_raw("json")
        return m, len(raw), f"{m.best_iteration + 1} rounds x {len(classes)} trees, depth 8"

    def fit_lgb():
        m = lgb.LGBMClassifier(n_estimators=2000, learning_rate=0.1, num_leaves=127, n_jobs=args.n_jobs, random_state=0, verbose=-1)
        m.fit(X["fit"], y["fit"], eval_set=[(X["val"], y["val"])], callbacks=[lgb.early_stopping(50, verbose=False)])
        return m, len(m.booster_.model_to_string()), f"{m.best_iteration_} rounds, 127 leaves"

    def fit_cat():
        m = CatBoostClassifier(iterations=2000, learning_rate=0.1, depth=8, thread_count=args.n_jobs, random_seed=0,
                               early_stopping_rounds=50, verbose=False)
        m.fit(X["fit"], y["fit"], eval_set=(X["val"], y["val"]))
        path = "/tmp/compare_algorithms_cat.cbm"
        m.save_model(path)
        size = os.path.getsize(path)
        os.remove(path)
        return m, size, f"{m.get_best_iteration() + 1} rounds, depth 8"

    def fit_rf():
        m = RandomForestClassifier(n_estimators=200, min_samples_leaf=5, n_jobs=args.n_jobs, random_state=0)
        m.fit(X["fit"], y["fit"])
        return m, pickled_size(m), "200 trees, min 5 samples per leaf"

    def fit_tree():
        # depth chosen on validation
        best = None
        for d in (6, 8, 10, 12, 16, 20):
            m = DecisionTreeClassifier(max_depth=d, min_samples_leaf=5, random_state=0).fit(X["fit"], y["fit"])
            acc = accuracy_score(y["val"], m.predict(X["val"]))
            if best is None or acc > best[0]:
                best = (acc, d, m)
        return best[2], pickled_size(best[2]), f"depth {best[1]} (chosen on val)"

    def fit_logreg():
        m = make_pipeline(*linear_prep(), LogisticRegression(max_iter=2000, C=1.0))
        m.fit(X["fit"], y["fit"])
        return m, pickled_size(m), "multinomial, log1p + standardized"

    def fit_mlp():
        m = make_pipeline(*linear_prep(), MLPClassifier(hidden_layer_sizes=(128, 64), early_stopping=True, max_iter=200, random_state=0))
        m.fit(X["fit"], y["fit"])
        return m, pickled_size(m), "2 hidden layers (128, 64), log1p + standardized"

    models = {"xgboost": fit_xgb, "lightgbm": fit_lgb, "catboost": fit_cat, "random_forest": fit_rf,
              "decision_tree": fit_tree, "logistic_regression": fit_logreg, "mlp": fit_mlp}
    if args.only:
        models = {k: v for k, v in models.items() if k in args.only.split(",")}

    out_path = "benchmarks/algorithm_comparison.csv"
    os.makedirs("benchmarks", exist_ok=True)
    rows = []
    for name, fit in models.items():
        t0 = time.time()
        model, size, desc = fit()
        fit_s = time.time() - t0
        # one thread for timing (the router evaluates one window at a time)
        if name == "catboost":  # can't change params once fitted; takes the thread count per call
            predict = lambda data: model.predict(data, thread_count=1)
        else:
            target = model.steps[-1][1] if hasattr(model, "steps") else model
            if "n_jobs" in target.get_params():
                target.set_params(n_jobs=1)
            predict = model.predict
        pred_val = np.asarray(predict(X["val"])).ravel()
        t1 = time.time()
        pred = np.asarray(predict(X["test"])).ravel()
        batch_us = (time.time() - t1) / len(X["test"]) * 1e6
        sample = X["test"].iloc[:300]
        t2 = time.time()
        for i in range(len(sample)):
            predict(sample.iloc[i:i + 1])
        single_us = (time.time() - t2) / len(sample) * 1e6
        row = dict(model=name, settings=desc, val_accuracy=round(accuracy_score(y["val"], pred_val), 4),
                   test_accuracy=round(accuracy_score(y["test"], pred), 4), test_macro_f1=round(f1_score(y["test"], pred, average="macro"), 4),
                   model_mb=round(size / 1e6, 2), fit_seconds=round(fit_s), predict_us_per_row_batch=round(batch_us, 2),
                   predict_us_single_row=round(single_us, 1))
        for c in classes:
            mask = y["test"] == enc[c]
            row[f"recall_{c}"] = round((pred[mask] == enc[c]).mean(), 4)
        rows.append(row)
        print(row, flush=True)
        pd.DataFrame(rows).to_csv(out_path, index=False)
    print(pd.DataFrame(rows).drop(columns="settings").to_string(index=False))


if __name__ == "__main__":
    main()
