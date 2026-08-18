#!/usr/bin/env python3
"""RAM View bucket-migration timeline — the chart that exposes a dead allocation.

Plots GB per temperature bucket over the life of a run. A LIVE working set keeps
pages spread across several buckets. A region that was first-touched and then
abandoned migrates as ONE cohort, lock-step, at exactly the rate a clock ages it.
That signature is what caught the primesim benchmark defect (RESULTS_LOG 7.17).

Usage:  python3 build/ramview_timeline_chart.py <scrapes.jsonl> <marks.csv> <workload> <out.png>
"""
import csv
import json
import sys

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt          # noqa: E402

BLACK, WHITE, GRAY2 = "#000000", "#FFFFFF", "#9D9FA2"
# Cool -> warm as pages age, so the migration reads left-to-right in the legend.
BUCKETS = [("<15 sec", "#ED1C24"), ("<1 min", "#F26522"), ("<2 min", "#C1A968"),
           ("<3 min", "#7FB800"), ("<5 min", "#00C2DE"), (">=5 min", "#A6CE39")]
TEMP = "sys_mem_temperature_ipt_temp_bucket_kb"


def main():
    jsonl, marks_csv, workload, out = sys.argv[1:5]

    spans = {}
    with open(marks_csv, newline="") as fh:
        for row in csv.DictReader(fh):
            spans.setdefault(row["workload"], {})[row["phase"]] = float(row["epoch"])
    t0 = spans[workload]["start"]
    t1 = spans[workload].get("stop", t0 + 1e9)

    series = {b: [] for b, _ in BUCKETS}
    times = []
    with open(jsonl) as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                rec = json.loads(line)
            except json.JSONDecodeError:
                continue
            t = rec.get("t", 0)
            if not (t0 - 20 <= t <= t1 + 10):
                continue
            vals = {}
            for m in rec.get("metrics", []):
                if m.get("name") != TEMP:
                    continue
                for p in m.get("points", []):
                    lab = (p.get("attrs") or {}).get("label")
                    if lab:
                        vals[lab] = (p.get("value") or 0) / 1048576.0
            if not vals:
                continue
            times.append(t - t0)
            for b, _ in BUCKETS:
                series[b].append(vals.get(b, 0.0))

    fig, ax = plt.subplots(figsize=(11.0, 4.0), dpi=200)
    fig.patch.set_facecolor(BLACK)
    for b, col in BUCKETS:
        ax.plot(times, series[b], lw=2.2, color=col, label=b)

    ax.set_facecolor(BLACK)
    for s in ax.spines.values():
        s.set_color(GRAY2); s.set_linewidth(0.8)
    ax.tick_params(colors=GRAY2, labelsize=9)
    for t in list(ax.get_xticklabels()) + list(ax.get_yticklabels()):
        t.set_color(WHITE)
    ax.set_xlabel("seconds into the run", color=WHITE, fontsize=10)
    ax.set_ylabel("GB in bucket", color=WHITE, fontsize=10)
    ax.set_title("RAM View bucket migration — one ~394 GB block moving lock-step,\n"
                 "the signature of memory touched once and abandoned",
                 color=WHITE, fontsize=12.5, fontweight="bold", pad=12)
    ax.grid(True, color="#1c1c1c", lw=0.6)
    leg = ax.legend(loc="upper center", bbox_to_anchor=(0.5, -0.17), ncol=6,
                    frameon=False, fontsize=9)
    for t in leg.get_texts():
        t.set_color(WHITE)
    fig.tight_layout()
    fig.savefig(out, facecolor=BLACK, bbox_inches="tight")
    plt.close(fig)
    print("wrote", out)


if __name__ == "__main__":
    main()
