# MEXT FAE Qualification Harness

Tooling to answer one question at a customer site: **will MEXT help this workload?**
Built on the AMD FAE lab box (`labhost`, EPYC 9655P, 755 GB DRAM, KIOXIA 7.68 TB NVMe).

> ## Read [START_HERE.md](START_HERE.md) first
> It is the entry point for this box: box state, what each test is for and **why**, the
> reproduce steps, and the hazards. The table below is the short version.

## Start here — what the data actually supports

| | |
|---|---|
| **PROVEN** | **Capacity.** A 520 GB job on 384 GB DRAM had `malloc()` **refused** without MEXT and completed with it. Binary outcome — no ratio, no predictor, no vendor counter, no noise floor. Still MEXT's strongest claim. |
| **MEASURED 2026-08-08** | **70% of pure-DRAM performance at half the DRAM** on an STA-shaped workload — 29.16 s vs 41.89 s, 1.44x runtime. One synthetic, one 50/50 split, one machine, **n=2** on the MEXT arm. Quote it with that clause or not at all. Read it as a **floor**: varying only FLOPs-per-access moves the same experiment from a 13.8x loss to 98%. Run it with [`12_run_sta_ab.sh`](12_run_sta_ab.sh). |
| **MEASURED** | **Where MEXT loses.** Every workload tested is slower than pure DRAM; three catastrophically — GAPBS full-graph sweep 2.89x, zipf uniform-random ~331x, sequential bandwidth-bound. |
| **REPRODUCIBLE** | **The v1.1.0 driver defect** — now **5 occurrences across 3 workloads**, identical fault chain (`mext_watch.c:311` UBSAN → `chrdev_store` Oops), unkillable task, BMC power cycle to recover. |
| **SUPERSEDED** | ~~"The predictor barely engages"~~ — 8,176 predictions, 0.020%, `ai_training 0/0`. Real as measured, but taken on an **artificial stride-1 sweep**, and that run was itself truncated by the defect. On an STA pattern the same engine issues **14,275,591** predictions (1,746x) at **62.6%**, training path **83.2%**. The conclusion was an artifact of the test. Evidence archived in `~/mext_results/withdrawn/`. **Do not re-quote it.** |
| **WITHDRAWN** | "91% at half the DRAM" (n=1, did not reproduce; the CDR model with timely coverage set to **zero** — i.e. assuming the predictor did nothing — reproduces it to 0.06%), "82% from flash" (measured 31.4%), "1.8x perf-per-dollar", "the AI engine learns". **The "Quick start" section below still prints 405 s / 445 s / 91% — that is the withdrawn run, retained for method only, not a target.** |

**Before you run anything:** run `./01_preflight.sh <arm>` after every reboot — the runners
refuse to start otherwise. Budget **~15 min per arm** for the `10_set_mode.sh` reboot, not
the 30–45 s of workload runtime. And run `sudo -v` first: `aimlstat` needs root, and
without it every counter reads `0`, which is indistinguishable from an idle predictor.

> **v1.1.0 has a critical defect** that took our node down and needed a BMC power cycle.
> See [MEXT_DRIVER_DEFECT_20260807.md](MEXT_DRIVER_DEFECT_20260807.md). Read
> [RESULTS_LOG.md](RESULTS_LOG.md) §7.10 before quoting any number from here.
> Recovery is `python remote/bmc.py cycle` — but a full 755 GB boot takes **13–18 minutes**
> and answers ping before sshd listens, so do not power-cycle a box that is merely booting.

## The model

Two numbers from the customer's own application predict the penalty — no benchmark needed:

```
CDR     = f × 4096 / B                        f = cold-page faults/s, B = NVMe GB/s
penalty = 1 + f × (1 − TC) × L / threads      TC = timely coverage, L ≈ 128 µs
```

Valid while `CDR < ~0.5`. With **TC = 0** (assume the predictor does nothing) this
reproduces our own headline 445.3 s to **0.06%** — which is why the 91% is withdrawn.
It is falsifiable: TC = 0.9 predicts 409 s, which we did *not* measure.
Regression-tested in `tests/test_cdr_model.sh`.

---

## Files

### Qualify a customer workload (this is the main deliverable)

| File | Purpose | Install needed? |
|---|---|---|
| `qualify/20_gate1_hotcold.sh` | **Gate 1** — hot/cold shape via idle page tracking. Fails GAPBS-shaped workloads in 10 min | **No** |
| `qualify/21_gate2_cdr.sh` | **Gate 2** — Cold Demand Ratio + a written penalty prediction, using cgroup `memory.high` | **No** |
| `mext_probe.sh` | After install: read MEXT's own predictor counters (`aimlstat`) around a run | yes |
| `11_ladder.sh` | The predictability ladder — the experiment that tells you whether the AI works at all | yes |
| `cold_order.c` | Workload with a selectable cold-access ORDER (seq/stride/loop/chase/rand) | — |

The two gates run on the customer's unmodified binary with **MEXT not installed**, so you
can reach a NO before touching their kernel. They also produce a numeric prediction you
check afterwards — that is what makes this a method rather than a demo.

### Lab A/B campaign

| File | Purpose |
|---|---|
| `00_setup_gapbs.sh` | One-time: install build deps + compile GAPBS |
| `01_preflight.sh` | **Run after every reboot.** Verifies swap/THP/SecureBoot/NVMe/isolcpus/mextd and asserts the box matches the arm you are about to run |
| `10_set_mode.sh` | **Switch memory mode.** Dry-runs the memmap, decodes it to GiB, bounds-checks, confirms, applies, reboots |
| `07_run_compute.sh` | The headline workload — compute-bound hot/cold. **The one MEXT wins** |
| `08_run_oom_control.sh` | The control that must fail: reduced DRAM, MEXT off. An OOM-kill is success |
| `09_sweep_sensitivity.sh` | Sweep `cold_pct` / `flops` / `hot_gb` to find where MEXT stops helping |
| `03_compare.sh` | Schema-aware summary of every result CSV |
| `09_report.sh` | One Markdown report pairing arms, computing ratios, flagging missing controls |

### The other three workloads (they show where MEXT loses)

| File | Purpose |
|---|---|
| `04_run_arm.sh` + `01b_calibrate_degree.sh` | GAPBS graph kernels (all-hot full sweep) |
| `05_run_zipf.sh` + `zipf_mem.c` | Skewed random access, no compute |
| `06_run_seq.sh` + `seq_mem.c` | Sequential sweep, bandwidth-bound |
| `02_run_ab_test.sh` | Core GAPBS runner (called by 04; not run directly) |

### Support

| File | Purpose |
|---|---|
| `_lib.sh` | Shared mode detection, arm guard, proof/manifest capture. Sourced by every runner |
| `remote/` | Drive a full campaign on a lab box over SSH — see [remote/README.md](remote/README.md) |
| `tests/test_guard.sh` | Self-test for the arm guard — run it if you change `_lib.sh` |
| `tests/test_report.sh` | Self-test for `03_compare.sh` and `09_report.sh` |
| `tests/test_campaign_state.sh` | Self-test for the remote driver's resume logic |
| `tests/test_cdr_model.sh` | Validates the CDR/penalty model against our own measured runs |
| `RESULTS_LOG.md` | Full data log, including the errata |

### Running on a remote box

The whole campaign can be driven over SSH. It survives the reboots it causes —
state lives on the remote box, so an interrupted run resumes rather than restarts:

```bash
./remote/push_harness.sh --host 10.1.2.3 --user amd --key ~/.ssh/id_ed25519
./remote/run_campaign.sh --host 10.1.2.3 --user amd --dry-run
./remote/run_campaign.sh --host 10.1.2.3 --user amd
```

Needs passwordless sudo and **confirmed out-of-band console access** — a bad
`memmap=` can stop the box booting. See [remote/README.md](remote/README.md).

The four workloads map to the deck's "Workload Journey" slide:
GAPBS (all-hot) → Zipf (random cold) → Sequential (bandwidth-bound) → **Compute-bound (MEXT's real case)**.

---

## Prerequisites

- MEXT installed and working (`/opt/mext/bin/mext_status.sh` runs).
- A C compiler + GAPBS deps: installed by `00_setup_gapbs.sh`.
- **Recovery access (BMC / serial / Azure serial console) before any `memmap=` reboot.**
  A bad DRAM cap can prevent boot. `10_set_mode.sh` reminds you, but it cannot get you
  back in.
- **tmux.** The runners now *refuse* to start outside tmux — a dropped SSH session kills
  a multi-minute run and costs you a whole reboot cycle to redo the arm.
  ```bash
  tmux new -s mext        # start ; Ctrl+b then d to detach ; tmux attach -t mext
  ```
  Override only if you know what you are doing: `MEXT_ALLOW_NO_TMUX=1`.

Set `NATIVE_DRAM_GB` if this box is not the 755 GB lab unit — the guard uses it to tell a
capped arm from an uncapped one:
```bash
export NATIVE_DRAM_GB=1024
```

---

## The memory modes

Every A/B test compares the **same workload** across modes. Only memory composition changes.

| Mode | Command | Result |
|---|---|---|
| **Baseline** (all DRAM, MEXT off) | `./10_set_mode.sh baseline` | ~755 GB DRAM, MEXT off — the native reference |
| **MEXT 50/50** (half DRAM + MEXT) | `./10_set_mode.sh mext5050` | ~383 GB DRAM + ~389 GB MEXT — same total, half the DRAM |
| **Half-DRAM, no MEXT** (the control) | `./10_set_mode.sh halfdram-nomext` | ~383 GB DRAM, MEXT off — must fail |
| Memory-doubling (capacity story) | `./10_set_mode.sh double` | ~755 GB DRAM + ~761 GB MEXT ≈ 1.5 TB |

`10_set_mode.sh` always dry-runs `limit_memory.sh` first and prints the proposed `memmap`
with the hex operand **decoded to GiB**, then makes you type the mode name before it
touches anything. Nothing is applied until you confirm.

After the reboot, always:
```bash
./01_preflight.sh mext5050     # or baseline — asserts the box matches the arm
```

> The runners **refuse to run** if the box is not genuinely in the requested arm. In
> particular a Memory-Doubling box can no longer be recorded as `mext5050`: without a
> `memmap=` DRAM cap the 520 GB region fits entirely in DRAM, the arm measures nothing,
> and it merely *looks* fast.

### Changing the ratio by hand

Two independent knobs; reboot applies both. Total memory = visible DRAM + MEXT Memory.

**Knob 1 — visible DRAM** (`/opt/mext/bin/limit_memory.sh`) — prefer `10_set_mode.sh`,
which wraps this with a dry-run and bounds checks:
```bash
sudo limit_memory.sh -g 378        # dry-run: show the proposed memmap
sudo limit_memory.sh -g 378 -u     # apply
sudo limit_memory.sh -p 50  -u     # or by percent
sudo limit_memory.sh -r     -u     # remove cap
```

**Knob 2 — MEXT Memory size** (`/etc/opt/mext/mextd.conf`, then reboot):
```
mextMemory=100%     # 1x visible DRAM   (also accepts: 2x, 200%, 1024G, 1T)
mextMemory=300%     # 3x visible DRAM
```

| Target | DRAM knob | mextMemory | MEXT share |
|---|---|---|---|
| 50 / 50 (value) | `-g 378` | `100%` | 50% |
| 25 / 75 (aggressive) | `-g 189` | `300%` | 75% |
| Memory doubling (capacity) | `-r` (full) | `100%` | 50% |

> `mextMemory` is relative to **visible DRAM** (`100%` = 1× DRAM), so a true 50/50 uses
> `mextMemory=100%`, which is 50% of *total* system memory. Contact MEXT support before
> hand-editing `mextd.conf`. Licensing is a function of visible DRAM at boot — confirm
> with MEXT which direction that moves when you reduce DRAM.

---

## Quick start — the CURRENT headline benchmark (STA)

This is the A/B to run. Same job, same total usable memory, only the DRAM/flash split
changes. Budget ~40 min — each arm costs a 13–18 minute reboot.

```bash
tmux new -s mext                      # ALWAYS. Runners refuse outside tmux.
cd ~/mext/mext-fae-harness

# --- Arm 1: baseline (full DRAM, MEXT off) ---
./10_set_mode.sh baseline             # skip if already in baseline
./01_preflight.sh baseline
./12_run_sta_ab.sh baseline 3         # run #1 discarded as warm-up

# --- Arm 2: MEXT 50/50 ---
./10_set_mode.sh mext5050             # confirms, then reboots
# after boot (13-18 min):
uname -r                              # MUST still be 6.8.0-136-generic
./01_preflight.sh mext5050
sudo -v                               # or aimlstat counters are unreadable
./12_run_sta_ab.sh mext5050 3

# --- Arm 3: the capacity control that must FAIL ---
./10_set_mode.sh halfdram-nomext
./08_run_oom_control.sh compute       # OOM-kill == success, exit 0

./03_compare.sh
./10_set_mode.sh baseline             # leave the box as you found it
```

Expected: baseline ~29 s, MEXT 50/50 ~42 s (**~70% of baseline**, 1.44x runtime), and the
520 GB job at 384 GB with no MEXT is OOM-killed. `12_run_sta_ab.sh` refuses below 500
corners — at 4 corners the same hardware measures 0.4%, because you are timing the
one-time fault-in and not the tool.

**Run arm 3.** A performance claim for one workload paired with an OOM proof borrowed from
a *different* workload collapses the moment anyone asks "is that the same job?"

---

## Legacy quick start — `compute_mem` A/B (result WITHDRAWN, method retained)

> **The 91% below is withdrawn** (n=1, did not reproduce; a null-predictor model reproduces
> it to 0.06%). Kept because the arm/guard/control *method* is still correct and the OOM
> control in arm 3 is still valid. **Do not quote 405 s / 445 s / 91%.**

```bash
tmux new -s mext
cd ~/mext/mext-fae-harness
./00_setup_gapbs.sh                  # one-time (also gives you gcc/make)

# --- Arm 1: baseline (all DRAM, MEXT off) ---
./10_set_mode.sh baseline            # confirms, then reboots
# after boot:
./01_preflight.sh baseline
./07_run_compute.sh baseline 3       # 3 runs, run #1 discarded

# --- Arm 2: MEXT 50/50 ---
./10_set_mode.sh mext5050
# after boot:
./01_preflight.sh mext5050
./07_run_compute.sh mext5050 3

# --- Arm 3: the control that must fail ---
./10_set_mode.sh halfdram-nomext
# after boot:
./08_run_oom_control.sh compute      # OOM-kill == success, exit 0

# --- Results ---
./03_compare.sh
./09_report.sh > ~/mext_report.md
```

What this run produced: baseline ~405 s, MEXT 50/50 ~445 s (~91% of baseline), and the
same job at 383 GB with no MEXT is OOM-killed. **The 91% is WITHDRAWN — n=1, did not
reproduce, and a model assuming the predictor contributes nothing reproduces it to 0.06%.
Do not quote it.** The OOM result on the last line still stands and is the capacity proof.

**Run arm 3.** Skipping it is the single most damaging gap in this evaluation: a parity
claim for one workload paired with an OOM proof borrowed from a *different* workload
collapses the moment anyone asks "is that the same job?"

### compute_mem knobs (env vars for `07_run_compute.sh`)

| Var | Default | Meaning |
|---|---|---|
| `C_GB` | 520 | total region size (GB) — must exceed 50/50 DRAM to force flash use |
| `HOT_GB` | 96 | hot working set (must fit in reduced DRAM). 96/520 = **18.5% of pages hot** |
| `COLD_PCT` | 1.0 | **% of *accesses* hitting the cold region.** A chosen value, not a measured one — see below |
| `ACC_M` | 2000 | accesses in millions (run length) |
| `FLOPS` | 4000 | compute per access (higher = more compute-bound = MEXT tracks closer) |
| `THREADS` | 64 | OpenMP threads |

> **Two different metrics — do not conflate them.** `HOT_GB` sets the fraction of *pages*
> that are hot (18.5% at defaults, inside the whitepaper's 15–30% band). `COLD_PCT` sets
> the fraction of *accesses* that reach cold pages (1% at defaults). The whitepaper's
> "15–30% hot" is a **page** figure and says nothing about access distribution. The 99:1
> access skew is **our assumption and the largest unvalidated parameter in the study.**
> Disclose it whenever you show any ratio from this workload. (The 91% itself is
> withdrawn — see the table at the top.)

---

## Find the crossover, don't just report the win

A single favourable configuration invites the obvious question — *"did you pick the
benchmark that worked?"* The answer is a sweep:

```bash
# In each arm (needs a reboot between them):
./09_sweep_sensitivity.sh baseline cold_pct 0.5 1 2 5 10 25
./09_sweep_sensitivity.sh mext5050 cold_pct 0.5 1 2 5 10 25
./09_report.sh
```

The `cold_pct` value where MEXT falls below ~80% of baseline is the honest boundary of
MEXT's applicability. Put **that** on the slide — not a single ratio. Sweeping `flops` shows
how compute-bound a job must be before tiering hides behind arithmetic.

---

## The other three workloads (where MEXT does NOT help)

```bash
# GAPBS PageRank (all-hot full sweep) — MEXT ~3x slower
./01b_calibrate_degree.sh 30 24 28 32        # pick k for your target footprint
export GRAPH_SCALE=30 GRAPH_DEGREE=32        # ~536 GB
./04_run_arm.sh baseline 3                   # (in baseline mode)
./04_run_arm.sh mext5050 3                   # (in 50/50 mode)

# Zipf skewed random (no compute) — MEXT far slower (unpredictable cold)
ACC_M=1500 ./05_run_zipf.sh baseline 3
ACC_M=1500 ./05_run_zipf.sh mext5050 3

# Sequential sweep (bandwidth-bound) — tiering can't beat DRAM bandwidth
./06_run_seq.sh baseline 3
./06_run_seq.sh mext5050 3
```

---

## Methodology

Follows MEXT's own Testing Guide:

1. **Change one variable only** — memory composition. Same workload, same total memory.
   (Note the arms are not *exactly* equal: baseline 755 GB vs 50/50 772 GB, a 2.3%
   advantage to the MEXT arm. Small, but state it rather than claim "identical".)
2. **Run ≥ 3 times, discard run #1** (warm-up) to remove cold-cache noise.
3. **Guarded execution** — every runner detects the actual memory mode and refuses to run
   if it doesn't match the requested arm, then saves a proof file (`free -g` +
   `mext_status` + `/proc/cmdline` + swap + THP) and a JSON manifest alongside every result.
4. **Failures are recorded, not fatal.** A run that OOMs writes a `FAILED` row plus the
   dmesg excerpt instead of aborting the script — for the control arm, the kill *is* the
   result.

Results land in `~/mext_results/`: timestamped CSVs, `*_proof_*.txt`, `*_manifest_*.json`,
and an `INDEX.csv` tying them together.

### Interpreting run-to-run deltas

The MEXT compute arm went 454.0 → 446.4 → 444.2 s. That is **2.2% total, 0.5% between the
kept runs** — against an **8.2%** run-to-run spread observed on the GAPBS 50/50 arm
(783.4 vs 719.1 s) on this same box. Treat it as warm-up settling. Calling it evidence
that the predictive engine "learns" needs a measured prefetch hit-rate, which we do not have.

---

## Notes and known limits

- `GRAPH_SCALE=31` overflows GAPBS's 32-bit NodeID — grow memory with **degree**
  (`GRAPH_DEGREE`) at fixed `GRAPH_SCALE=30` instead.
- **Flash residency was never measured.** With 383 GB DRAM behind a 520 GB region, at most
  520−383 = **137 GB (~26% of the dataset)** can be flash-resident — not the 82% an
  earlier version of RESULTS_LOG claimed. See the erratum there.
- **Cold-page coverage is thin.** 20.0 M cold accesses over 111 M cold pages is 0.18
  accesses per page, so ~83% of cold pages are never touched in the measured loop. The 9%
  delta is dominated by one-time offload plus demand faults, not sustained tiering traffic.
- LSF integration was descoped; MEXT is transparent to schedulers (it presents expanded
  memory to the OS, which LSF reads normally — no MEXT-specific config).
- No post-run SMART delta was captured, so NVMe endurance under sustained MEXT writes is
  an open question — expect a customer to ask.
- Gold-standard follow-up: reproduce with a real signoff/STA tool for a customer-grade number.
