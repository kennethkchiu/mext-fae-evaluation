#!/usr/bin/env python3
"""Charts for the PrimeSim A/B deck.

  ps_curve.png    % of pure DRAM vs run length, both tools — the headline
  ps_faultin.png  the fixed fault-in cost, which is what the curve is made of
  ps_ramview.png  RAM View page temperature, both tools, both arms

All three read one JSON produced from measured runs, so every number on a
slide is traceable to a CSV rather than typed by hand.

Usage:  python3 build/primesim_chart.py [json] [outdir]
"""
import json
import os
import sys

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt          # noqa: E402

BLACK, WHITE, GRAY2 = "#000000", "#FFFFFF", "#9D9FA2"
GOLD, TEAL, GREEN, RED, ORANGE = "#C1A968", "#00C2DE", "#A6CE39", "#ED1C24", "#F26522"


def _style(ax):
    ax.set_facecolor(BLACK)
    for s in ax.spines.values():
        s.set_color(GRAY2); s.set_linewidth(0.8)
    ax.tick_params(colors=GRAY2, labelsize=9)
    for t in list(ax.get_xticklabels()) + list(ax.get_yticklabels()):
        t.set_color(WHITE)


def curve(d, out):
    """The one chart that matters: the ratio is a CURVE, not a number."""
    fig, ax = plt.subplots(figsize=(11.0, 4.1), dpi=200)
    fig.patch.set_facecolor(BLACK)

    for key, col, mk in (("primesim", GREEN, "o"), ("primetime", GOLD, "s")):
        w = d[key]
        xs = [p["base"] for p in w["points"]]      # x = job length in seconds
        ys = [p["pct"] for p in w["points"]]
        ax.plot(xs, ys, marker=mk, ms=8, lw=2.4, color=col,
                label=f"{w['label']}  (fault-in {w['mean_faultin_s']:.1f} s)")
        for p in w["points"]:
            ax.annotate(f"{p['pct']:.1f}%", (p["base"], p["pct"]),
                        textcoords="offset points", xytext=(0, 11),
                        ha="center", color=col, fontsize=9.5, fontweight="bold")

    ax.axhspan(85, 95, color=TEAL, alpha=0.13)
    ax.text(250, 90, "MEXT's claimed\n85-95% band", color=TEAL, fontsize=9,
            ha="right", va="center")

    ax.set_xscale("log")
    ax.set_xlim(6, 400)
    ax.set_ylim(60, 102)
    ax.set_xlabel("job length — pure-DRAM runtime (s, log)", color=WHITE, fontsize=10)
    ax.set_ylabel("% of pure-DRAM performance", color=WHITE, fontsize=10)
    ax.set_title("Both tools converge as the job gets longer — the penalty is a "
                 "FIXED load, not a running cost",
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


def faultin(d, out):
    """Absolute MEXT-vs-baseline delta per run. Flat => fixed cost."""
    fig, (a1, a2) = plt.subplots(1, 2, figsize=(11.0, 3.5), dpi=200,
                                 gridspec_kw={"width_ratios": [1.5, 1]})
    fig.patch.set_facecolor(BLACK)

    for key, col, mk in (("primesim", GREEN, "o"), ("primetime", GOLD, "s")):
        w = d[key]
        xs = [p["base"] for p in w["points"]]
        ys = [p["delta"] for p in w["points"]]
        a1.plot(xs, ys, marker=mk, ms=8, lw=2.4, color=col, label=w["label"])
    a1.set_xscale("log"); a1.set_xlim(6, 400); a1.set_ylim(0, 16)
    a1.set_xlabel("job length (s, log)", color=WHITE, fontsize=9.5)
    a1.set_ylabel("MEXT − baseline (s)", color=WHITE, fontsize=9.5)
    a1.set_title("Delta does not grow with the job — a one-time cost", color=WHITE,
                 fontsize=11.5, fontweight="bold")
    a1.grid(True, which="both", color="#222222", lw=0.6)
    _style(a1)
    leg = a1.legend(loc="upper right", frameon=False, fontsize=9)
    for t in leg.get_texts():
        t.set_color(WHITE)

    names = [d["primesim"]["label"].split(" /")[0], d["primetime"]["label"].split(" /")[0]]
    vals = [d["primesim"]["mean_faultin_s"], d["primetime"]["mean_faultin_s"]]
    a2.barh([0, 1], vals, 0.5, color=[GREEN, GOLD])
    for i, v in enumerate(vals):
        a2.text(v + 0.3, i, f"{v:.1f} s", va="center", color=WHITE,
                fontsize=11, fontweight="bold")
    a2.set_yticks([0, 1]); a2.set_yticklabels(names, fontsize=10)
    a2.set_xlim(0, 14)
    a2.set_xlabel("mean one-time fault-in (s)", color=WHITE, fontsize=9.5)
    a2.set_title("PrimeSim loads 4x cheaper", color=WHITE, fontsize=11.5,
                 fontweight="bold")
    _style(a2)

    fig.tight_layout()
    fig.savefig(out, facecolor=BLACK, bbox_inches="tight")
    plt.close(fig)
    print("wrote", out)


def ramview(d, out):
    """Page temperature: same shape on both arms, so it predicts before you buy."""
    rows = d["ramview"]
    labels = [f"{r['workload']}\n{r['arm']}" for r in rows]
    hot = [r["hot"] for r in rows]
    warm = [r["warm"] for r in rows]
    cold = [r["cold"] for r in rows]
    x = range(len(rows))

    fig, ax = plt.subplots(figsize=(11.0, 3.7), dpi=200)
    fig.patch.set_facecolor(BLACK)
    ax.bar(x, hot, 0.6, label="HOT  <15 s", color=RED)
    ax.bar(x, warm, 0.6, bottom=hot, label="warm  15 s-5 min", color=GOLD)
    ax.bar(x, cold, 0.6, bottom=[h + w for h, w in zip(hot, warm)],
           label="COLD  >=5 min", color=GREEN)
    for i, r in enumerate(rows):
        ax.text(i, 55, f"{r['cold']:.1f}%\ncold", ha="center", va="center",
                color=BLACK, fontsize=9.5, fontweight="bold")
    ax.set_xticks(list(x))
    # The hot band is the part MEXT must keep in DRAM and is the number that
    # actually varies, so put it in the tick label rather than floating text
    # that collides with the axis.
    ax.set_xticklabels([l + "\nhot %.1f%%" % r["hot"] for l, r in zip(labels, rows)],
                       fontsize=9)
    ax.set_ylim(0, 100)
    ax.set_ylabel("% of tracked memory", color=WHITE, fontsize=10)
    ax.set_title("MEXT RAM View — the temperature profile is the same with and "
                 "without MEXT", color=WHITE, fontsize=12.5, fontweight="bold", pad=12)
    _style(ax)
    leg = ax.legend(loc="upper center", bbox_to_anchor=(0.5, -0.38), ncol=3,
                    frameon=False, fontsize=9)
    for t in leg.get_texts():
        t.set_color(WHITE)
    fig.tight_layout()
    fig.savefig(out, facecolor=BLACK, bbox_inches="tight")
    plt.close(fig)
    print("wrote", out)


def main():
    src = sys.argv[1] if len(sys.argv) > 1 else "eda-suite/results/primesim_ab.json"
    outdir = sys.argv[2] if len(sys.argv) > 2 else "build/assets"
    os.makedirs(outdir, exist_ok=True)
    d = json.load(open(src))
    curve(d, os.path.join(outdir, "ps_curve.png"))
    faultin(d, os.path.join(outdir, "ps_faultin.png"))
    ramview(d, os.path.join(outdir, "ps_ramview.png"))


if __name__ == "__main__":
    main()
