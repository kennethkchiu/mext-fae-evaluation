#!/usr/bin/env python3
"""Render RAM View page-temperature charts for the MEXT decks.

Reads the per-arm profile numbers (already reduced from the raw OTLP scrapes by
eda-suite/ramview_analyze.py) and draws two PNGs in the AMD deck palette:

  ramview_stacked.png   hot/warm/cold composition per workload per arm
  ramview_ab.png        runtime A/B bars beside the cold-fraction that explains it

Why static PNGs rather than native pptx charts: the deck builder already draws
its own shapes, and a pptx chart object would carry an embedded workbook that
python-pptx cannot round-trip cleanly. A PNG is auditable — the numbers come
from a JSON file checked in beside it.

Usage:  python3 build/ramview_chart.py [profile.json] [outdir]
"""
import json
import os
import sys

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt          # noqa: E402
from matplotlib.patches import Patch     # noqa: E402

# AMD deck palette, matched to the slide background so the PNG sits flush.
BLACK = "#000000"
WHITE = "#FFFFFF"
GRAY2 = "#9D9FA2"
GOLD = "#C1A968"
TEAL = "#00C2DE"
GREEN = "#A6CE39"
RED = "#ED1C24"
ORANGE = "#F26522"


def _style(ax):
    ax.set_facecolor(BLACK)
    for s in ax.spines.values():
        s.set_color(GRAY2)
        s.set_linewidth(0.8)
    ax.tick_params(colors=GRAY2, labelsize=9)
    for lbl in list(ax.get_xticklabels()) + list(ax.get_yticklabels()):
        lbl.set_color(WHITE)


def stacked(data, out):
    """Hot / warm / cold composition, grouped by workload, one bar per arm."""
    rows = data["profiles"]
    labels = [f"{r['workload']}\n{r['arm']}" for r in rows]
    hot = [r["hot_pct"] for r in rows]
    warm = [r["warm_pct"] for r in rows]
    cold = [r["cold_pct"] for r in rows]
    x = range(len(rows))

    fig, ax = plt.subplots(figsize=(11.2, 4.3), dpi=200)
    fig.patch.set_facecolor(BLACK)
    ax.bar(x, hot, 0.62, label="HOT  <15 s", color=RED)
    ax.bar(x, warm, 0.62, bottom=hot, label="warm  15 s-5 min", color=GOLD)
    ax.bar(x, cold, 0.62, bottom=[h + w for h, w in zip(hot, warm)],
           label="COLD  >=5 min", color=GREEN)

    for i, r in enumerate(rows):
        # Annotate whichever band dominates — that is the whole story per bar.
        if r["cold_pct"] >= 50:
            ax.text(i, min(99, r["hot_pct"] + r["warm_pct"] + r["cold_pct"] / 2),
                    f"{r['cold_pct']:.1f}%\ncold", ha="center", va="center",
                    color=BLACK, fontsize=9, fontweight="bold")
        elif r["hot_pct"] >= 50:
            ax.text(i, r["hot_pct"] / 2, f"{r['hot_pct']:.1f}%\nhot",
                    ha="center", va="center", color=WHITE, fontsize=9,
                    fontweight="bold")

    ax.set_xticks(list(x))
    ax.set_xticklabels(labels, fontsize=9)
    ax.set_ylim(0, 100)
    ax.set_ylabel("% of tracked memory", color=WHITE, fontsize=10)
    ax.set_title("MEXT RAM View — page temperature by workload and arm",
                 color=WHITE, fontsize=13, fontweight="bold", pad=12)
    _style(ax)
    leg = ax.legend(loc="upper center", bbox_to_anchor=(0.5, -0.22), ncol=3,
                    frameon=False, fontsize=9)
    for t in leg.get_texts():
        t.set_color(WHITE)
    fig.tight_layout()
    fig.savefig(out, facecolor=BLACK, bbox_inches="tight")
    plt.close(fig)
    print("wrote", out)


def ab(data, out):
    """Runtime A/B beside the cold fraction that explains it."""
    ab_rows = data["ab"]
    names = [r["workload"] for r in ab_rows]
    base = [r["baseline_s"] for r in ab_rows]
    mext = [r["mext_s"] for r in ab_rows]
    pct = [r["pct_of_pure_dram"] for r in ab_rows]
    cold = [r["cold_pct_mext"] for r in ab_rows]
    x = range(len(ab_rows))
    w = 0.36

    fig, (a1, a2) = plt.subplots(1, 2, figsize=(11.2, 3.9), dpi=200,
                                 gridspec_kw={"width_ratios": [1.35, 1]})
    fig.patch.set_facecolor(BLACK)

    a1.bar([i - w / 2 for i in x], base, w, label="No MEXT (755 GB)", color=GOLD)
    a1.bar([i + w / 2 for i in x], mext, w, label="MEXT 50/50 (383+389)", color=TEAL)
    for i, (b, m, p) in enumerate(zip(base, mext, pct)):
        a1.text(i - w / 2, b, f"{b:.1f}s", ha="center", va="bottom",
                color=GOLD, fontsize=8.5)
        a1.text(i + w / 2, m, f"{m:.1f}s", ha="center", va="bottom",
                color=TEAL, fontsize=8.5)
        a1.text(i, max(b, m) * 1.18, f"{p:.1f}% of pure DRAM", ha="center",
                color=GREEN if p >= 90 else GOLD, fontsize=9.5, fontweight="bold")
    a1.set_xticks(list(x))
    a1.set_xticklabels(names, fontsize=9.5)
    a1.set_ylim(0, max(max(base), max(mext)) * 1.42)
    a1.set_ylabel("runtime (s)", color=WHITE, fontsize=10)
    a1.set_title("Runtime A/B", color=WHITE, fontsize=12, fontweight="bold")
    _style(a1)
    leg = a1.legend(loc="upper left", frameon=False, fontsize=8.5)
    for t in leg.get_texts():
        t.set_color(WHITE)

    # Cold FRACTION does not discriminate — both workloads are >93% cold, yet
    # one costs 2% and the other 42%. What separates them is the RATE at which
    # they pull on that cold region. Log scale: the two differ by ~1900x.
    dem = [max(r.get("cold_demand_gbps", 0.0), 0.01) for r in ab_rows]
    cols = [GREEN if d < 10 else RED for d in dem]
    a2.barh(list(x), dem, 0.5, color=cols)
    for i, (d, r) in enumerate(zip(dem, ab_rows)):
        a2.text(d * 1.5, i, f"{d:,.2f} GB/s\n({r['cold_pct_mext']:.0f}% cold)",
                va="center", color=WHITE, fontsize=9, fontweight="bold")
    a2.set_xscale("log")
    a2.set_yticks(list(x))
    a2.set_yticklabels(names, fontsize=9.5)
    a2.set_xlim(0.1, 60000)
    a2.set_xlabel("cold-tier demand RATE on the MEXT arm (GB/s, log)",
                  color=WHITE, fontsize=9.5)
    a2.set_title("Why — it is the RATE, not the size", color=WHITE, fontsize=12,
                 fontweight="bold")
    _style(a2)

    fig.tight_layout()
    fig.savefig(out, facecolor=BLACK, bbox_inches="tight")
    plt.close(fig)
    print("wrote", out)


def main():
    src = sys.argv[1] if len(sys.argv) > 1 else "eda-suite/results/ramview_profile.json"
    outdir = sys.argv[2] if len(sys.argv) > 2 else "build/assets"
    os.makedirs(outdir, exist_ok=True)
    with open(src) as fh:
        data = json.load(fh)
    stacked(data, os.path.join(outdir, "ramview_stacked.png"))
    ab(data, os.path.join(outdir, "ramview_ab.png"))


if __name__ == "__main__":
    main()
