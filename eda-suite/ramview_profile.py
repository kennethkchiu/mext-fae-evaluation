#!/usr/bin/env python3
"""Reduce RAM View scrapes from both arms into one JSON for the deck charts.

Usage:
  python3 ramview_profile.py \
      --arm baseline /tmp/abrv_baseline.jsonl results/abrv_marks_baseline_*.csv \
      --arm mext5050 /tmp/abrv_mext5050.jsonl results/abrv_marks_mext5050_*.csv \
      --ab results/ab_baseline_*.csv results/ab_mext5050_*.csv \
      --out results/ramview_profile.json

WHY THE SETTLE WINDOW
  A page cannot land in the ">=5 min" bucket until the run has been going for
  5 minutes. Averaging over the whole run therefore drags the cold fraction
  toward zero for reasons that have nothing to do with the workload — that is
  the artifact that made every workload look 0% cold in RESULTS_LOG 7.13.
  So we only average scrapes taken at least SETTLE seconds after the workload
  started, and we report how many scrapes survived that filter.
"""
import argparse
import csv
import glob
import json
import sys
from collections import defaultdict

TEMP = "sys_mem_temperature_ipt_temp_bucket_kb"
BUCKETS = ["<15 sec", "<1 min", "<2 min", "<3 min", "<5 min", ">=5 min"]
EXCLUDE = {"Untrackable", "Unknown"}     # free memory / unattributed
SETTLE = 330                              # 5.5 min, so ">=5 min" can populate


def load_scrapes(path):
    out = []
    with open(path) as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                rec = json.loads(line)
            except json.JSONDecodeError:
                continue
            b = {}
            for m in rec.get("metrics", []):
                if m.get("name") != TEMP:
                    continue
                for p in m.get("points", []):
                    lab = (p.get("attrs") or {}).get("label")
                    if lab:
                        b[lab] = (p.get("value") or 0) / 1048576.0   # KiB -> GiB
            if b:
                out.append((rec.get("t", 0), b))
    return out


def load_marks(pattern):
    hits = sorted(glob.glob(pattern))
    if not hits:
        return {}
    spans = defaultdict(dict)
    with open(hits[-1], newline="") as fh:
        for row in csv.DictReader(fh):
            spans[row["workload"]][row["phase"]] = float(row["epoch"])
    return {w: (v["start"], v["stop"])
            for w, v in spans.items() if "start" in v and "stop" in v}


def profile(scrapes, spans, arm):
    out = []
    for w, (t0, t1) in sorted(spans.items()):
        sel = [b for (t, b) in scrapes if t0 + SETTLE <= t <= t1]
        settled = True
        if not sel:
            # Run never reached the settle window. Fall back to the whole run
            # and SAY SO, rather than silently reporting an unaged profile.
            sel = [b for (t, b) in scrapes if t0 <= t <= t1]
            settled = False
        if not sel:
            continue
        acc = defaultdict(float)
        for b in sel:
            for k, v in b.items():
                acc[k] += v
        avg = {k: v / len(sel) for k, v in acc.items()}
        tracked = sum(v for k, v in avg.items() if k not in EXCLUDE)
        if tracked <= 0.5:
            continue
        hot = avg.get("<15 sec", 0.0)
        cold = avg.get(">=5 min", 0.0)
        warm = max(0.0, tracked - hot - cold)
        out.append({
            "workload": w.replace("_mem", ""),
            "arm": "no MEXT" if arm == "baseline" else "MEXT 50/50",
            "arm_key": arm,
            "scrapes": len(sel),
            "settled": settled,
            "tracked_gb": round(tracked, 1),
            "hot_gb": round(hot, 1), "warm_gb": round(warm, 1), "cold_gb": round(cold, 1),
            "hot_pct": round(100 * hot / tracked, 1),
            "warm_pct": round(100 * warm / tracked, 1),
            "cold_pct": round(100 * cold / tracked, 1),
            "buckets_gb": {b: round(avg.get(b, 0.0), 1) for b in BUCKETS},
        })
    return out


def load_demand(pattern):
    """Mean cold_demand_GBps over kept runs — the rate the workload pulls on
    its cold tier. This is what actually predicts the MEXT verdict; the cold
    FRACTION does not (both workloads here exceed 93% cold)."""
    hits = sorted(glob.glob(pattern))
    if not hits:
        return {}
    vals = defaultdict(list)
    with open(hits[-1], newline="") as fh:
        for row in csv.DictReader(fh):
            if row.get("kept") != "yes":
                continue
            d = (row.get("cold_demand_GBps") or "").strip()
            if d:
                try:
                    vals[row["workload"]].append(float(d))
                except ValueError:
                    pass
    return {w.replace("_mem", ""): sum(v) / len(v) for w, v in vals.items() if v}


def load_ab(pattern):
    hits = sorted(glob.glob(pattern))
    if not hits:
        return {}
    times = defaultdict(list)
    with open(hits[-1], newline="") as fh:
        for row in csv.DictReader(fh):
            if row.get("kept") != "yes":
                continue
            t = (row.get("time_s") or "").strip()
            if t:
                try:
                    times[row["workload"]].append(float(t))
                except ValueError:
                    pass
    return {w.replace("_mem", ""): sum(v) / len(v) for w, v in times.items() if v}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--arm", nargs=3, action="append", metavar=("ARM", "JSONL", "MARKS"),
                    required=True)
    ap.add_argument("--ab", nargs=2, metavar=("BASE_CSV", "MEXT_CSV"))
    ap.add_argument("--out", default="results/ramview_profile.json")
    a = ap.parse_args()

    profiles = []
    for arm, jsonl, marks in a.arm:
        sc = load_scrapes(jsonl)
        sp = load_marks(marks)
        if not sc:
            print(f"warning: no scrapes for {arm} ({jsonl})", file=sys.stderr)
        if not sp:
            print(f"warning: no marks for {arm} ({marks})", file=sys.stderr)
        profiles.extend(profile(sc, sp, arm))

    data = {"profiles": profiles, "ab": []}

    if a.ab:
        base, mext = load_ab(a.ab[0]), load_ab(a.ab[1])
        cold_by_wl = {p["workload"]: p["cold_pct"]
                      for p in profiles if p["arm_key"] == "mext5050"}
        # Cold DEMAND RATE, not just cold fraction. Both workloads here are
        # >93% cold, so the fraction alone does not discriminate at all — what
        # separates them is how hard they pull on that cold region.
        dem = load_demand(a.ab[1])
        for w in sorted(set(base) & set(mext)):
            data["ab"].append({
                "workload": w,
                "baseline_s": round(base[w], 2),
                "mext_s": round(mext[w], 2),
                "pct_of_pure_dram": round(100 * base[w] / mext[w], 1),
                "slowdown_x": round(mext[w] / base[w], 2),
                "cold_pct_mext": cold_by_wl.get(w, 0.0),
                "cold_demand_gbps": round(dem.get(w, 0.0), 2),
            })

    with open(a.out, "w") as fh:
        json.dump(data, fh, indent=2)

    print(f"\nwrote {a.out}\n")
    print(f"{'workload':12}{'arm':12}{'n':>4}{'tracked':>9}{'hot':>8}{'warm':>8}{'cold':>8}  settled")
    print("-" * 74)
    for p in profiles:
        print(f"{p['workload']:12}{p['arm']:12}{p['scrapes']:>4}{p['tracked_gb']:>9.1f}"
              f"{p['hot_pct']:>7.1f}%{p['warm_pct']:>7.1f}%{p['cold_pct']:>7.1f}%"
              f"  {'yes' if p['settled'] else 'NO - unaged, do not quote cold%'}")
    if data["ab"]:
        print()
        print(f"{'workload':12}{'no MEXT':>10}{'MEXT':>10}{'% pure':>9}{'cold%':>8}")
        print("-" * 49)
        for r in data["ab"]:
            print(f"{r['workload']:12}{r['baseline_s']:>10.2f}{r['mext_s']:>10.2f}"
                  f"{r['pct_of_pure_dram']:>8.1f}%{r['cold_pct_mext']:>7.1f}%")
    print()


if __name__ == "__main__":
    main()
