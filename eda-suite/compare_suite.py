#!/usr/bin/env python3
"""Pair two suite CSVs (one per arm) into a per-tool MEXT recommendation.

Usage:  python3 compare_suite.py <baseline.csv> <mext5050.csv> [--json out.json]

Both arms must have been produced by run_suite.sh at the same footprint. The
whole point of this script is that the verdict is per WORKLOAD, not global:
AMD's EDA table spans tools whose memory shapes differ by orders of magnitude,
and a single "MEXT is good/bad" answer would be wrong for most of them.

VERDICT BANDS (ratio = baseline_time / mext_time, i.e. fraction of pure-DRAM
performance retained):

  >= 90%   DEPLOY        the cost is inside MEXT's own claimed 85-95% band
  80-90%   CONSIDER      real cost; justify it with the capacity it buys
  60-80%   CAUTION       only worth it if the job cannot otherwise run
  <  60%   AVOID         the tiering is costing more than the capacity is worth

These bands are a reporting convention, not a measurement. They exist so two
FAEs reading the same CSV reach the same recommendation.
"""
import argparse
import csv
import json
import sys
from collections import defaultdict

# Why each workload is in the suite, and what its shape predicts. Printed
# alongside the measurement so a reader can see whether the number matches the
# mechanism — a surprising result usually means the model is wrong, not MEXT.
NOTES = {
    "redhawk_mem":   ("IR/EM analysis",      "960 GB aggregate; AMD lists 'disk' as a lever - already spilling"),
    "formality_mem": ("Formal equivalence",  "720 GB; proven cones retire permanently - growing cold region"),
    "primesim_mem":  ("SPICE transient",     "684 GB; waveform history is append-only, never re-read"),
    "synth_mem":     ("Logic synthesis",     "672 GB; whole netlist under transformation, only the .lib is cold"),
    "atpg_mem":      ("Test pattern gen",    "576 GB; fault list collapses but the circuit stays hot"),
    "vcs_mem":       ("RTL simulation",      "432 GB; AMD lists memory LATENCY as a lever - flash is wrong"),
    "calibre_mem":   ("Physical DRC",        "384 GB; streams the whole layout every rule pass - no cold tier"),
    "sta_mem":       ("Static timing",       "323 GB; re-walks the same graph per corner"),
}


def load(path):
    """Return {workload: [kept times]}. Only rows marked kept=yes count."""
    times = defaultdict(list)
    with open(path, newline="") as fh:
        for row in csv.DictReader(fh):
            if row.get("kept") != "yes":
                continue
            t = (row.get("time_s") or "").strip()
            if not t:
                continue
            try:
                times[row["workload"]].append(float(t))
            except ValueError:
                pass
    return times


def band(pct):
    if pct is None:
        return "NO DATA", ""
    if pct >= 90:
        return "DEPLOY", "inside MEXT's claimed 85-95% band"
    if pct >= 80:
        return "CONSIDER", "real cost - justify with the capacity it buys"
    if pct >= 60:
        return "CAUTION", "only if the job cannot otherwise run"
    return "AVOID", "tiering costs more than the capacity is worth"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("baseline")
    ap.add_argument("mext")
    ap.add_argument("--json", dest="js")
    a = ap.parse_args()

    b, m = load(a.baseline), load(a.mext)
    names = sorted(set(b) | set(m))
    if not names:
        sys.exit("no kept rows in either CSV - did the runs fail?")

    rows = []
    for w in names:
        bt = sum(b[w]) / len(b[w]) if b.get(w) else None
        mt = sum(m[w]) / len(m[w]) if m.get(w) else None
        pct = (bt / mt * 100) if (bt and mt) else None
        # Spread is the honest error bar. With n=2 it is a range, not a stdev,
        # and it is reported so nobody reads 3 significant figures into a ratio
        # that moved 2% between runs.
        def spread(v):
            return ((max(v) - min(v)) / (sum(v) / len(v)) * 100) if v and len(v) > 1 else 0.0
        v, why = band(pct)
        rows.append({
            "workload": w,
            "tool": NOTES.get(w, ("", ""))[0],
            "shape": NOTES.get(w, ("", ""))[1],
            "baseline_s": bt, "mext_s": mt,
            "baseline_spread_pct": spread(b.get(w, [])),
            "mext_spread_pct": spread(m.get(w, [])),
            "pct_of_pure_dram": pct,
            "slowdown_x": (mt / bt) if (bt and mt) else None,
            "verdict": v, "rationale": why,
            "n_baseline": len(b.get(w, [])), "n_mext": len(m.get(w, [])),
        })

    rows.sort(key=lambda r: (r["pct_of_pure_dram"] is None, -(r["pct_of_pure_dram"] or 0)))

    w1 = max(len(r["workload"]) for r in rows)
    print()
    print("MEXT per-workload recommendation — % of pure-DRAM performance retained")
    print("=" * 108)
    print(f"{'workload':<{w1}}  {'tool':<20} {'no MEXT':>10} {'MEXT':>10} {'% pure':>8} {'x':>6}  verdict")
    print("-" * 108)
    for r in rows:
        bs = f"{r['baseline_s']:.2f}s" if r["baseline_s"] else "-"
        ms = f"{r['mext_s']:.2f}s" if r["mext_s"] else "-"
        pc = f"{r['pct_of_pure_dram']:.1f}%" if r["pct_of_pure_dram"] else "-"
        sx = f"{r['slowdown_x']:.2f}" if r["slowdown_x"] else "-"
        print(f"{r['workload']:<{w1}}  {r['tool']:<20} {bs:>10} {ms:>10} {pc:>8} {sx:>6}  {r['verdict']}")
    print("-" * 108)

    print("\nWhy each result looks the way it does:")
    for r in rows:
        if r["pct_of_pure_dram"]:
            print(f"  {r['workload']:<{w1}}  {r['shape']}")

    print("\nSpread across kept runs (the honest error bar):")
    for r in rows:
        if r["n_baseline"] or r["n_mext"]:
            print(f"  {r['workload']:<{w1}}  baseline {r['baseline_spread_pct']:.2f}% (n={r['n_baseline']})"
                  f"   MEXT {r['mext_spread_pct']:.2f}% (n={r['n_mext']})")

    print("\nBands: >=90% DEPLOY | 80-90% CONSIDER | 60-80% CAUTION | <60% AVOID")
    print("A verdict is per WORKLOAD. Do not generalise one tool's result to a farm.\n")

    if a.js:
        with open(a.js, "w") as fh:
            json.dump(rows, fh, indent=2)
        print(f"wrote {a.js}")


if __name__ == "__main__":
    main()
