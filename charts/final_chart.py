#!/usr/bin/env python3
"""Charts for MEXT_EDA_AB_Report.pptx — the corrected two-workload A/B.

  fin_ab.png     runtime A/B at each tool's longest measured job
  fin_curve.png  % of pure DRAM vs job length, both tools
  fin_memory.png the memory trade

Reads eda-suite/results/mext_ab_final.json so every slide number is traceable
to a measured run.

Usage:  python3 build/final_chart.py [json] [outdir]
"""
import json
import os
import sys

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt          # noqa: E402

BLACK, WHITE, GRAY2 = "#000000", "#FFFFFF", "#9D9FA2"
GOLD, TEAL, GREEN, RED = "#C1A968", "#00C2DE", "#A6CE39", "#ED1C24"


def _style(ax):
    ax.set_facecolor(BLACK)
    for s in ax.spines.values():
        s.set_color(GRAY2); s.set_linewidth(0.8)
    ax.tick_params(colors=GRAY2, labelsize=9)
    for t in list(ax.get_xticklabels()) + list(ax.get_yticklabels()):
        t.set_color(WHITE)


def ab(d, out):
    rows = d["headline"]
    fig, ax = plt.subplots(figsize=(11.0, 4.0), dpi=200)
    fig.patch.set_facecolor(BLACK)
    x = range(len(rows)); w = 0.34

    ax.bar([i - w / 2 for i in x], [r["base"] for r in rows], w,
           label="No MEXT — 755 GB DRAM", color=GOLD)
    ax.bar([i + w / 2 for i in x], [r["mext"] for r in rows], w,
           label="MEXT 50/50 — 383 GB DRAM + 389 GB MEXT", color=TEAL)

    top = max(r["mext"] for r in rows)
    for i, r in enumerate(rows):
        col = GREEN if r["pct"] >= 90 else GOLD
        ax.text(i - w / 2, r["base"] + top * 0.015, f"{r['base']:.1f} s",
                ha="center", color=GOLD, fontsize=10)
        ax.text(i + w / 2, r["mext"] + top * 0.015, f"{r['mext']:.1f} s",
                ha="center", color=TEAL, fontsize=10)
        ax.text(i, top * 1.20, f"{r['pct']:.0f}%", ha="center", color=col,
                fontsize=26, fontweight="bold")
        ax.text(i, top * 1.13, "of pure-DRAM performance", ha="center",
                color=WHITE, fontsize=10)
        ax.text(i, top * 1.06, f"+{r['delta']:.0f} s  ({r['cost']:.0f}% slower)",
                ha="center", color=GRAY2, fontsize=9.5)

    ax.set_xticks(list(x))
    ax.set_xticklabels([f"{r['tool']}\n{r['sub']}" for r in rows], fontsize=10.5)
    ax.set_ylim(0, top * 1.34)
    ax.set_ylabel("runtime (s) — lower is better", color=WHITE, fontsize=10)
    _style(ax)
    leg = ax.legend(loc="upper center", bbox_to_anchor=(0.5, -0.16), ncol=2,
                    frameon=False, fontsize=9.5)
    for t in leg.get_texts():
        t.set_color(WHITE)
    fig.tight_layout()
    fig.savefig(out, facecolor=BLACK, bbox_inches="tight")
    plt.close(fig)
    print("wrote", out)


def curve(d, out):
    """Ratio vs job length. Both tools rise; neither has flattened yet."""
    fig, ax = plt.subplots(figsize=(11.0, 4.0), dpi=200)
    fig.patch.set_facecolor(BLACK)

    for key, col, mk in (("primesim", GREEN, "o"), ("primetime", GOLD, "s")):
        w = d[key]
        xs = [p["base"] for p in w["points"]]
        ys = [p["pct"] for p in w["points"]]
        ax.plot(xs, ys, marker=mk, ms=7, lw=2.4, color=col, label=w["label"])
        for p in w["points"]:
            ax.annotate(f"{p['pct']:.0f}%", (p["base"], p["pct"]),
                        textcoords="offset points", xytext=(0, 10),
                        ha="center", color=col, fontsize=9, fontweight="bold")

    ax.axhspan(85, 95, color=TEAL, alpha=0.13)
    # Label the band on the LEFT and BELOW it: the top-right is where the 84%
    # PrimeSim point sits, and a label there collides with it.
    ax.text(8.5, 78, "MEXT's claimed 85-95% band", color=TEAL, fontsize=9,
            ha="left", va="center")

    ax.set_xscale("log"); ax.set_xlim(7, 1100); ax.set_ylim(0, 105)
    ax.set_xlabel("job length — pure-DRAM runtime (s, log)", color=WHITE, fontsize=10)
    ax.set_ylabel("% of pure-DRAM performance", color=WHITE, fontsize=10)
    ax.set_title("Longer job, smaller penalty — both curves still rising",
                 color=WHITE, fontsize=12.5, fontweight="bold", pad=12)
    ax.grid(True, which="both", color="#222222", lw=0.6)
    _style(ax)
    leg = ax.legend(loc="lower right", frameon=False, fontsize=9.5)
    for t in leg.get_texts():
        t.set_color(WHITE)
    fig.tight_layout()
    fig.savefig(out, facecolor=BLACK, bbox_inches="tight")
    plt.close(fig)
    print("wrote", out)


def memory(d, out):
    fig, ax = plt.subplots(figsize=(11.0, 2.5), dpi=200)
    fig.patch.set_facecolor(BLACK)
    ax.barh([1], [755], 0.5, color=GOLD)
    ax.barh([0], [383], 0.5, color=GOLD)
    ax.barh([0], [389], 0.5, left=[383], color=TEAL)
    ax.text(755 / 2, 1, "755 GB DRAM", ha="center", va="center",
            color=BLACK, fontsize=11, fontweight="bold")
    ax.text(383 / 2, 0, "383 GB DRAM", ha="center", va="center",
            color=BLACK, fontsize=11, fontweight="bold")
    ax.text(383 + 389 / 2, 0, "389 GB MEXT", ha="center", va="center",
            color=BLACK, fontsize=11, fontweight="bold")
    ax.text(790, 1, "755 GB usable", va="center", color=GOLD, fontsize=10.5)
    ax.text(790, 0, "772 GB usable", va="center", color=TEAL, fontsize=10.5)
    ax.set_yticks([1, 0]); ax.set_yticklabels(["No MEXT", "MEXT 50/50"], fontsize=11)
    ax.set_xlim(0, 950)
    ax.set_xlabel("memory available to the job (GB)", color=WHITE, fontsize=10)
    ax.set_title("Half the physical DRAM, same usable capacity",
                 color=WHITE, fontsize=12.5, fontweight="bold", pad=10)
    _style(ax)
    fig.tight_layout()
    fig.savefig(out, facecolor=BLACK, bbox_inches="tight")
    plt.close(fig)
    print("wrote", out)


def main():
    src = sys.argv[1] if len(sys.argv) > 1 else "eda-suite/results/mext_ab_final.json"
    outdir = sys.argv[2] if len(sys.argv) > 2 else "build/assets"
    os.makedirs(outdir, exist_ok=True)
    d = json.load(open(src))
    ab(d, os.path.join(outdir, "fin_ab.png"))
    curve(d, os.path.join(outdir, "fin_curve.png"))
    memory(d, os.path.join(outdir, "fin_memory.png"))


if __name__ == "__main__":
    main()
