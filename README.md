# mext-fae-evaluation

A same-footprint A/B harness for evaluating **memory-tiering products on EDA workloads**,
plus the measured results from an evaluation of MEXT Predictive Memory v1.1.0.

The interesting part of this repo is not the numbers — it is the **methodology and the
four wrong answers it caught.** Memory-tiering benchmarks are unusually easy to get
confidently wrong, and every guard here exists because something slipped past.

---

## The question

Memory tiering trades DRAM for flash: you buy less DRAM and give up some performance.
The only question a customer cares about is *how much* — for **their** workload.

So the A/B holds everything constant except how the memory is provided:

| | Arm 1: no tiering | Arm 2: 50/50 tiered |
|---|---|---|
| Physical DRAM | 755 GB | 383 GB (`memmap` kernel cap) |
| Tiered memory | none | 389 GB (flash-backed) |
| **Total usable** | **755 GB** | **772 GB** |

Total usable goes *up*, not down. Both arms give the job the same headroom; only the
composition differs. Anything else and you are measuring "less memory vs more memory."

---

## Results

410 GB working set, 64 threads, both arms measured on the same machine.

| Workload | Job length | No tiering | Tiered 50/50 | % of pure DRAM |
|---|---|---|---|---|
| **PrimeTime / Tempus** — multi-corner STA | 12 000 corners | 119.91 s | 127.52 s | **94.0%** |
| **PrimeSim / HSPICE** — SPICE transient | 150 000 timesteps | 586.98 s | 696.98 s | **84.2%** |

![A/B result](charts/assets/fin_ab.png)

### Job length dominates every number

The **same** workload on the **same** machine at the **same** memory split:

| timesteps | no tiering | tiered | % of pure DRAM |
|---|---|---|---|
| 2 000 | 9.41 s | 78.94 s | **11.9%** |
| 20 000 | 79.57 s | 175.66 s | **45.3%** |
| 60 000 | 235.56 s | 326.02 s | **72.3%** |
| 150 000 | 586.98 s | 696.98 s | **84.2%** |

![Percent of pure DRAM vs job length](charts/assets/fin_curve.png)

Tiering pays a largely one-time cost to pull the working set into the tier. Short job,
that cost *is* the measurement; long job, it amortises. **Neither curve had flattened at
the longest run measured.**

> **A tiering percentage without a job length is unfalsifiable.** That is the single most
> useful thing in this repo.

---

## The four mistakes — read these before running anything

### 1. Run-length trap

A workload whose analysis phase is shorter than ~10x its one-time fault-in measures the
**load**, not the tool. Hit three separate times.

It also applies *across* workloads: comparing a 29 s job to a 78 s job punishes the
shorter one by construction, because both pay the same fixed cost. Equalise the
analysis-time-to-fault-in ratio before comparing two tools.

### 2. One-armed sweep

We swept a parameter, read the tiered-arm times alone, and reported a performance cliff.
The baseline had moved too — the ratio was flat. **Run both arms at every point.**

### 3. Allocated ≠ exercised — the expensive one

`primesim_mem.c` allocated **271.6 GB** of "waveform history" and wrote **0.076 GB** of it.
The rest was first-touched at startup and never read again — so it generated no fetch
demand at all, the tier evicted it for free, and we published **97%** when the true figure
was **84%**. Only 33.8% of the footprint was genuinely exercised.

It passed two code reviews, including an adversarial pass that specifically checked
first-touch coverage, because the region *was* first-touched. The defect was that it was
never touched **again**.

Every workload now prints **bytes written vs allocated** on its result line. If you add a
workload, do the same and check it.

### 4. Page-temperature aging artifact

A page cannot reach the ">=5 min" idle bucket during a 90 s run, so short profiles report
~0% cold for *every* workload — the exact opposite of the truth. Profile for 10+ minutes.
`ramview_profile.py` refuses to mark an unsettled profile as valid.

**The tell for #3** — plot page-temperature buckets over time:

![Bucket migration](charts/assets/rv_timeline.png)

A live working set shows pages at mixed ages simultaneously. A dead allocation migrates as
**one cohort**, lock-step, at exactly the rate a clock ages it. That single chart is what
exposed the 97%-vs-84% error.

---

## What decides whether tiering helps

Three conditions, all required:

1. The **hot working set fits** the reduced DRAM.
2. A **genuinely cold region** exists — resident but rarely touched.
3. The cold access has **structure** a predictor can learn.

Profiling rule of thumb:

| What the profile shows | Verdict |
|---|---|
| Small hot band, large cold region that is genuinely re-read | **Good fit** |
| Large cold region the job keeps writing through | Works, costs more |
| Nearly everything hot | **No tier to exploit** — do not deploy |
| Large cold region nothing ever reads | **Check your benchmark** |

---

## Layout

```
harness/              A/B runners, arm guards, proof capture
  _lib.sh             detect_mode, guard_arm, capture_proof
  01_preflight.sh     verifies the machine is in the arm you claim
  10_set_mode.sh      switch arms (requires reboot)
  12_run_sta_ab.sh    PrimeTime-shaped A/B
  13_run_primesim_ab.sh
  *_mem.c             workload sources
eda-suite/
  src/*.c             8 EDA-tool-shaped workloads
  run_suite.sh        whole suite, one arm
  otel_sink.py        dependency-free OTLP/gRPC receiver
  ramview_profile.py  page-temperature reduction
charts/               chart generators + rendered PNGs
RESULTS_LOG.md        every result, including the retracted ones
```

`RESULTS_LOG.md` is the primary document. Nineteen sections, chronological, with each
correction recorded alongside what was originally claimed.

---

## Running it

```bash
tmux new -s eval               # runners refuse to start outside tmux
cd harness
./01_preflight.sh baseline
./12_run_sta_ab.sh baseline 3
STEPS=150000 ./13_run_primesim_ab.sh baseline 3

./10_set_mode.sh mext5050      # confirms, then reboots
# after reboot:
./01_preflight.sh mext5050
./12_run_sta_ab.sh mext5050 3
STEPS=150000 ./13_run_primesim_ab.sh mext5050 3

./03_compare.sh
```

Runners refuse to start unless the machine is genuinely in the arm claimed — kernel
command line and daemon state are **verified, not asserted**. Every run writes a proof
file with `free -g`, `/proc/cmdline`, swap and THP state, so a result can be traced back
to the machine state that produced it.

The tiering module is built per-kernel. **Check `uname -r` after every reboot** — if an
upgrade moved you to a new kernel the module may silently fail to load, and every "tiered"
run is really a baseline run producing plausible numbers.

---

## Scope and limits

- The workloads are **synthetics modelling the memory shape** of EDA tools, derived from
  published job profiles and algorithms. They are **not** the tools and predict nothing
  about a specific design's runtime.
- One machine, one memory split, one 410 GB footprint. Long-run points are n=1.
- Cold access is **structured by construction** (sequential waveform writes, a migrating
  active window). A uniformly random cold stream scores far worse.
- **No cost model.** Do not convert any percentage here into a $ or perf-per-dollar claim.

Hardware and vendor-specific details are omitted; host addresses are placeholders.
