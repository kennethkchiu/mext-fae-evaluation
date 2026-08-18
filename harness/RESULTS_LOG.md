# MEXT FAE Lab — Data Collection Log

Running record of the MEXT Predictive Memory evaluation on the AMD FAE lab box.
Everything captured here feeds the final presentation deck (built on request).

---

## 1. System Under Test

| Attribute | Value |
|---|---|
| Hostname | labhost (Azure VM, bare-metal-class) |
| CPU | AMD EPYC 9655P — 96C / 192T (Zen5) |
| Physical DRAM | ~755 GiB (773,160 MB) |
| OS | Ubuntu 24.04.3 LTS, kernel 6.8.0-136-generic |
| MEXT backing NVMe | KIOXIA KCMYXRUG7T68 7.68TB, PCIe Gen4 x4 (`/dev/nvme1n1`, WWN eui.01000000000000008ce38ee3005b1f41) |
| MEXT version | 1.1.0 (Predictive Memory + MEXT View) |
| Isolated CPUs for MEXT | cores 1,2 (`isolcpus=1,2`) |

## 2. Install & Config Milestones (done)
- Prereqs met: 192T CPU, avx+constant_tsc, 755GB DRAM, Secure Boot disabled, swap removed, THP=madvise.
- NVMe wiped; day-0 SMART: 0% used, 100% spare, 0 media errors.
- apt repointed to Azure mirror (public mirrors firewalled on this VM).
- Kernel params applied: `nvme_core.multipath=N isolcpus=1,2`.
- MEXT installed, `mextd` active/enabled; MEXT View idle (collector skipped — needs MEXT org creds).

## 3. Memory Modes
| Mode | DRAM | MEXT | Total | Purpose |
|---|---|---|---|---|
| Baseline (MEXT off) | ~755 GB | 0 | ~755 GB | control / native reference |
| Memory-Doubling (installed default, mextMemory=100%) | ~755 GB | ~761 GB | ~1516 GB | capacity story; install validation |
| 50/50 (planned) | ~377 GB | ~377 GB | ~755 GB | value story: same total, half the DRAM |

## 4. Install Validation — mext_stress.sh (Memory-Doubling mode)
Command: `/opt/mext/bin/mstress -v -n 64 -c 4 1288g` (1288 GiB = ~1.7x DRAM, forces flash paging)

| Cycle | pages | errors | pages/s | loop_s |
|---|---|---|---|---|
| 1 | 337,641,472 | 0 | 298,424 | 1131.4 |
| 2 | 675,282,944 | 0 | 306,354 | 1072.8 |
| 3 | 1,012,924,416 | 0 | 307,200 | 1093.0 |
| 4 | 1,350,565,888 | 0 | 307,249 | 1098.4 |

Verdict: PASS — zero errors, stable ~307k pages/s (~1.2 GB/s) across all cycles under sustained over-DRAM pressure. Mechanism validated.

## 5. Workload — GAPBS (EDA memory proxy)
- Tool: GAP Benchmark Suite (BSD), OpenMP build. Graph traversal = pointer-chasing over large sparse graph ≈ EDA netlist / timing-graph traversal.
- Kernels: pr (PageRank), bfs, cc, bc (heaviest, closest to timing-graph work).
- **Footprint knob:** scale-31 overflows GAPBS int32 NodeID → use fixed scale=30 + degree `-k` to grow memory linearly instead.

### Footprint calibration (Memory-Doubling mode)
| scale | k | peak RSS (GB) |
|---|---|---|
| 29 | 16 | 141.2 |
| 30 | 16 | 282.7 |
| 31 | 16 | FAILS — int32 NodeID overflow |

Degree calibration (scale 30, Memory-Doubling mode):
| scale | k | peak RSS (GB) |
|---|---|---|
| 30 | 24 | 409.5 |
| 30 | 28 | 472.8 |
| 30 | 32 | 536.1 |

Target footprint for A/B: ~450–560GB (fits baseline 755GB DRAM, overflows 50/50 377GB → forces MEXT).
**Chosen params: GRAPH_SCALE=30, GRAPH_DEGREE=32 (~536GB)** — overflows 50/50 DRAM by ~159GB, ~29% of the working set served by MEXT.

## 6. Methodology (per MEXT Testing Guide, June 2026)
- Change ONE variable only: memory composition. Same workload, same total memory (50/50 vs baseline).
- Run each arm >= 2x; discard run #1 (warm-up). Report averages.
- `04_run_arm.sh` guard confirms the box is actually in the claimed mode before running; captures free -g / mext_status / cmdline proof per run.

## 7. TEST MATRIX (A–E) — two stories

### Story 1 — VALUE (same total memory, less DRAM). Workload: scale30 k32 (~536GB)
| Cfg | DRAM | MEXT | Total | Expected | Proves |
|---|---|---|---|---|---|
| A. Baseline | 755 | 0 | 755 | runs in pure DRAM (reference) | native perf |
| B. MEXT 50/50 | 377 | 377 | 755 | near-baseline, ~159GB via flash | same total, half DRAM, ~same speed |
| C. Half-DRAM no MEXT | 377 | 0 | 377 | OOM (536>377, no swap) | you NEED MEXT to cut DRAM |

### Story 2 — CAPACITY (more total than DRAM alone). Workload: scale30 k64 (~1075GB, TBD calibrate)
| Cfg | DRAM | MEXT | Total | Expected | Proves |
|---|---|---|---|---|---|
| D. Baseline big job | 755 | 0 | 755 | OOM (1075>755) | DRAM ceiling |
| E. MEXT Doubling big job | 755 | 761 | 1516 | completes | run bigger, no new HW |

### RESULTS

#### A — Baseline (all DRAM, MEXT off), ~536GB workload
Config: 755GB DRAM, MEXT off. Workload: pr -g 30 -k 32. Date: 2026-08-04 22:00 UTC.
| Run | Kept | Elapsed (s) | Peak RSS (GB) |
|---|---|---|---|
| 1 | no (warmup) | 238.50 | 536.0 |
| 2 | yes | 247.63 | 536.0 |
| 3 | yes | 246.19 | 536.1 |

**Baseline avg (kept runs): 246.9 s** @ 536 GB peak RSS, 755 GB DRAM.
Very tight variance (247.6 vs 246.2) — clean reference. This is the number all other configs compare against.

#### B — MEXT 50/50, ~536GB workload
Config: 383GB DRAM + 389GB MEXT = 772GB total. Workload: pr -g 30 -k 32 (~536GB). Date: 2026-08-05 03:51 UTC.
mextd active/enabled, KIOXIA Gen4 x4, Life 100%.
| Run | Kept | Elapsed (s) | Peak RSS (GB) |
|---|---|---|---|
| 1 | no (warmup) | 703.33 | 357.8 |
| 2 | yes | 783.40 | 357.6 |
| 3 | yes | 719.12 | 357.6 |

**MEXT 50/50 avg (kept runs): 751.3 s** @ 357.6GB DRAM-resident (rest served from flash), 772GB total.
Note: peak RSS ~358GB = constrained by 383GB physical DRAM; the ~536GB working set's overflow (~153GB) lives in MEXT flash.

#### B2 — MEXT 50/50, bfs kernel, ~536GB workload
Config: 383GB DRAM + 389GB MEXT = 772GB. Workload: bfs -g 30 -k 32. Date: 2026-08-05 04:31 UTC.
| Run | Kept | Elapsed (s) | Peak RSS (GB) |
|---|---|---|---|
| 1 | no (warmup) | 747.01 | 357.6 |
| 2 | yes | 713.86 | 357.3 |
| 3 | yes | _PENDING — paste_ | _PENDING_ |

Observation: bfs (~714s) only marginally faster than pr (~751s) in 50/50. NEED baseline bfs (full DRAM) to compute the MEXT penalty ratio for bfs — without it, this number is uninterpretable. TODO: run bfs in baseline mode.

### KEY COMPARISON (Story 1 — Value, ~536GB workload, same ~total memory)
| Config | DRAM | MEXT | Total | Result | vs baseline |
|---|---|---|---|---|---|
| A. Baseline | 755 | 0 | 755 | **246.9 s** | 1.00x (reference) |
| C. Half-DRAM, no MEXT | 383 | 0 | 383 | **OOM-KILLED** | cannot run |
| B. MEXT 50/50 | 383 | 389 | 772 | **751.3 s** | 3.04x slower |

**Honest takeaway:** With half the physical DRAM, MEXT *enabled the workload to complete at all* (vs OOM without it), at a ~3x runtime cost for THIS workload. PageRank is a near-worst-case random-access, whole-graph-sweep pattern that defeats predictive prefetch — it is the HARDEST case for MEXT, not the easiest. Workloads with more locality / a smaller hot set (databases, many EDA phases) should see a much smaller penalty. Need to test bfs/bc and a locality-friendlier config to show the range.

#### C — Half-DRAM no MEXT, ~536GB workload (OOM demo)
Config: 383GB DRAM (memmap cap), MEXT OFF, no swap. Workload: pr -g 30 -k 32 (~536GB). Date: 2026-08-05 03:41 UTC.
cmdline confirms cap: `memmap=0x5e82800000!0x5e40000000` (hex form, ~378GB hidden).

**RESULT: OOM-KILLED at ~243s.** Kernel oom-killer terminated pr (pid 4145).
- `total-vm: 559,398,408 kB` (~534 GB requested)
- `anon-rss: 389,902,600 kB` (~372 GB resident when killed — hit the DRAM wall)
- `constraint=CONSTRAINT_NONE, global_oom` — no swap, no MEXT, nothing to fall back to
- oom_reaper reclaimed the process

**Proof point: without MEXT, halving DRAM (383GB) cannot run the 536GB workload — the job dies.** This is the "why you can't just remove DRAM" slide.

#### Zipf (skewed hot/cold) — the CORRECT MEXT proxy
Region 520GB, hot_frac=0.20, hot_weight=0.80 (20% pages get 80% accesses ≈ EDA hot/cold). ACC_M=1500, 64 threads.

MEXT 50/50 arm (383 DRAM + 389 MEXT = 772GB), 2026-08-05 06:03 UTC:
| Run | Kept | time_s | accesses/s |
|---|---|---|---|
| 1 | no (warmup) | 493.16 | 3,041,603 |
| 2 | yes | 476.52 | 3,147,841 |
| 3 | yes | 478.54 | 3,134,562 |
**MEXT 50/50 avg (kept): 477.5s, 3,141,201 accesses/s.** Tight variance (<0.5%).

| Arm | time_s (avg kept) | accesses/s | vs baseline |
|---|---|---|---|
| Baseline (all DRAM, 755GB) | 1.44 | 1,039,980,415 | 1.00x |
| MEXT 50/50 (383+389) | 477.5 | 3,141,201 | **331x slower** |

**PROBLEM — synthetic Zipf is STILL adversarial for MEXT (331x).** Root cause: the cold accesses are PURELY RANDOM and unpredictable. MEXT's value comes from PREDICTING which cold pages will become hot and prefetching them ahead of use. Random access has nothing to predict — every cold-page hit is an un-prefetchable random flash read (~100us). So skew (hot/cold volume) alone is NOT enough; the access pattern must also be PREDICTABLE (sequential/strided/pattern-repeating) for the predictor to work.

Also baseline 1.44s is suspiciously fast (memory-level parallelism + hot-set cache effects hide latency at 520GB-in-DRAM). The absolute accesses/s aren't directly comparable across such different latency regimes.

CONCLUSION: A random-access synthetic — even skewed — cannot reproduce MEXT's claim. Need EITHER (a) a real signoff/STA tool (whitepaper's method), or (b) a synthetic with PREDICTABLE locality (sequential sweeps, strided, or repeated-pattern access over the cold region) that MEXT's neural predictor can learn. Pure-random defeats all prefetchers by definition.

#### D — Baseline big job, ~1075GB (OOM demo)
_pending_

#### E — MEXT Doubling big job, ~1075GB
_pending_

#### Comparison tables (03_compare.sh)
_pending_

## 7.5 CRITICAL FINDING — why GAPBS is the WRONG proxy for MEXT (from MEXT EDA Whitepaper Q1'26)

MEXT's value depends on a HOT/COLD split. Whitepaper states EDA signoff has only **15-30% of pages "hot"** at any time; MEXT offloads the cold 70-85% to flash and predicts the hot set back into DRAM. That is the entire premise.

**GAPBS PageRank/BFS have ~no cold memory** — they sweep the ENTIRE graph every iteration, so ~100% of pages are hot. This defeats predictive prefetch by construction. Our 3.04x PageRank penalty is therefore measuring MEXT's absolute WORST case, not a representative workload. bfs same problem.

### MEXT's own published results (EDA signoff, real STA tool)
HW: EPYC 9755 128c, 12x128GB DDR5-6300, KIOXIA NVMe. RHEL 8.10, kernel 6.17.1.
512GB baseline:
| Config | Time (s) | vs baseline | no-MEXT |
|---|---|---|---|
| 512GB baseline (100% DRAM) | 14,864 | 100% | — |
| 50% DRAM (256 DRAM+256 MEXT) | 13,951 | **~106% (faster!)** | OOM |
| 62.5% DRAM (192+320) | 14,813 | ~100% | OOM |
| 75% DRAM (128+384) | 18,592 | ~80% | OOM |
1.5TB baseline:
| 1.5TB baseline | 98,582 | 100% | — |
| 50% DRAM (768+768) | 112,069 | **88%** | OOM |

Perf-per-$: 2.1x (50%), 2.7x (62.5%), 3.2x (75%) at 512GB; 1.76x at 1.5TB.
Key: without MEXT, every reduced-DRAM config OOMs (matches our Config C exactly).

**Implication for our lab:** to reproduce MEXT's claim we need a workload with a realistic hot/cold split (~15-30% hot), NOT a full-sweep graph kernel. Either (a) a real STA/signoff tool, or (b) a synthetic skewed-access (Zipfian) memory workload tuned to ~20% hot. GAPBS results should be presented as "adversarial worst-case / stress bound," not as the representative EDA number.

## 7.6 seq_mem (sequential/predictable) — baseline result + the REAL lesson
Baseline (all DRAM, 755GB): 520GB region, 96GB hot, 4 iters. 3 runs identical: **3.56s, ~476 GB/s** cold sweep.

**3.56s is DRAM-BANDWIDTH-BOUND, not latency-bound.** 520GB swept 4x = ~2TB moved / 3.56s ≈ 584 GB/s = full DDR5 bandwidth. The workload does ZERO compute — it just streams memory.

**Why this still won't let MEXT win:** MEXT must move the 416GB cold set through flash (~5-7 GB/s) every iteration. 416GB x 4 / 6GBps ≈ 277s minimum. A pure memory-STREAMING workload is bandwidth-bound and CANNOT be helped by tiering — MEXT still has to physically move every cold byte through slow flash.

### THE UNIFYING FINDING (across all 3 synthetics)
| Workload | Cold pattern | Why MEXT loses |
|---|---|---|
| GAPBS PR/BFS | full random sweep | unpredictable + touches all pages (3x) |
| zipf_mem | random skewed | cold accesses unpredictable (331x) |
| seq_mem | sequential sweep | predictable BUT bandwidth-bound, zero compute (baseline 3.56s) |

**MEXT wins only when: (1) a hot working set fits in reduced DRAM, (2) cold pages are GENUINELY cold — present but RARELY touched, and (3) the app is COMPUTE-bound on the hot set, so prefetch of occasional cold pages hides behind compute.** All our synthetics are memory-bound with no compute and touch cold data too often → worst case for MEXT.

Whitepaper baselines were 14,864s and 98,582s — HOURS-long COMPUTE-heavy signoff jobs. That compute intensity is the missing ingredient no trivial synthetic reproduces.

**Strategic conclusion: a trivial memory-streaming synthetic cannot reproduce MEXT's value — by design. Options: (a) real STA/signoff tool (only faithful reproduction), (b) a compute-heavy synthetic with a small hot set + rarely-touched cold region, or (c) reframe deck honestly around what we proved (OOM prevention = Config C, matches whitepaper) + cite MEXT's published perf numbers.**

## 7.7 compute_mem (COMPUTE-bound, hot/cold) — THE RIGHT PROXY
Region 520GB, hot 96GB (fits in 383GB DRAM), cold_pct=1.0 (99% hot / 1% cold), 2B accesses, 4000 FLOPs/acc, 64 threads.

Baseline (all DRAM, 755GB), 2026-08-05 14:01 UTC:
| Run | Kept | time_s | accesses/s | GFLOPS | cold_hits |
|---|---|---|---|---|---|
| 1 | no | 404.94 | 4,939,010 | 39.5 | 19,996,449 |
| 2 | yes | 405.04 | 4,937,733 | 39.5 | 19,996,449 |
| 3 | yes | 405.08 | 4,937,265 | 39.5 | 19,996,449 |
**Baseline avg (kept): 405.06s.** Zero variance. Compute-bound (not bandwidth-bound like seq_mem). 20M cold accesses total.

MEXT 50/50 arm (383+389), 2026-08-05 15:13 UTC:
| Run | Kept | time_s | accesses/s | GFLOPS |
|---|---|---|---|---|
| 1 | no (warmup) | 454.00 | 4,405,255 | 35.2 |
| 2 | yes | 446.43 | 4,479,996 | 35.8 |
| 3 | yes | 444.22 | 4,502,279 | 36.0 |
**MEXT 50/50 avg (kept): 445.3s.** Note engine LEARNING: 454→446→444 (warmup slower, steady-state faster).

### *** RESULT — PARITY REPRODUCED ***
| Arm | DRAM | MEXT | Total | time_s | vs baseline |
|---|---|---|---|---|---|
| Baseline | 755 | 0 | 755 | 405.06 | 100% |
| MEXT 50/50 | 383 | 389 | 772 | 445.3 | **91% (1.099x)** |
| Half-DRAM no MEXT (Config C, 536GB) | 383 | 0 | 383 | OOM | crash |

> ## UPDATE 2026-08-07 — read this before quoting anything below
>
> A re-run campaign on the same box produced three findings that change how the
> 2026-08-05 results must be presented:
>
> 1. **The 91% parity result did not reproduce.** The identical job (same binary,
>    same parameters, same 50/50 mode) hung after 33 minutes instead of
>    completing in 454 s. It had to be abandoned. **91% is currently a single
>    observation, not a repeatable measurement.**
> 2. **MEXT v1.1.0 has a critical kernel defect.** Corrupted swap accounting
>    (`Free swap = -166,996,008 kB` with `Total swap = 0`) drove a spurious
>    global OOM that killed `mextd` itself despite `oom_score_adj:-1000`, left
>    tasks unkillable in `D` state, and made the node unrecoverable in software —
>    `reboot` hung for ~30 minutes and a BMC power cycle was required.
>    Full write-up: [MEXT_DRIVER_DEFECT_20260807.md](MEXT_DRIVER_DEFECT_20260807.md).
> 3. **The missing OOM control is now run**, on the *same* workload as the
>    headline (see §7.8). Result: `malloc()` refused for the 520 GB region on
>    384 GB of DRAM — without MEXT the job cannot even start.
>
> Baseline reproduced cleanly: 404.99 / 405.25 / 405.22 s (mean **405.24 s**),
> against 405.06 s on 2026-08-05.

**MEXT delivered 91% of all-DRAM performance using 49% less physical DRAM (755→383GB).**
The compute hid the flash latency — the mechanism the whitepaper describes.

> **ERRATUM (2026-08-06).** The original text here read: *"With ~82% of the working set
> (424GB of 520GB) served from flash…"* **That was wrong and must not be repeated.**
> 424 GB is the size of the cold *region*, not flash residency. With 383 GB of DRAM behind
> a 520 GB allocation, **at most 520−383 = 137 GB (~26% of the dataset)** can be
> flash-resident; realistically ~140–160 GB after OS/mextd overhead. This matches the model
> already recorded in §B above for the GAPBS arm (357.6 GB DRAM-resident, ~153 GB overflow
> to flash). **Flash residency was never measured for this run.**

**Caveat — cold-region coverage.** 19,996,449 cold accesses spread over 111,149,056 cold
pages (424 GiB / 4 KiB) is **0.18 accesses per cold page**. compute_mem.c picks cold pages
uniformly at random with no reuse structure, so by Poisson (e^-0.18) **~83% of cold pages
are touched zero times** in the measured loop. Derived, not measured: roughly 0.3–0.4% of
the 2 B accesses are actually served from flash. Two consequences:
  (a) the 9% delta (405 → 445 s) is dominated by the one-time offload/writeback of
      ~140–160 GB plus ~6–7 M demand faults, **not** by sustained tiering traffic;
  (b) uniformly-random cold selection gives the predictive engine no pattern to learn, so
      the 454 → 446 → 444 s trend must **not** be presented as evidence of prediction
      quality without a measured prefetch hit-rate.

**Relationship to the whitepaper.** Our 91% lands inside MEXT's published EDA band
(88–106% parity at 50% DRAM), but this is **not a reproduction of it**. Every controlled
variable differs: workload (our synthetic vs a real STA/signoff tool on a real design),
silicon (EPYC 9655P 96C vs 9755 128C), memory (755 GB vs 512 GB / 1.5 TB), OS/kernel
(Ubuntu 24.04 / 6.8 vs RHEL 8.10 / 6.17.1), and runtime (405 s vs 14,864 s and 98,582 s —
37x to 243x shorter). Landing inside an 18-point-wide band is **corroboration of the
mechanism**, not independent replication of the result.

**Arms are not exactly equal-total.** Baseline 755 GB vs MEXT arm 772 GB = a **2.3% total-
memory advantage to the MEXT arm.** Small, but "same total memory" is not literally true.

**Statistical strength.** 91% derives from n=2 kept runs per arm in a single session with
no reboot-to-reboot repetition and no confidence interval. Baseline variance was
essentially zero (405.04 / 405.08); the MEXT arm's kept runs differed by 0.5%. For
comparison the GAPBS 50/50 arm showed **8.2%** run-to-run spread (783.4 vs 719.1 s) on this
same box — so a sub-1% delta is well inside the noise this platform can produce.

**Perf-per-dollar — do NOT quote 1.8x as measured.** The arithmetic was
0.91 perf / 0.5 DRAM cost = 1.8x, which accounts for **no actual cost**: it excludes the
KIOXIA 7.68 TB NVMe (a real BOM line, and ~20x over-provisioned for 389 GB of MEXT memory),
the MEXT software licence (which §Slide-13 notes is *a function of visible DRAM at boot* —
i.e. it scales with the very thing being saved), the 2 isolated cores, and any power delta.
It also assumes DRAM cost is linear in capacity; on a 12-channel socket you cannot halve
capacity without dropping to 12×32 GB RDIMMs, whose $/GB is flat-to-worse than 64 GB, so
the realistic DRAM cost ratio is ~0.55–0.60, not 0.50. **Also note no DRAM was physically
removed** — the 383 GB arm is a software memmap limit on the same installed 12×64 GB, so
the tested node cost 100% of its DRAM. Any $ figure is a projection about a hypothetical
rebuilt node, not a measurement of this one. **Open item: get real DRAM, NVMe and licence
quotes before putting any perf-per-dollar ratio in front of a customer.**

**Missing control.** There is no compute_mem run at 383 GB with MEXT off. The OOM proof
(Config C) used GAPBS PageRank at 536 GB — a *different workload*. Until the matching
control is run (`./10_set_mode.sh halfdram-nomext && ./08_run_oom_control.sh compute`),
"without MEXT the same job crashes" is unproven for the headline workload.

### The full workload story (why this took 4 workloads)
| Workload | Type | MEXT 50/50 vs baseline | Lesson |
|---|---|---|---|
| GAPBS PageRank | full-sweep, no compute | 3.04x slower | all-hot: nothing to tier |
| zipf_mem | random skew, no compute | ~330x slower | cold accesses unpredictable + no compute to hide latency |
| seq_mem | sequential, no compute | bandwidth-bound (3.56s baseline) | tiering can't beat DRAM bandwidth |
| **compute_mem** | **compute-bound, 1% cold** | **1.10x (91%)** | **MEXT's real case: hot set resident + compute hides cold flash fetches** |

## 8. Open items / notes
- Confirm Azure serial-console access before 50/50 memmap reboot (recovery path).
- OTel collector + Grafana dashboards deferred (need MEXT org/user/pass from Eric).
- LSF Community Edition install pending (single-host cluster for memory-aware scheduling demo).

---

## 7.8 — 2026-08-07 re-run campaign (guarded harness, remote-driven)

Driven over SSH from a workstation via `remote/mextssh.py`; every run guarded by
`01_preflight.sh` and `guard_arm`, with a proof file and JSON manifest per run.
Artifacts: `campaign_labhost/`.

### Arm 1 — baseline (755 GB DRAM, MEXT off, uncapped)

| Run | Time (s) | GFLOPS | Kept |
|---|---|---|---|
| 1 | 404.99 | 39.5 | no (warm-up) |
| 2 | 405.25 | 39.5 | yes |
| 3 | 405.22 | 39.5 | yes |

**Mean 405.24 s** — reproduces 2026-08-05's 405.06 s to within 0.04%.
Spread between kept runs: 0.01%.

### Arm 2 — MEXT 50/50 (384 GB DRAM + 390 GB MEXT) — **FAILED TO COMPLETE**

Run 1 was abandoned at ~33 min (the same job took 454 s on 2026-08-05).

| Elapsed | %CPU | CPU-seconds |
|---|---|---|
| 908 s | 485% | 4409 |
| 1521 s | 289% | 4409 |
| 1958 s | 225% | 4409 |

CPU time frozen while elapsed climbed — the process was blocked, not computing.
Ended `Zl` with a thread wedged in `D`, unkillable, holding 544 GB.
Root cause is a MEXT driver defect, not a workload problem — see
[MEXT_DRIVER_DEFECT_20260807.md](MEXT_DRIVER_DEFECT_20260807.md).

**Flash residency measured for the first time** (during the run, before the hang):

```
/dev/mextb  390.1G total   163.1G USED      <- flash-resident pages
compute_mem RSS 353.5 GB of the 520 GB region
```

**163.1 GB = 31.4% of the dataset.** This settles the erratum above: the original
"~82% served from flash" was wrong by **2.6x**. The predicted ceiling
(520 − 384 = 136 GB minimum, ~140–160 GB realistic) held.

### Arm 3 — half-DRAM, no MEXT (384 GB, mextd disabled) — **CONTROL CONFIRMED**

The control the 2026-08-05 study was missing, now run on the *same* workload as
the headline rather than borrowing GAPBS's OOM.

```
Allocating 520.0 GB (136314880 pages); hot 96.0 GB; cold_pct=1.00; 4000 FLOPs/acc...
malloc: Cannot allocate memory
```

`malloc()` refused outright. Without MEXT the job **cannot start** at 384 GB —
a stronger result than a mid-run OOM-kill: the workload is impossible, not merely
slower. Proof: `oomctl-compute_halfdram-nomext_proof_20260807_075325.txt`.

### What this campaign establishes

| Claim | Status |
|---|---|
| Baseline 405 s is reproducible | **Confirmed** (0.04% across two sessions) |
| Without MEXT the job cannot run at half DRAM | **Confirmed**, same workload |
| Flash residency is ~31%, not 82% | **Measured** |
| MEXT delivers 91% at half DRAM | **Not reproducible** — 1 success, 1 hang |
| MEXT v1.1.0 is stable enough to recommend | **No** — see the defect report |

---

## 7.9 — 2026-08-08 predictability ladder: the mechanism test, finally run

The experiment the whole evaluation was missing. Purpose: give MEXT's predictor a
cold-access stream it CAN predict, and read its own counters to see whether it engages.

**Config:** 384 GB DRAM + 390 GB MEXT (memmap cap, kernel 6.8.0-136 pinned),
520 GB region, 32 GB hot, 256 GB addressable cold set, 40 M accesses **100% to cold**,
**FLOPS=0** (memory-bound — no compute to dilute the signal), 64 threads.
Flash residency during the run: **163.6 GB**. Workload: `cold_order`, order `seq`
(stride-1 — zero entropy, the easiest pattern any prefetcher can face).

### Result: the predictor barely engages, even in its best case

| Counter (`aimlstat`, root) | Value |
|---|---|
| `predictions_sent` | 8,176 |
| `page_prediction_offset_found` / `not_found` | 8,176 / 23,997 → **25.4%** hit rate |
| `pagemap_skipped_not_swapped` | 23,465 — **73% of candidates were already in DRAM** |
| `ai_training_correct` / `total` | **0 / 0** — the learning path never executed |
| `value_delta_tag_upper_bound` | 127 (prefetch reach) |

**8,176 predictions against 40,000,000 cold accesses = 0.020%**, i.e. one prediction per
~4,892 cold accesses, and 0.019% of the 42.9 M flash-resident pages.

The acceptance gate for this rung was ≥90% timely coverage. It is missed by roughly
**four orders of magnitude**. This is not a predictor performing badly on a hard input —
it is a predictor that barely runs on the easiest possible input.

### The v1.1.0 defect reproduced — second independent occurrence

Same fault chain, **different workload and different access pattern**:

```
[245.070] UBSAN: array-index-out-of-bounds ... mext_watch.c:311:26
[245.088] index 0 is out of range for type 'mext_event_record [*]'
[267.114] Oops: 0002 [#1] PREEMPT SMP NOPTI
[267.138] RIP: 0010:chrdev_store+0x301/0x820 [mext]
```

(2026-08-07 saw the same at 333 s / 353 s with `compute_mem`.) The run then wedged:
CPU time froze at 4,881 s while elapsed climbed 834 → 1,029 s. Recovery required
`bmc.py cycle`. **The defect is reproducible and not workload-specific** — it is
triggered by sustained MEXT flash traffic.

### Consequences

- The `seq` counters are a **lower bound** over ~14 min of pre-hang execution.
- The remaining rungs (stride / loop / chase / rand) **could not be reached**. A
  monotonic TC curve across patterns remains unmeasured.
- But the headline question is answered for the best case: on a perfectly sequential
  cold stream, MEXT v1.1.0's Transcend predictor issued predictions for 0.02% of
  demanded accesses. **Whatever value MEXT delivered in our tests, it did not come
  from the AI predictor.** It came from flash acting as a capacity tier.

Artifacts: `LADDER_seq_predictor_20260808.txt`, `DEFECT_REPRO_20260808.txt`,
`dmesg_ladder_20260808.txt`, `ladder_mext5050_*.csv`.

---

## §7.10 — STA-shaped A/B: 100% DRAM vs 50/50 MEXT (2026-08-08)

**This section corrects §7.8–7.9.** The "predictor barely engages" finding above was
real as measured, but it was measured on an artificial stride-1 sweep. On a workload
shaped like the EDA tools MEXT actually targets, the same engine behaves completely
differently.

### Why a new workload

The engagement deck names PrimeTime/Tempus as the priority target. Every earlier proxy
here (`compute_mem`, GAPBS, the ladder) picked cold pages **uniformly at random** —
the one access pattern a netlist never produces. MEXT's own docs say the engine
"predicts SEQUENCES of future memory page accesses"; a uniform random stream has no
sequence. We were measuring the predictor's worst case and reporting it as its
performance.

`sta_mem.c` models the structure instead: separate node state (hot) from parasitic
payload (cold), levelized graph traversal, fanins drawn from a 4096-node window,
multi-corner reuse where corner 0 loads and later corners touch only the active cone.

### The A/B — identical workload, identical usable memory

| | ARM 1 — Baseline | ARM 2 — MEXT 50/50 |
|---|---|---|
| Physical DRAM visible to OS | 755 GB | 384 GB (`memmap` cap) |
| MEXT memory | none (`mextd` disabled) | 390 GB |
| **Total usable** | **755 GB** | **774 GB** |
| Workload | `sta_mem` 410 GB DB, 20 M nodes, 3000 corners, 20% cone, 64 threads | IDENTICAL |

| Arm | Run 1 | Run 2 | Run 3 | Mean (kept) | Spread |
|---|---|---|---|---|---|
| Baseline 755 GB | 28.74 s | 29.16 s | 29.17 s | **29.16 s** | 0.03% |
| MEXT 50/50 | 42.02 s | 41.75 s | aborted* | **41.89 s** | 0.64% |

\* third MEXT run lost to the v1.1.0 driver defect.

**Result: 69.6% of pure-DRAM performance, 1.44x runtime, 44% longer.** The delta is
~70x the larger noise floor. Reference: MEXT claims 85–95%; Cadence measured 10–20%
longer. Same direction, larger penalty.

### The predictor DOES engage — §7.9 is superseded

| `aimlstat` counter | Stride-1 sweep (§7.9) | STA workload |
|---|---|---|
| `predictions_sent` | 8,176 | **14,275,591** |
| offset hit rate | 25.4% | **62.6%** |
| `ai_training_correct / total` | 0 / 0 (never ran) | **42,658 / 51,252 = 83.2%** |
| `pagemap_skipped_not_swapped` | 23,465 | 5,241,766 |

The learning path executed for the first time in this study. **The earlier conclusion
was an artifact of the test, not a property of MEXT.**

### Load-dominated vs steady-state — read this before quoting any number

| Corners | Baseline | MEXT 50/50 | % of pure DRAM | Regime |
|---|---|---|---|---|
| 4 | 0.05 s | 12.01 s | **0.4%** | one-time fault-in dominates |
| 3000 | 29.16 s | 41.89 s | **69.6%** | analysis dominates |

Same machine, same split — the ratio moves from 0.4% to 70% on run length alone. The
~26 GB fault-in is paid once. Size a POC so analysis is ≥10x the load, or report the
two separately.

### Where MEXT fits

| Workload | MEXT vs 100% DRAM | EDA analogue |
|---|---|---|
| STA timing analysis | **70%** | PrimeTime, Tempus — the fit |
| Compute-bound, small cold rate | 91% | signoff with light DB access |
| Full-graph sweep (GAPBS) | 35% | in-memory analytics — avoid |
| Uniform random | 0.3% | no real EDA analogue — avoid |

Three conditions must all hold: hot set fits reduced DRAM; a genuinely cold region
exists; the cold access has structure to learn.

### The defect, fifth occurrence

Same chain (`UBSAN mext_watch.c:311` → `Oops chrdev_store+0x301`), now across three
workloads. BMC power cycle to recover. Reproducible, not workload-specific.

Deck: `decks/MEXT_EDA_AB_Report.pptx`. Source: `mext-fae-harness/sta_mem.c`.

---

## §7.11 — Two-workload EDA A/B: PrimeSim and PrimeTime (2026-08-09)

Adds a second EDA workload shape. §7.10's STA result stands and is reproduced here;
the new finding is that **workload shape moves the answer by 24 points** on the same box,
same day, same memory split.

### New workload: `primesim_mem.c`

Models PrimeSim/HSPICE transient circuit simulation, which has a genuinely different
memory shape from STA:

| | `sta_mem` (PrimeTime) | `primesim_mem` (PrimeSim) |
|---|---|---|
| Inner loop | levelized graph traversal | Newton-Raphson solve per timestep |
| Hot set | **fixed** 20% critical cone | **migrates** through the design |
| Cold tier | parasitics / liberty | waveform history + quiescent subcircuits |
| Cold access pattern | re-read per corner | append-only, sequential |

Waveform history is the cleanest cold tier in the harness: written once as the run
advances, never re-read until post-processing, and on a long transient it is the largest
allocation in the process. That is why PrimeSim tiers so much better than STA.

### The A/B — identical workload, identical usable memory

ARM 1: 755 GB DRAM, mextd disabled. ARM 2: 383 GB DRAM + 389 GB MEXT = 772 GB.

| Workload | No MEXT | MEXT 50/50 | % of pure DRAM | Slowdown |
|---|---|---|---|---|
| **PrimeSim** — 410 GB, 40 M devices, 20 000 steps, newton=8, active=0.15 | 78.41 s (0.17%) | 81.24 s (0.57%) | **96.5%** | 1.04x |
| **PrimeTime** — 410 GB, 20 M nodes, 3000 corners, cone=0.20 | 29.58 s (2.33%) | 40.69 s (2.16%) | **72.7%** | 1.38x |

3 runs per arm, run #1 discarded. **PrimeSim lands inside MEXT's claimed 85–95% band.**
The STA number reproduces §7.10 (72.7% here vs 69.6% there) on an independent boot.

### Active-window sweep — BOTH ARMS re-run at every point

| active_frac | No MEXT | MEXT 50/50 | % of pure DRAM |
|---|---|---|---|
| 5% | 30.81 s | 33.26 s | 92.6% |
| 15% | 77.62 s | 79.93 s | **97.1%** |
| 30% | 278.06 s | 293.76 s | 94.7% |
| 50% | >20 min | >20 min | both aborted — the workload explodes, not MEXT |

**The ratio is stable at 92.6–97.1% across a 6x range of absolute runtime.** The headline
is not a cherry-picked operating point.

> **A mistake worth recording.** Reading the MEXT-arm times *alone* (33 / 80 / 294 s) looks
> like MEXT falling off a cliff at a 30% active window. It is not — the baseline also went
> to 278 s. The workload got 3.6x harder and MEXT tracked it. **Always re-run both arms at
> every sweep point**, or you will report a cliff that does not exist.

Newton sweep (MEXT arm): 22.35 / 42.39 / 80.07 / 158.14 s for newton = 2/4/8/16 — linear,
so compute-per-access moves absolute time without moving the ratio.

### Predictor counters

Read as root after both arms; **cumulative across both workloads**, so not attributable
to either alone.

| Counter | Value |
|---|---|
| `predictions_sent` | 37,662,901 |
| `page_prediction_offset` found / not_found | 37,662,901 / 30,749,509 = 55.1% |
| `ai_training_correct / total` | 165,658 / 174,389 = **95.0%** |
| `pagemap_skipped_not_swapped` | 7,437,872 |

The runner reported `UNAVAILABLE` rather than `0` when the sudo timestamp expired mid-arm —
working as designed. A silent `0` is how the withdrawn "predictor barely engages"
conclusion happened.

Artifacts: `EDA_AB_RESULT_20260809.txt`, `sweep_baseline_20260809.csv`,
`sweep_mext5050_20260809.csv`, and the four per-arm CSVs.
Deck: `decks/MEXT_EDA_AB_Report.pptx` (9 slides).

---

## §7.12 — EDA tool suite: which tools should get MEXT (2026-08-09)

Eight workloads modelling the memory shapes in AMD's published EDA workload
table, run as a same-footprint A/B. **The deployment answer is per-tool and the
spread is 11x.**

### Results — 410 GB footprint, 755 GB DRAM vs 383 GB DRAM + 389 GB MEXT

| Workload | No MEXT | MEXT 50/50 | % of pure DRAM | Verdict |
|---|---|---|---|---|
| PrimeSim / HSPICE transient | 78.10 s | 80.60 s | **96.9%** | DEPLOY |
| VCS / Xcelium RTL sim | 82.84 s | 101.58 s | **81.6%** | CONSIDER |
| Fusion Compiler synthesis | 93.15 s | 142.04 s | **65.6%** | CAUTION |
| RedHawk-SC IR/EM | 88.74 s | 361.87 s | **24.5%** | AVOID |
| Tessent ATPG | 87.76 s | 367.68 s | **23.9%** | AVOID |
| Calibre nmDRC | 88.40 s | >1028 s* | **<8.6%** | AVOID |

\* stopped at 1028 s; a lower bound on the slowdown, not a measurement.

### THE PREDICTIONS WERE MOSTLY WRONG — five of seven

Verdicts were predicted from AMD's workload table (footprint, performance
levers, affinity) BEFORE measuring:

| Workload | Predicted | Measured | Why the prediction failed |
|---|---|---|---|
| RedHawk | GOOD | 24.5% AVOID | AMD lists "disk" as a lever, so I assumed it already spills and a managed flash tier would beat uncontrolled eviction. Wrong: the solver re-reads the grid every iteration, so the tier thrashes. |
| Tessent ATPG | MEDIUM | 23.9% AVOID | The fault list does collapse, but every generated pattern fault-simulates against the whole circuit, so the circuit never cools. |
| VCS | AVOID | 81.6% CONSIDER | I over-weighted "memory latency" as a listed lever. Per-job footprint is only 4.5 GB, so each hot set fits DRAM even halved. |
| PrimeSim | GOOD | 96.9% DEPLOY | Correct. |
| Calibre | AVOID | <8.6% AVOID | Correct. |

**Neither footprint nor published performance levers predict MEXT fit.** The two
"large footprint, already spilling, must be a good fit" calls produced the two
worst results in the suite. The deciding property is whether the tool RE-READS
its bulk data.

### Two sizing traps, both hit during this campaign

1. **Run length.** Formality's baseline was 7.13 s against an ~82 s fault-in, so
   its "8.0% of pure DRAM" was 92% load. **Result discarded, not reported.** The
   >=10x rule from 7.10 applies to every workload, not just STA.
2. **Hot-region proportion.** Sizing Calibre at `geoms_M=200` put only 4.5 GB of
   the 410 GB footprint in the swept database — a full-sweep workload silently
   became a mostly-cold one, and would have made DRC look like a GOOD MEXT case,
   the exact opposite of the truth. Caught before the run; the `FULL[]` table in
   `run_suite.sh` is now calibrated per tool.

### Cross-validation

PrimeSim ran 80.60 s here vs 81.24 s standalone in 7.11 (0.8% apart) on an
independent boot, which is a useful check that the suite harness and the
standalone runners agree.

### Defect

The v1.1.0 defect fired again during the MEXT arm — now **7 occurrences across
5 workloads**. The runs survived; CPU time kept advancing.

Artifacts: `eda-suite/results/suite_baseline_20260809_063529.csv`,
`suite_mext5050_20260809_070607.csv`, `verdicts_20260809.json`.
Suite: `eda-suite/` (sources, runner, comparator, README).
Deck: `decks/MEXT_EDA_Suite_Report.pptx` (7 slides).

---

## §7.13 — MEXT RAM View: the mechanism measured directly (2026-08-09)

Every verdict up to §7.12 inferred the cold tier from RUNTIME. RAM View measures
page temperature directly, and it confirms the mechanism.

### RAM View is an OTel exporter, not a UI

`mextviewd` ships in `/opt/mext/bin` but is **disabled by default**, and
`otel_collector_host` is empty. It pushes OTLP/gRPC to `<host>:4317` and does
nothing at all if no collector listens. The lab box has no collector, no docker,
no pip and no `python3-venv`.

Rather than install a stack on an FAE box, `eda-suite/otel_sink.py` is a
dependency-free receiver: enough HTTP/2 for a unary gRPC call, enough protobuf
to decode an `ExportMetricsServiceRequest`. **Validated against ground truth** —
its decoded total read 755.0 GB against `free -g`'s 755 GB.

126 metrics arrive per scrape at a 5 s poll. The one that matters is
`sys_mem_temperature_ipt_temp_bucket_kb`: memory bucketed by time since last
access, sampled via Idle Page Tracking (~0.13% of pages).

### THE RESULT — same box, same 410 GB footprint, both runs >8 minutes

| Bucket | PrimeSim (96.9%) | Calibre DRC (<8.6%) |
|---|---|---|
| HOT — touched within 15 s | 0.3 GB (**0.1%**) | 395.1 GB (**99.7%**) |
| COLD — untouched 5+ min | 394.1 GB (**99.5%**) | 1.0 GB (**0.3%**) |
| Tracked | 396.2 GB | 396.4 GB |

**This is the entire suite result in two numbers.** PrimeSim leaves 99.5% of its
memory genuinely idle — an enormous tier for MEXT to move to flash. Calibre
re-touches 99.7% of the *same* footprint inside every 15 s window. MEXT cannot
tier what the tool keeps touching.

The runtime numbers in §7.12 are not a mystery to be explained; they follow
directly from this.

### A TRAP THAT INVALIDATES A SHORT PROFILE

At the calibrated ~90 s workload sizes, RAM View reported **0.1-0.3% cold for
every workload including PrimeSim** — because a page physically cannot reach the
">=5 min" bucket in a 90 s run. Read naively that says "no EDA workload has a
cold tier", which is the opposite of the truth.

Re-running PrimeSim for >8 min moved it from 0.1% to **99.5% cold**. Same
workload, same footprint, same box; only the run length changed.

**Profile for at least 10 minutes, or the answer is an artifact of the probe.**
This is the same run-length failure as 7.10 and the discarded Formality result
in 7.12 — a third instance, now in the instrumentation rather than the timing.

### Intermediate readings (90 s runs, for the record)

| Workload | tracked | hot <15 s | warm | cold >=5 min |
|---|---|---|---|---|
| calibre_mem | 364.1 GB | **99.7%** | 0.1% | 0.2% |
| redhawk_mem | 362.8 GB | 27.5% | 72.2% | 0.3% |
| primesim_mem | 364.0 GB | 17.4% | 82.5% | 0.1% |

Even at 90 s the hot fraction alone separates Calibre (99.7%) from PrimeSim
(17.4%), so hot-bucket share is the usable signal on a short probe. The cold
bucket needs the long run.

### Box left as found

`mextviewd` stopped and still `disabled`; sink stopped; baseline 755 GB, no
memmap, kernel 6.8.0-136, mextd inactive/disabled.

Artifacts: `eda-suite/results/ramview_scrapes_20260809.jsonl` (9 MB of raw
scrapes), `ramview_marks_20260809_085802.csv`, `ramview_long_marks_20260809.csv`.
Tools: `eda-suite/otel_sink.py`, `ramview_probe.sh`, `ramview_analyze.py`.

---

## §7.14 — A/B re-run with RAM View on BOTH arms (2026-08-09)

Independent re-run of the two-workload A/B, with MEXT RAM View sampling page
temperature on the MEXT arm as well as baseline. §7.13 only ever profiled
baseline, so the MEXT-arm distribution is new.

### The A/B reproduces

| Workload | No MEXT | MEXT 50/50 | % of pure DRAM | vs §7.11 |
|---|---|---|---|---|
| PrimeSim transient | 78.17 s | 80.06 s | **97.6%** | was 96.9% |
| PrimeTime STA | 29.30 s | 41.64 s | **70.4%** | was 72.7% |

Separate boots, separate arm switches, 3 runs each with #1 discarded. Both
within ~2 points of the published figures.

Predictor counters, cleared before the arm: **54,233,249 predictions**, offset
hit 54,233,249 / 43,070,433 = **55.7%**, `ai_training_correct/total` = 258,727 /
269,409 = **96.0%**.

### Page temperature — all four combinations, all settled

| Workload | Arm | tracked | HOT <15 s | COLD >=5 min |
|---|---|---|---|---|
| PrimeSim | no MEXT | 348.1 GB | 0.2% | **99.4%** |
| PrimeSim | MEXT 50/50 | 347.6 GB | 0.2% | **99.4%** |
| STA | no MEXT | 410.3 GB | 3.8% | **96.2%** |
| STA | MEXT 50/50 | 320.1 GB | 4.3% | **93.7%** |

Two observations that only the both-arms profile can give:

1. **MEXT does not change a workload's temperature distribution.** PrimeSim reads
   99.4% cold on both arms; STA 96.2% vs 93.7%. The shape is a property of the
   tool, not of the memory configuration — which is what makes it usable as a
   *predictor* before anyone installs MEXT.
2. **Tracked memory drops 410 -> 320 GB on STA's MEXT arm.** Pages MEXT has moved
   entirely to flash are no longer resident, so IPT cannot see them. That gap is
   the tiering, visible directly.

### CORRECTION TO 7.13's MODEL — cold SIZE is not the discriminator

7.13 concluded from PrimeSim (99.5% cold) vs Calibre (0.3% cold) that cold
fraction is the deciding property. **That generalisation was too strong.** With
both arms profiled:

| | cold % | cold demand rate | % of pure DRAM |
|---|---|---|---|
| PrimeSim | 99.4% | **0.63 GB/s** | 97.6% |
| STA | 93.7% | **1,182 GB/s** | 70.4% |

Cold fraction differs by 1.06x. Cold demand rate differs by **1,900x**. Both
workloads have an enormous idle region; what separates them is how hard they
PULL on it. MEXT serves a large idle tier cheaply and cannot serve a
terabyte-per-second demand for cold pages over flash.

Calibre remains the extreme case at the other end (99.7% hot, nothing to tier),
so 7.13's *observation* stands. Its *rule* does not: use cold demand rate
(`cold_demand_GBps`, already emitted by every workload in the suite), or as a
proxy the HOT band — PrimeSim 0.2% vs STA 3.8-4.3%, ~20x, which tracks the
runtime cost far better than the cold fraction.

### Run-length trap, third confirmation

STA's first profile ran 135 s against the 330 s settle window, so its cold
bucket could not populate and `ramview_profile.py` refused to mark it settled —
the guard working as designed. Re-run at 50,000 corners (~8 min) it reads 96.2%
cold. **Do not quote a cold fraction from a run shorter than ~6 minutes.**

### Artifacts

`eda-suite/results/`: `abrv_baseline.jsonl`, `abrv_baseline2.jsonl`,
`abrv_mext5050.jsonl` (25 MB of raw scrapes), the marks CSVs, `ab_*_2026*.csv`,
`ab_mext5050_predictor_*.txt`, `ramview_profile.json`.
Charts: `build/assets/ramview_ab.png`, `ramview_stacked.png`, generated by
`build/ramview_chart.py` from the JSON.
Deck: `decks/MEXT_EDA_AB_Report.pptx` (11 slides, two now charted).

Box left as found: mextviewd stopped and disabled, sink stopped, baseline
755 GB, no memmap, kernel 6.8.0-136, mextd inactive/disabled.

---

## §7.15 — CORRECTION: STA's 70% was a benchmark artifact, not a PrimeTime property

Asked why PrimeTime looked so much worse than PrimeSim, I audited `sta_mem.c`
rather than defending the number. **The 70% does not hold up.**

### What I found

`sta_mem` was sized to ~29 s of analysis; `primesim_mem` to ~78 s. Both load the
same 410 GB database, so both pay the same one-time fault-in when MEXT has to
pull it back from flash. Measured on both arms:

| Run length | No MEXT | MEXT 50/50 | **delta** | % of pure DRAM |
|---|---|---|---|---|
| 3000 corners | 28.98 s | 41.48 s | **12.50 s** | **69.9%** |
| 12000 corners | 119.91 s | 127.52 s | **7.61 s** | **94.0%** |

**The delta is roughly constant; only the ratio moves.** That is the signature of
a fixed cost being amortised. Same box, same workload, same memory split — STA
reads 70% or 94% depending only on how long I let it run.

PrimeSim: 78.17 -> 80.06 = 97.6%, delta 1.89 s. Its analysis phase was simply
long enough that the same fault-in disappeared into the noise.

### Two separate defects, both mine

1. **Unequal run lengths across workloads.** The >=10x run-length rule from 7.10
   was applied per workload against its own fault-in, but never ACROSS
   workloads. Comparing a 29 s job to a 78 s job makes the shorter one look
   worse by construction. Any cross-workload comparison must equalise the ratio
   of analysis time to fault-in, not just clear a threshold.

2. **`sta_mem` re-reads parasitics every corner, contradicting its own comment.**
   The header says later corners "touch parasitics only for the ACTIVE CONE
   being re-timed", but the code is `if (corner == 0 || i < hot_nodes)` — the
   same fixed 20% cone, in full, on every corner. That is ~74 GB of parasitic
   re-reads per corner against a real tool's read-once-at-link SPEF annotation.
   It inflates `cold_demand_GBps` by roughly the corner count.

### The 1,900x cold-demand gap in 7.14 is also an artifact

`sta_mem` allocates one parasitic slot PER NODE (4M slots touched per corner);
`primesim_mem` allocates 4096 subcircuit blocks TOTAL (~614 touched per step).
So STA re-reads ~74 GB per corner and PrimeSim ~2.4 MB per step. **That ratio is
my choice of data structure, not a difference between STA and SPICE.**

Cone sweep confirms cold demand is a free parameter here: hot_frac 0.20 / 0.05 /
0.01 gives 2010 / 577 / 225 GB/s. But shrinking the cone barely moved the ratio
(70.1% -> 64.6%), which is what pointed at the fixed fault-in instead.

### What this changes

- **Do not quote "PrimeTime 70%" or "STA is a worse MEXT fit than SPICE."** The
  measured spread for the same workload is 70-94%, set by run length.
- **The 7.14 conclusion that cold DEMAND RATE decides the verdict is withdrawn.**
  It was inferred from a gap that my data-structure choice created.
- **7.12's suite verdicts are suspect for the same reason.** Every workload was
  calibrated to ~90 s of analysis against an identical 410 GB fault-in, so the
  fixed cost is a similar absolute penalty for all of them — but tools whose
  natural analysis phase is short will be systematically punished.
- **What still stands:** PrimeSim at 97.6% with a 1.89 s delta; the capacity
  result; Calibre at 99.7% hot with nothing to tier (a mechanism, not a ratio).

### What a real PrimeTime run would look like

A production signoff job runs for HOURS over a database loaded once. On the
amortisation curve above that is far to the right of the 12000-corner point, so
the honest expectation for real multi-corner STA is **the 94% end, not 70%** —
and quite possibly better, since a real tool annotates SPEF once rather than
re-reading it every corner as my model does.

Fix required before re-running the suite: equalise analysis-time-to-fault-in
ratio across workloads, and make `sta_mem`'s per-corner parasitic access match
its own documented intent.

---

## §7.16 — PrimeSim run-length sweep, and the corrected two-tool picture

§7.15 showed PrimeTime's 70% was a run-length artifact. The obvious next
question: **is PrimeSim's 97% flattered the same way?** It is — partly.

### PrimeSim run-length sweep, both arms measured, 410 GB

| Timesteps | No MEXT | MEXT 50/50 | delta | % of pure DRAM |
|---|---|---|---|---|
| 2 000 | 9.15 s | 11.75 s | 2.60 s | **77.9%** |
| 5 000 | 20.49 s | 22.72 s | 2.23 s | **90.2%** |
| 20 000 | 77.80 s | 80.24 s | 2.44 s | **97.0%** |

**PrimeSim is not immune to the run-length effect** — a 9 s job lands at 77.9%,
close to where a 29 s STA job landed. What differs is the SIZE of the fixed cost:

| Tool | mean one-time fault-in |
|---|---|
| PrimeSim | **2.42 s** |
| PrimeTime | **10.05 s** |

Both deltas are flat in job length (PrimeSim 2.60 / 2.23 / 2.44; PrimeTime
12.50 / 7.61). Neither is an ongoing per-access tax. PrimeSim's database is
simply ~4x cheaper to fault in, so its curve starts higher and converges sooner.

### The corrected framing

The right answer is a CURVE against job length, not a percentage:

- PrimeSim: 78% at 9 s -> 90% at 20 s -> **97% at 78 s**
- PrimeTime: 70% at 29 s -> **94% at 120 s**

Both are still rising at the right edge of what was measured. A production
signoff or a multi-hour transient sits far to the right of anything here, so
**both tools should be expected at the top of their curves**.

This also finally explains 7.10's "0.4% at 4 corners" — same mechanism, just an
extreme point on the same curve.

### Why PrimeSim still leads

RAM View, settled: PrimeSim keeps **0.2%** of memory hot against PrimeTime's
3.8-4.3%, and the profile is identical on both arms (99.4% cold either way).
The small hot band is what MEXT must keep in DRAM, and it is the property that
makes an IPT profile a usable pre-purchase predictor.

### Deck

`decks/MEXT_PrimeSim_AB_Report.pptx` (9 slides) leads with PrimeSim, presents the
curve rather than a single number, carries the corrected PrimeTime data, and has
a dedicated slide withdrawing "PrimeTime 70%" and the cold-demand-rate rule.
Charts: `build/assets/ps_curve.png`, `ps_faultin.png`, `ps_ramview.png`, all
generated by `build/primesim_chart.py` from
`eda-suite/results/primesim_ab.json`.

Not measured: the asymptote. The longest job here is 232 s. A multi-hour run
would pin down where each curve flattens.

---

## §7.17 — RAM View audit: the "99.4% cold" is an ARTIFACT. So is much of the 97%.

Challenged on whether >90% cold could be real for a workload running flat out on
64 threads, I traced the raw scrapes instead of defending the number. **It does
not hold up.**

### The bucket timeline gives it away

Every 5 s scrape across the 364 s PrimeSim profile, GB per bucket:

| t+s | Untrackable | <15s | <1m | <2m | <3m | <5m | >=5m |
|---|---|---|---|---|---|---|---|
| 13 | 358.7 | **395.1** | 0.0 | 0.0 | 0.0 | 0.0 | 1.2 |
| 28 | 358.7 | 0.3 | **394.9** | 0.0 | 0.0 | 0.0 | 1.2 |
| 73 | 358.7 | 0.6 | 0.0 | **394.5** | 0.0 | 0.0 | 1.2 |
| 133 | 358.7 | 0.8 | 0.3 | 0.3 | **393.8** | 0.0 | 1.2 |
| 193 | 358.7 | 0.5 | 0.5 | 0.5 | 0.3 | **393.5** | 1.2 |
| 303 | 358.7 | 0.3 | 0.1 | 0.5 | 0.5 | 317.1 | **77.7** |
| 313 | 358.7 | 0.3 | 0.1 | 0.5 | 0.5 | 0.7 | **394.2** |

**The ~394 GB block never splits.** It migrates lock-step through every bucket at
exactly the rate a clock ages it, then parks in `>=5 min`. That is the signature
of a cohort touched ONCE and abandoned — not a live working set with an idle
tail.

### The source confirms it

`primesim_mem.c` at 410 GB / 40 M devices allocates:

| Region | Size | Actually touched during the run |
|---|---|---|
| DEVICES | 2.4 GB | every Newton iteration (genuinely hot) |
| MATRIX | 0.1 GB | every iteration (genuinely hot) |
| SUBCKT | 135.8 GB | ~614 pages/step, window migrates — genuinely exercised |
| **WAVEFORM** | **271.6 GB** | **one page per timestep = 0.076 GB total** |

The waveform loop is `wave[wpage * PAGE] = ...` — a single byte in a single page
per timestep. Over 20 000 timesteps that writes **0.076 GB of 271.6 GB**. The
other **99.97% is written once by the first-touch loop and never read or written
again.**

Only **138 GB of the 410 GB (33.8%) is genuinely exercised.** The rest is
allocated-and-abandoned.

### This inflates the runtime result too, not just the RAM View number

MEXT's cost is fetching evicted pages back on demand. A region that is never
read after allocation generates **zero demand**, so MEXT can evict all 271 GB for
free. The tiering is unopposed by construction.

A real SPICE transient writes waveform data continuously — every probed node,
every timestep — and reads it back in post-processing. My model writes 0.076 GB
where a real run writes hundreds of GB, and never reads any of it.

**So both the "99.4% cold" and a material part of the "97% of pure DRAM" come
from the same defect.**

### PrimeTime is not affected the same way

`sta_mem` streams all 409 GB of parasitics on corner 0 and re-reads the 20% cone
every corner — 100% of its footprint is genuinely exercised. Its 94% is a
measurement of real tiering demand. **The two workloads were never comparable,
and PrimeSim's is the flattered one.**

### Status of published numbers

- **WITHDRAWN: "94-99% of an EDA job's memory is idle."** It measures my
  allocator, not an EDA tool.
- **WITHDRAWN: "PrimeSim 97% of pure DRAM."** Inflated by a 271 GB region that
  generates no fetch demand. The true figure is unknown and lower.
- **PrimeTime 94% is unaffected by this defect** and remains the better-founded
  of the two, subject to the separate 7.15 caveats.
- The RAM View TOOLING is fine — `otel_sink.py` decoded correctly and was
  validated against `free -g`. It reported exactly what the workload did. The
  fault is in the workload.

### Fix before re-running

`primesim_mem.c` must write waveform data **proportional to the active device
count per timestep**, not one page, and must **read the region back** in a
post-processing pass. Until then, do not quote a PrimeSim ratio or any
cold-fraction figure.

Generalises: **check that allocated == exercised before trusting any
cold-fraction metric.** A first-touch loop makes any region look cold five
minutes later.

---

## §7.18 — primesim_mem FIXED and re-run. PrimeSim's 97% collapses to 45%.

Acting on the §7.17 audit, `primesim_mem.c` was corrected and both arms re-run.

### The fix

Two changes, both restoring behaviour a real transient has:

1. **Waveform writes now scale with the active device count.** Was one page per
   timestep (`wave[wpage*PAGE] = ...`); now `WAVE_BYTES_PER_DEV = 64` bytes per
   active device per step, appended at a wrapping cursor. At the default 6 M
   active devices that is ~384 MB/step instead of 4 KB.
2. **A post-processing pass reads the waveform region back.** Without it the
   region is write-only, generates no fetch demand, and MEXT evicts it for free.

Added `wave_gb_alloc` / `wave_gb_written` to the output line as an audit field:
if written is a rounding error next to allocated, no cold-fraction figure from
that run should be trusted.

### The corrected A/B — both arms measured, 410 GB

| Timesteps | No MEXT | MEXT 50/50 | delta | % of pure DRAM | waveform GB written |
|---|---|---|---|---|---|
| 2 000 | 9.41 s | 78.94 s | 69.53 s | **11.9%** | 715 |
| 5 000 | 21.13 s | 114.35 s | 93.22 s | **18.5%** | 1 788 |
| 20 000 | 79.57 s | 175.66 s | 96.09 s | **45.3%** | 7 153 |

Before the fix, the same step counts read **77.9% / 90.2% / 97.0%**.

### What changed, and why it matters

The delta is **no longer a fixed cost**. It grows 70 s -> 93 s -> 96 s and the
ratio improves with run length only because the baseline grows faster. Cold
demand went from 0.43 GB/s to 45.7 GB/s. This is **ongoing tiering traffic** —
MEXT genuinely fetching and evicting — which the broken workload never generated.

The baseline barely moved (9.15 -> 9.41 s at 2 000 steps): writing 715 GB
through a 271 GB region costs almost nothing when it is all DRAM. The entire
difference lands on the MEXT arm, which is the honest measurement.

### Status

- **"PrimeSim 97% of pure DRAM" is WITHDRAWN and REPLACED by 45.3%** at the
  longest run measured, still rising with job length.
- **PrimeSim is no longer the best EDA case.** On these corrected numbers
  PrimeTime (94%) is materially better, and the ordering in every earlier deck
  is reversed.
- The 7.15 conclusion that job length dominates still holds — 11.9% to 45.3%
  across a 8.5x range — but PrimeSim's curve sits far below PrimeTime's.
- Not established: where PrimeSim's curve flattens. It is still climbing at
  20 000 steps; a much longer run is needed before quoting an asymptote.

### Wider consequence

Every workload in `eda-suite/src/` needs the same allocated-vs-exercised audit.
`primesim_mem` passed review twice — including an adversarial pass that
explicitly checked for first-touch coverage — because the region WAS
first-touched. The defect was that it was never touched AGAIN. Add
written-vs-allocated accounting to each workload before re-running the suite.

---

## §7.19 — PrimeSim convergence: 45.3% was a floor. It reaches 84.2%.

7.18 measured 45.3% at 20 000 timesteps and flagged that the curve was still
climbing. Extended to 60 000 and 150 000 steps on both arms.

| Timesteps | No MEXT | MEXT 50/50 | delta | % of pure DRAM |
|---|---|---|---|---|
| 2 000 | 9.41 s | 78.94 s | 69.5 s | 11.9% |
| 5 000 | 21.13 s | 114.35 s | 93.2 s | 18.5% |
| 20 000 | 79.57 s | 175.66 s | 96.1 s | 45.3% |
| 60 000 | 235.56 s | 326.02 s | 90.5 s | **72.3%** |
| 150 000 | 586.98 s | 696.98 s | 110.0 s | **84.2%** |

**The delta has plateaued at ~90-110 s** across a 62x range of job length, so
the ratio keeps improving as the job grows. At 150 000 steps (a ~10 minute job)
PrimeSim reaches 84.2% and is still rising.

Predictor over the long runs: 76,578,565 predictions, 63.8% offset hit rate,
training path 225,207/374,037 = 60.2%.

### Final position for both workloads

| Workload | Job length | % of pure DRAM |
|---|---|---|
| PrimeTime / Tempus | 12 000 corners (120 s) | **94.0%** |
| PrimeSim / HSPICE | 150 000 timesteps (587 s) | **84.2%** |

Neither curve has flattened. Both are values AT THOSE JOB LENGTHS, not
asymptotes — a real signoff or transient runs for hours, further right than
anything measured here.

**PrimeTime remains the better case**, both in absolute terms and per second of
job. That is the reverse of every pre-7.17 deck.

### Deck

`decks/MEXT_EDA_AB_Report.pptx` rebuilt (8 slides) with these numbers, the
run-length curve, the memory trade, and a dedicated slide withdrawing the old
PrimeSim figures and explaining the defect. Charts from
`build/final_chart.py` reading `eda-suite/results/mext_ab_final.json`.

Long-run points are n=1: box time went into run length rather than repeats.
Shorter points reproduced within ~2 points across boots.
