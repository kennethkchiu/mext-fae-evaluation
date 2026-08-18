#!/usr/bin/env python3
"""Turn RAM View scrapes into a per-workload page-temperature profile.

Usage:  python3 ramview_analyze.py /tmp/ramview.jsonl results/ramview_marks_*.csv

WHAT THIS ANSWERS
  For each EDA workload: how much of its resident memory was actually COLD
  while it ran? That is the property the whole MEXT recommendation turns on,
  and until now we only inferred it from runtime. RAM View's Idle Page Tracking
  scanner measures it.

HOW TO READ THE OUTPUT
  Memory is bucketed by time since last access. "hot" is everything touched in
  the last 15 s; "cold" is the >=5 min bucket. A workload with a large cold
  fraction has something for MEXT to tier. One where everything stays warm does
  not, no matter how large its footprint.

CAVEATS THAT MATTER
  * IPT tracks ALLOCATED pages only. Free memory shows as "Untrackable" and is
    excluded from the percentages below — otherwise an idle box would look 99%
    cold.
  * The scanner samples ~0.13% of pages, so these are estimates with sampling
    error. Treat a few points of difference as noise.
  * Buckets are cumulative-exclusive: "<1 min" means "not touched in 15 s but
    touched within 1 min".
"""
import csv
import json
import sys
from collections import defaultdict

TEMP = "sys_mem_temperature_ipt_temp_bucket_kb"
# Buckets that represent real, trackable memory, in increasing coldness.
ORDER = ["<15 sec", "<1 min", "<2 min", "<3 min", "<5 min", ">=5 min"]
EXCLUDE = {"Untrackable", "Unknown"}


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
            buckets = {}
            for m in rec.get("metrics", []):
                if m.get("name") != TEMP:
                    continue
                for p in m.get("points", []):
                    lab = (p.get("attrs") or {}).get("label")
                    if lab:
                        buckets[lab] = (p.get("value") or 0) / 1048576.0  # KiB->GiB
            if buckets:
                out.append((rec.get("t", 0), buckets))
    return out


def load_marks(path):
    spans = defaultdict(dict)
    with open(path, newline="") as fh:
        for row in csv.DictReader(fh):
            spans[row["workload"]][row["phase"]] = float(row["epoch"])
    return {w: (v["start"], v["stop"])
            for w, v in spans.items() if "start" in v and "stop" in v}


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    scrapes = load_scrapes(sys.argv[1])
    spans = load_marks(sys.argv[2])
    if not scrapes:
        sys.exit("no temperature scrapes found — was mextviewd running?")
    if not spans:
        sys.exit("no complete start/stop marks found")

    print()
    print("MEXT RAM View — page temperature while each EDA workload ran")
    print("=" * 96)
    print(f"{'workload':16}{'n':>4}{'tracked GB':>12}{'hot<15s':>10}"
          f"{'warm':>8}{'cold>=5m':>10}   what RAM View shows")
    print("-" * 96)

    rows = []
    for w, (t0, t1) in spans.items():
        sel = [b for (t, b) in scrapes if t0 <= t <= t1]
        if not sel:
            print(f"{w:16}{0:>4}   no scrapes inside the run window")
            continue
        # Average each bucket across the run.
        acc = defaultdict(float)
        for b in sel:
            for k, v in b.items():
                acc[k] += v
        avg = {k: v / len(sel) for k, v in acc.items()}
        tracked = sum(v for k, v in avg.items() if k not in EXCLUDE)
        if tracked <= 0.5:
            print(f"{w:16}{len(sel):>4}   nothing trackable (workload too small?)")
            continue
        hot = avg.get("<15 sec", 0.0)
        cold = avg.get(">=5 min", 0.0)
        warm = tracked - hot - cold
        hp, wp, cp = (100 * hot / tracked, 100 * warm / tracked, 100 * cold / tracked)
        if cp >= 40:
            note = "large cold tier — MEXT has something to move"
        elif cp >= 15:
            note = "some cold data"
        elif hp >= 70:
            note = "almost everything hot — nothing to tier"
        else:
            note = "mostly warm — re-touched before it can cool"
        rows.append((w, len(sel), tracked, hp, wp, cp, note))
        print(f"{w:16}{len(sel):>4}{tracked:>12.1f}{hp:>9.1f}%{wp:>7.1f}%"
              f"{cp:>9.1f}%   {note}")

    print("-" * 96)
    print("hot = touched in the last 15 s | cold = untouched for >=5 min")
    print("Free memory (Untrackable) and Unknown are excluded from the percentages.")
    print("IPT samples ~0.13% of pages — treat small differences as noise.\n")

    if rows:
        rows.sort(key=lambda r: -r[5])
        print("Ranked by cold fraction — this is the MEXT opportunity, measured:")
        for w, _, tracked, hp, wp, cp, _ in rows:
            bar = "#" * int(cp / 2)
            print(f"  {w:16} {cp:5.1f}% cold  {bar}")
        print()


if __name__ == "__main__":
    main()
