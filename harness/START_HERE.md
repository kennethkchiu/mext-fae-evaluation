# START HERE — MEXT FAE lab box

**Read this before you run anything.** If you are a Claude Code session driving this box,
read it fully before your first command.

Host `labhost` — AMD EPYC 9655P, ~755 GB DRAM, KIOXIA 7.68 TB NVMe, Ubuntu 24.04,
kernel **pinned to 6.8.0-136**.

This box answers one question: **will MEXT help this customer's workload?** It is not a
demo box. Most of what is on it exists to stop you reaching a confident wrong answer —
which has already happened twice in this study, and both times the cause was the *test*,
not MEXT.

---

## 1. What state is the box in, and what to check first

Right now: **clean baseline** — full 755 GB DRAM, no DRAM cap, MEXT off.

```bash
free -g | head -2            # expect total ~755
cat /proc/cmdline            # expect NO memmap=
systemctl is-active mextd    # expect: inactive
uname -r                     # expect: 6.8.0-136-generic
```

If any of those disagree, someone left the box mid-experiment. Put it back before
measuring anything: `./10_set_mode.sh baseline`.

> **The kernel pin is load-bearing.** `mext.ko` is built per-kernel. If a pending upgrade
> reboots you onto a newer kernel, MEXT silently fails to load and every "MEXT" arm you
> then run is really a baseline arm. Check `uname -r` after *every* reboot.

---

## 2. What MEXT is, and the honest answer so far

MEXT tiers memory across DRAM and flash, with an AI predictor that stages pages into DRAM
before they fault. You buy less DRAM and give up some performance.

| Status | Finding |
|---|---|
| **PROVEN** | **Capacity.** A 520 GB job on 384 GB DRAM had `malloc()` **refused** without MEXT and completed with it. Binary outcome — no ratio, no vendor counter, no noise floor. MEXT's strongest claim. |
| **MEASURED** | **94% of pure-DRAM performance on a PrimeTime-shaped job** (12 000 corners, 120 s) at half the DRAM. Currently the best measured EDA case. |
| **MEASURED** | **84% on a PrimeSim-shaped job** (150 000 timesteps, 587 s). Both numbers rise with job length — see the curve below. |
| **WITHDRAWN** | PrimeSim "96.5–97.6%". Benchmark defect: 271.6 GB of waveform region was allocated and only 0.076 GB written, so it generated no fetch demand and MEXT evicted it free. Fixed 2026-08-10; see RESULTS_LOG 7.17–7.19. |
| **MEASURED** | **Workloads with no cold tier lose badly** — GAPBS full-graph sweep 2.89x slower, zipf uniform-random ~331x, sequential bandwidth-bound. |
| **REPRODUCIBLE** | **A v1.1.0 defect that kills the node.** 5 occurrences, 3 workloads. Only recovery is a BMC power cycle. |
| **SUPERSEDED** | "The predictor barely engages" (8,176 predictions, 0.020%, training 0/0). Measured on an artificial stride-1 sweep; that run was also truncated by the defect. See §3. |
| **WITHDRAWN** | "91% at half the DRAM" (n=1, did not reproduce; the CDR model with timely coverage set to **zero** reproduces it to 0.06%), "82% from flash" (measured 31.4%), "1.8x perf-per-dollar", "the AI engine learns". |

### The headline A/B — two EDA shapes, same total memory

Same job, same total usable memory. Only the DRAM/flash split changes.

| | ARM 1 — no MEXT | ARM 2 — MEXT 50/50 |
|---|---|---|
| Physical DRAM | 755 GB | 383 GB (`memmap` cap) |
| MEXT memory | none | 389 GB |
| **Total usable** | **755 GB** | **772 GB** |

| Workload | Job length | No MEXT | MEXT 50/50 | % of pure DRAM |
|---|---|---|---|---|
| **PrimeTime** STA (`12_run_sta_ab.sh`) | 12 000 corners | 119.91 s | 127.52 s | **94.0%** |
| **PrimeSim** transient (`13_run_primesim_ab.sh`) | 150 000 steps | 586.98 s | 696.98 s | **84.2%** |

**Job length dominates every number here.** The SAME PrimeSim workload on the SAME box:

| timesteps | no MEXT | MEXT | % of pure DRAM |
|---|---|---|---|
| 2 000 | 9.41 s | 78.94 s | 11.9% |
| 20 000 | 79.57 s | 175.66 s | 45.3% |
| 150 000 | 586.98 s | 696.98 s | **84.2%** |

MEXT pays a largely one-time cost to load the working set into the tier. Short job, that
cost dominates; long job, it amortises. **Neither curve has flattened** at the longest run
measured — quote a percentage WITH its job length or not at all.

MEXT claims 85–95% at 50% DRAM. PrimeTime lands inside that band. PrimeSim is below it at
the longest run measured and still climbing.

**Why the two differ.** PrimeTime loads a parasitic database once and re-reads a cone of it
per corner — the tier settles. PrimeSim keeps generating NEW waveform data that must be
written through the tier for the whole run, so it never stops paying. One synthetic, one
split, one machine — quote them with that clause or not at all.

**The result is not a lucky configuration.** Sweeping the active window with **both arms
re-run** at every point gives 92.6% / 97.1% / 94.7% at 5% / 15% / 30%, while absolute
runtime moves from 31 s to 278 s. See `~/mext_results/EDA_AB_RESULT_20260809.txt`.

> **Sweep both arms, always.** Reading the MEXT-arm times alone (33 / 80 / 294 s) looks
> like MEXT collapsing at a 30% active window. It is not — the baseline went to 278 s too.
> A one-armed sweep will make you report a cliff that does not exist.

---

## 3. Why these tests exist — read before running any of them

### The trap that produced a wrong published conclusion

MEXT's Installation Guide says the engine *"predicts **sequences** of future memory page
accesses."* Our early proxies picked cold pages **uniformly at random** or by **stride-1**.
Neither is a sequence. We measured the predictor's worst case and reported it as MEXT's
performance:

| | Artificial stride-1 sweep | STA-shaped workload |
|---|---|---|
| `predictions_sent` | 8,176 | **14,275,591** (1,746x) |
| offset hit rate | 25.4% | **62.6%** |
| `ai_training_correct / total` | 0 / 0 — never ran | **42,658 / 51,252 = 83.2%** |

Same engine, same box, same build. **If you benchmark MEXT with a synthetic that lacks
your customer's access structure, you will measure its worst case.** This is the most
valuable thing on this box.

### The three conditions — all must hold

1. The **hot working set fits** the reduced DRAM.
2. A **genuinely cold region** exists — resident but rarely touched.
3. The cold access has **structure** the predictor can learn.

STA satisfies all three → 70%. A full-graph sweep satisfies none → 2.89x **slower**.
Ten minutes of hot/cold profiling tells you which case you are in.

### What each workload is for

| Script | Workload | What it is FOR |
|---|---|---|
| `12_run_sta_ab.sh` | `sta_mem` | **The best case.** PrimeTime/Tempus STA — levelized graph re-walked per corner, cold tier = parasitics. **94% at 12 000 corners.** Start here. |
| `13_run_primesim_ab.sh` | `primesim_mem` | PrimeSim/HSPICE transient — Newton solve per timestep, migrating active window, continuous waveform writes. **84% at 150 000 steps.** Needs a LONG run: at 2 000 steps it reads 12%. |
| `08_run_oom_control.sh` | `compute_mem` | **The capacity proof.** Job is OOM-killed without MEXT, completes with it. An OOM kill is SUCCESS. |
| `07_run_compute.sh` | `compute_mem` | Compute-bound hot/cold. Sweep `FLOPS` to draw the performance-vs-compute curve. |
| `05_run_zipf.sh` | `zipf_mem` | **Negative control** — uniform-random cold access. Shows condition 3 failing (~331x). |
| `06_run_seq.sh` | `seq_mem` | **Negative control** — streaming. Bandwidth-bound, nothing to tier. |
| `11_ladder.sh` | `cold_order` | Predictor behaviour across access patterns. **Its stride-1 rung is the trap above.** |
| `00_setup_gapbs.sh` | GAPBS | **Negative control** — full-graph sweep, ~100% hot. Ran 2.89x slower. Already built. |

Show a customer a case MEXT *loses* as well as the one it wins. The negative controls are
what make the positive result credible.

---

## 4. Run length changes the answer more than the memory split

Identical configuration, only the corner count changed:

| Corners | Baseline | MEXT 50/50 | Ratio | What you are measuring |
|---|---|---|---|---|
| 4 | 0.05 s | 12.01 s | **0.4%** | the one-time load, not the tool |
| 3000 | 29.16 s | 41.89 s | **69.6%** | steady-state analysis |

MEXT faults ~26 GB back from flash when it first touches the database. That is paid
**once**. At 4 corners the analysis is 0.05 s, so the load is 99.6% of the measurement.

**Size any POC so analysis time is at least 10x the one-time load**, or measure and report
the two separately. A customer's own multi-hour job is a far better test than any
benchmark we can write. `12_run_sta_ab.sh` refuses to run below 500 corners for this
reason — override only with `MIN_CORNERS=0`, and label the result load-dominated.

---

## 5. Reproducing the A/B

**Budget ~40 minutes, not the 30 s of runtime.** Each arm costs a reboot, and a full
755 GB boot takes **13–18 minutes**.

```bash
tmux new -s mext                      # ALWAYS. Runners refuse to start outside tmux.
cd ~/mext/mext-fae-harness
```

**Arm 1 — no MEXT** (the box is already here):

```bash
./01_preflight.sh baseline
STEPS=20000 NEWTON=8 ./13_run_primesim_ab.sh baseline 3
./12_run_sta_ab.sh baseline 3
```

**Arm 2 — MEXT 50/50:**

```bash
./10_set_mode.sh mext5050             # confirms, then reboots — see the warning below
# wait 13-18 min, then reconnect:
uname -r                              # MUST still be 6.8.0-136-generic
./01_preflight.sh mext5050
sudo -v                               # refresh sudo, or aimlstat counters are unreadable
STEPS=20000 NEWTON=8 ./13_run_primesim_ab.sh mext5050 3
./12_run_sta_ab.sh mext5050 3
```

> **`sudo -v` expires.** A long arm can outlive the sudo timestamp, and the predictor
> counters then read `UNAVAILABLE` (which is correct — they are not zeros). If you need
> counters for a multi-hour arm, re-run `sudo -v` or capture `aimlstat` manually at the end.

**Compare, and return the box to baseline:**

```bash
./03_compare.sh
./10_set_mode.sh baseline
```

> **`10_set_mode.sh` hazard.** It calls `limit_memory.sh`, which prompts
> `Reboot now? [y/N]` **even with `-u`**, and `--no-reboot` does *not* suppress it. Over a
> non-interactive SSH channel it hangs forever. The grub edit completes **before** the
> prompt — so if it hangs, verify `/boot/grub/grub.cfg`, kill the process, and **do not
> re-run it**. Writing to `/proc/<pid>/fd/0` does not unblock it. `limit_memory.sh` also
> refuses to overwrite an existing cap: run `-r -u` first.

---

## 6. Testing your own customer's workload

Do not reshape a synthetic to fit the customer. Profile the customer, then pick.

1. **Measure their access shape first.** Two numbers from their own application predict
   the penalty with no benchmark at all:

   ```
   CDR = f x 4096 / B        f = cold-page faults/s, B = measured NVMe GB/s
   ```
   `< 0.1` proceed · `0.1–0.5` capacity only · `> 1.0` stop. Above ~0.5 the device
   saturates and the penalty is unbounded.

2. **Check the three conditions in §3.** If the tool sweeps its whole database every pass,
   there is no cold tier and MEXT costs overhead for nothing. Stop here.

3. **If they look like STA**, edit `sta_mem.c` to their shape — design size, cone
   fraction, corner count — and rebuild:
   ```bash
   gcc -O3 -march=native -fopenmp -o sta_mem sta_mem.c -lm
   ```

4. **Best of all, run their real job.** Every number on this box is a synthetic. The gap
   between our 70% and MEXT's 85–95% closes with a real tool on a real design, not with a
   better synthetic.

---

## 7. Hazards

### 7.1 The v1.1.0 driver defect will take the node down

Five occurrences across three workloads. Identical chain:

```
UBSAN: array-index-out-of-bounds ... mext_watch.c:311
Oops: 0002 ... RIP: chrdev_store+0x301 [mext]
```

Symptom: CPU time freezes while elapsed time climbs; tasks stick in `D`; `sudo reboot`
hangs. **Only recovery is a BMC power cycle**, from your workstation:

```bash
python remote/bmc.py cycle
```

Then wait **13–18 minutes**. The box answers ping several minutes before sshd listens —
**a refused port 22 is not a wedge until well past 20 minutes.** Do not power-cycle a box
that is merely still booting.

### 7.2 `aimlstat` needs root, and lies quietly without it

Without `sudo` every counter reads **0**, which is indistinguishable from "the predictor
did nothing." This nearly published a wrong conclusion. Run `sudo -v` before a measured
arm. `12_run_sta_ab.sh` records counters as `UNAVAILABLE` rather than `0` when it cannot
read them — trust that distinction.

### 7.3 The trace script turns the predictor off

`mext_ai_trace.sh:1006` calls `disable_ai_predictions()`. Run it anywhere near a timed run
and you have silently measured MEXT **with the predictor off** — a plausible wrong number,
which is more dangerous than an obvious zero.

### 7.4 Counter names

v1.1.0 runs the **Transcend** predictor. The `sibyl_*` counters are **always 0** — that is
not a finding. The live signals are `predictions_sent` and
`page_prediction_offset_found / not_found`.

### 7.5 Smaller traps

- **No passwordless sudo.** Bare `sudo` inside a detached tmux blocks forever. Scripts use
  `sudo -n`.
- **MEXT registers a swap device** `/dev/mextb` with `SwapTotal: 0`. It is not OS swap;
  filter `/dev/mext*` before failing a no-swap check.
- **The MEXT NVMe is `/dev/nvme2n1`**, not `nvme1n1`. `mextd.conf` selects it by WWN.
  `~/nvme1n1_day0_smart.txt` is a baseline of the *wrong* device — do not use it to argue
  about MEXT-induced wear.
- **`~/CSInstaller_Ubuntu_x86.deb` is not ours.** Another team's installer. Leave it.

---

## 8. When you are finished

Leave the box as you found it:

```bash
./10_set_mode.sh baseline    # reboots; wait 13-18 min
free -g | head -2            # ~755
cat /proc/cmdline            # no memmap=
systemctl is-active mextd    # inactive
```

Append what you ran to `RESULTS_LOG.md`. If you hit the driver defect again, add it to
`MEXT_DRIVER_DEFECT_20260807.md` — the occurrence count is the argument.

---

## 9. Where the evidence lives

| Path | What |
|---|---|
| `RESULTS_LOG.md` | Full campaign log. **§7.10 is the current A/B**; §7.8–7.9 are superseded. |
| `MEXT_DRIVER_DEFECT_20260807.md` | Defect writeup for the vendor. |
| `~/mext_results/` | All run output — CSVs, proof captures, manifests, dmesg. |
| `~/mext_results/withdrawn/` | **Retracted runs**, each with a `WHY_WITHDRAWN.txt`. Kept as evidence; do not quote. |
| `~/mext/mext-v1.1.0-.../` | Installer tree + Installation Guide PDF. Also kept as `.tgz` for copying to another box. |

Two predictor number sets exist for STA. The A/B figures above (14,275,591 / 62.6%) are
from the final 410 GB, 3000-corner run. Earlier files may show 45,168,330 / 92.1% from a
520 GB, 8-corner configuration that did not complete — **do not quote those.**

Every runner writes a proof file capturing `free -g`, `/proc/cmdline`, `mext_status`, swap
and THP at run time. If a number has no proof file, it is not evidence.
