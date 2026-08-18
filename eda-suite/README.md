# EDA workload suite — which tools should get MEXT?

> ## ⚠ 2026-08-10 — PrimeSim numbers below are SUPERSEDED
> `primesim_mem.c` allocated 271.6 GB of "waveform history" and wrote only
> **0.076 GB** of it. The rest was first-touched then abandoned, so it generated no
> fetch demand and MEXT evicted it for free. Fixed (writes now scale with the active
> device count; the region is read back) and re-measured on both arms:
>
> | Workload | Job length | No MEXT | MEXT | % of pure DRAM |
> |---|---|---|---|---|
> | PrimeTime STA | 12 000 corners | 119.91 s | 127.52 s | **94.0%** |
> | PrimeSim | 150 000 timesteps | 586.98 s | 696.98 s | **84.2%** |
>
> **PrimeTime is now the best measured EDA case** — the ordering below is reversed.
> The "cold demand RATE decides the verdict" rule is also **withdrawn**: that gap came
> from a data-structure choice in the benchmark, not from the tools. And every verdict
> in the table below was measured at ~90 s of analysis, which systematically punishes
> tools whose natural analysis phase is short — re-run before quoting any of them.
> See RESULTS_LOG.md §7.17–7.19.

Eight workloads modelling the memory *shape* of the EDA tools in AMD's own
workload table, run as a same-footprint A/B so the deployment decision is
**per tool** rather than extrapolated from one result.

Read [../mext-fae-harness/START_HERE.md](../mext-fae-harness/START_HERE.md) first —
box state, hazards, and how to switch arms.

## The result (2026-08-09, 410 GB footprint, 755 GB vs 383+389 GB)

| EDA workload | No MEXT | MEXT 50/50 | % of pure DRAM | Verdict |
|---|---|---|---|---|
| **PrimeSim / HSPICE** — SPICE transient | 78.10 s | 80.60 s | **96.9%** | DEPLOY |
| **VCS / Xcelium** — RTL simulation | 82.84 s | 101.58 s | **81.6%** | CONSIDER |
| **Fusion Compiler** — logic synthesis | 93.15 s | 142.04 s | **65.6%** | CAUTION |
| **RedHawk-SC** — IR / EM analysis | 88.74 s | 361.87 s | **24.5%** | AVOID |
| **Tessent** — test pattern generation | 87.76 s | 367.68 s | **23.9%** | AVOID |
| **Calibre nmDRC** — physical DRC | 88.40 s | >1028 s* | **<8.6%** | AVOID |

\* stopped at 1028 s rather than left to finish — a **lower bound**, not a measurement.

**Excluded, and why:**
- **Formality** — its 7.13 s baseline never met the ≥10x run-length rule, so its
  "8.0%" measured the one-time fault-in, not the tool. Discarded rather than
  reported. Re-run it with `hard_pct` high enough to reach ~90 s of analysis.
- **STA** — the suite orders it last and the MEXT arm never reached it. It has a
  standalone measurement of 72.7% (RESULTS_LOG §7.11).

## RAM View confirms it directly

Everything above infers the cold tier from runtime. MEXT's own RAM View measures
page temperature, and it agrees — same box, same 410 GB footprint, both runs >8 min:

| Bucket | PrimeSim (97.6%) | Calibre DRC (<8.6%) |
|---|---|---|
| HOT — touched within 15 s | 0.3 GB (**0.1%**) | 395.1 GB (**99.7%**) |
| COLD — untouched 5+ min | 394.1 GB (**99.5%**) | 1.0 GB (**0.3%**) |

**But cold SIZE alone is not the test.** Profiling both arms of the PrimeSim/STA
A/B shows two workloads that are *both* >93% cold yet cost 2% and 42%:

| | cold % | cold demand RATE | % of pure DRAM |
|---|---|---|---|
| PrimeSim | 99.4% | **0.63 GB/s** | 97.6% |
| PrimeTime STA | 93.7% | **1,182 GB/s** | 70.4% |

Cold fraction differs 1.06x; demand rate differs **1,900x**. Use
`cold_demand_GBps` (every workload emits it), or the HOT band as a proxy —
PrimeSim 0.2% vs STA 3.8-4.3%. MEXT serves a large *idle* tier cheaply; it
cannot serve a terabyte-per-second demand for cold pages over flash.

RAM View also shows MEXT does **not** change a workload's temperature
distribution (PrimeSim reads 99.4% cold on both arms), which is what makes the
profile usable as a predictor *before* installing MEXT.

```bash
# mextviewd is an OTel exporter, not a UI - it needs a collector or reports nowhere
python3 otel_sink.py --out /tmp/ramview.jsonl &          # dependency-free receiver
sudo sed -i 's|^otel_collector_host:.*|otel_collector_host: "127.0.0.1"|'     /etc/opt/mext/mextview-config.yaml
sudo systemctl start mextviewd
./ramview_probe.sh 410 primesim_mem calibre_mem
python3 ramview_analyze.py /tmp/ramview.jsonl results/ramview_marks_*.csv
```

> **Profile for 10+ minutes.** At 90 s a page cannot reach the ">=5 min" bucket, so
> a short probe reports ~0% cold for EVERY workload — including PrimeSim, which is
> really 99.5% cold. Read naively that says no EDA workload suits MEXT, the opposite
> of the truth. The hot-bucket share is still usable on a short probe.

Stop `mextviewd` when done — it was disabled by default and should be left that way.

## What decides the verdict

One question: **does the tool re-read its bulk data?**

- **Write-once, read-never → MEXT works.** PrimeSim's waveform history is
  appended as the transient advances and not read again until post-processing.
  It is the largest allocation in the job and it is genuinely idle.
- **Re-read every pass → MEXT loses.** Calibre streams the layout for every
  rule. RedHawk re-reads the grid every solve iteration. ATPG fault-simulates
  against the whole circuit for every pattern. The tier evicts a page and the
  next pass demands it straight back.

**Footprint does not predict fit.** RedHawk has the largest aggregate footprint
in AMD's table (960 GB) and scored 24.5%. PrimeSim is smaller (684 GB) and
scored 96.9%.

## We predicted these wrong — five of seven

Predictions were made from AMD's workload table *before* measuring:

| Workload | Predicted | Measured | Why the prediction failed |
|---|---|---|---|
| RedHawk | GOOD | 24.5% AVOID | "disk" is a listed lever, so we assumed it already spills and flash would beat that. The solver re-reads the grid every iteration. |
| Tessent ATPG | MEDIUM | 23.9% AVOID | The fault list collapses, but every pattern fault-simulates the whole circuit. |
| VCS | AVOID | 81.6% CONSIDER | We over-weighted "memory latency". Per-job footprint is 4.5 GB — each hot set fits DRAM even halved. |
| PrimeSim | GOOD | 96.9% DEPLOY | Correct. |
| Calibre | AVOID | <8.6% AVOID | Correct. |

Do not reason from a datasheet. Measure.

## Running it

```bash
tmux new -s suite
cd ~/mext/eda-suite

./run_suite.sh baseline 2        # arm 1: 755 GB DRAM, MEXT off
# switch arms (see START_HERE.md §5), then:
./run_suite.sh mext5050 2        # arm 2: 383 GB DRAM + 389 GB MEXT

python3 compare_suite.py results/suite_baseline_*.csv results/suite_mext5050_*.csv
```

Env: `FOOTPRINT_GB` (410), `THREADS` (64), `ONLY="redhawk_mem vcs_mem"`,
`QUICK=1` for a ~1 min smoke test.

**Budget ~3 hours per arm** at the calibrated sizes, plus a 13–18 min reboot
between arms.

## Sizing matters as much as the workload

Two sizing traps, both hit during this campaign:

1. **Run length.** Analysis must be ≥10x the one-time fault-in or you measure
   the load. Formality's result was invalidated by exactly this.
2. **Hot-region proportion.** Sizing Calibre at `geoms_M=200` put only 4.5 GB of
   410 in the swept database — a full-sweep workload became a mostly-cold one
   and would have made DRC look like a *good* MEXT case. The `FULL[]` table in
   `run_suite.sh` is calibrated; change it with care.

## Files

| Path | What |
|---|---|
| `src/*.c` | The eight workloads. Each header explains the real tool's algorithm and which of the three MEXT conditions hold or fail. |
| `run_suite.sh` | Runs one arm, guards it, writes a CSV + proof + manifest. |
| `compare_suite.py` | Pairs two arm CSVs into per-tool verdicts. |
| `otel_sink.py` | Dependency-free OTLP/gRPC receiver for RAM View. Validated against `free -g`. |
| `ramview_probe.sh` | Runs workloads while RAM View samples page temperature. |
| `ramview_analyze.py` | Turns scrapes into a per-workload hot/warm/cold profile. |
| `results/` | Raw CSVs, manifests, `verdicts_*.json`, and RAM View scrapes. |

Deck: [../decks/MEXT_EDA_Suite_Report.pptx](../decks/MEXT_EDA_Suite_Report.pptx)
Full log: [../mext-fae-harness/RESULTS_LOG.md](../mext-fae-harness/RESULTS_LOG.md) §7.11
