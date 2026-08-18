# Running a campaign on a remote lab box

Drives a full MEXT A/B campaign over SSH. Two scripts:

| Script | When |
|---|---|
| `push_harness.sh` | Once per box. Copies the harness, fixes CRLF, runs self-tests, checks prerequisites. |
| `run_campaign.sh` | Runs the campaign. Resumable — safe to interrupt and re-run. |

## The hard part: reboots

A complete campaign is three arms, each needing a different memory mode, and
**every mode change needs a reboot**. So the driver cannot be one SSH session —
the connection dies partway through by design.

`run_campaign.sh` handles this with a state file **on the remote box**. After
each reboot it reconnects, reads the state, and continues from the next step.
Re-running after any interruption (dropped Wi-Fi, closed laptop, killed
terminal) resumes rather than restarts. Workloads run in a detached `tmux`
session on the box, so losing your connection mid-benchmark costs nothing.

## Prerequisites

- **SSH access** — key auth strongly preferred.
- **Passwordless sudo.** The campaign reboots unattended; an interactive sudo
  prompt with nobody watching blocks forever. Verify: `ssh user@host sudo -n true`
- **Out-of-band recovery access (BMC / iDRAC / iLO / Azure serial console)
  confirmed working *before* you start.** A bad `memmap=` can leave the box
  unable to boot. No script can recover a box that will not POST — this is the
  one risk that cannot be engineered away.
- MEXT installed (`/opt/mext/bin/mext_status.sh`, `limit_memory.sh`).
- `gcc make tmux numactl` on the box.
- The box is **idle** — another tenant invalidates every measurement.

## Usage

```bash
# 1. Install (once per box)
./remote/push_harness.sh --host 10.1.2.3 --user amd --key ~/.ssh/id_ed25519

# 2. Review the plan — changes nothing
./remote/run_campaign.sh --host 10.1.2.3 --user amd --dry-run

# 3. Run it (prompts before each reboot)
./remote/run_campaign.sh --host 10.1.2.3 --user amd

# Check progress / resume after an interruption — same command
./remote/run_campaign.sh --host 10.1.2.3 --user amd --status
./remote/run_campaign.sh --host 10.1.2.3 --user amd
```

Useful options: `--runs N` (default 3), `--arms baseline,mext5050`,
`--workload compute|gapbs|zipf|seq`, `--native-dram N`, `--pull DIR`,
`--reset` (start over), `--yes` (skip reboot prompts — see the boot-risk note).

## What runs unattended vs. what asks

| | |
|---|---|
| **Unattended** | preflight, workloads, comparison, report, artifact pull |
| **Asks first** | every reboot and every `memmap`/DRAM change |

`--yes` removes the prompts. Only use it on a box whose recovery path you have
already tested.

## Timing

Roughly `arms × (runs × 8 min + 12 min)`. The default three-arm campaign with
3 runs is **~2 hours**, mostly boot and workload time. Two of the three arms are
~7 min per run; the control usually OOMs in ~4 min.

## Afterwards

Artifacts land in `./campaign_<host>/`: CSVs, `*_proof_*.txt`,
`*_manifest_*.json`, `INDEX.csv`, `compare.txt`, `report.md`.

1. Read `report.md` — **check the Controls section does not say MISSING.**
2. Update `../RESULTS_LOG.md` with the new numbers.
3. Rebuild the deck: `python build_mext_deck.py && python build/check_deck.py`

Leave the box in a sane state when you're done:

```bash
./remote/run_campaign.sh --host 10.1.2.3 --user amd --arms baseline --yes
```

## If something goes wrong

| Symptom | Cause |
|---|---|
| `cannot SSH` | Wrong IP/user/key, or sshd down. Test `ssh user@host` by hand first. |
| `passwordless sudo is required` | Add a sudoers entry, or run the campaign attended. |
| `did not come back within 900s` | Bad memmap, slow POST — **or a MEXT driver fault wedging shutdown.** See below. |
| `PREFLIGHT FAILED` | Swap re-enabled, THP flipped, wrong mode. Fix, then re-run — it resumes. |
| `control did NOT fail` | The region fits in reduced DRAM. Raise `C_GB`; the OOM claim is unproven. |
| `bad interpreter: ...^M` | CRLF line endings. Re-run `push_harness.sh`, which strips them. |

## When the host will not reboot (BMC recovery)

**This happens.** A MEXT driver fault can wedge tasks in `D` state inside the
kernel; `sudo reboot` then hangs in `systemd-shutdown` forever waiting on tasks
SIGKILL cannot touch, and the node goes unreachable. Observed on 2026-08-07 —
see [MEXT_DRIVER_DEFECT_20260807.md](../MEXT_DRIVER_DEFECT_20260807.md).

Recover with an out-of-band power cycle:

```bash
python remote/bmc.py status     # PowerState / health
python remote/bmc.py cycle      # ForceOff, wait for Off, then On
python remote/mextssh.py probe  # poll until SSH returns
```

`cycle` uses `ForceOff` deliberately — a graceful restart will not land on a
host that is already wedged in the kernel. Credentials come from `.mextenv`
(`BMC_HOST` / `BMC_USER` / `BMC_PASS`).

A 755 GB node takes several minutes to POST; allow ~4 minutes before worrying.
Note that `obmc-console-client` was unavailable on this BMC
(`Can't connect to console server`), so Redfish power control was the only
working out-of-band path — don't count on the serial console.

## Password authentication

`run_campaign.sh` uses OpenSSH and needs key auth. If the box only has password
auth (and `sshpass` isn't available), use the paramiko helper instead:

```bash
python remote/mextssh.py push          # copy harness, strip CRLF, self-test
python remote/mextssh.py run  '<cmd>'
python remote/mextssh.py sudo '<cmd>'
python remote/mextssh.py pull <dir>    # fetch ~/mext_results
```

It reads `.mextenv` so the password never appears in a command line, a process
listing, or a session transcript.
