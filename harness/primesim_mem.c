/*
 * primesim_mem.c — a SPICE transient-simulation shaped workload for MEXT A/B.
 *
 * COMPANION TO sta_mem.c, NOT A REPLACEMENT.
 *
 *   sta_mem      models PrimeTime / Tempus : levelized graph traversal, the same
 *                graph re-walked once per corner, cold tier = parasitics.
 *   primesim_mem models PrimeSim / HSPICE  : an iterative matrix solve advanced
 *                over millions of timesteps, cold tier = waveform history and
 *                quiescent subcircuits.
 *
 * These are genuinely different memory shapes and they stress MEXT differently.
 * An FAE should run whichever matches the customer's tool, not assume one
 * generalises to the other.
 *
 * WHAT A TRANSIENT CIRCUIT SIMULATION ACTUALLY DOES
 *
 *   1. LOAD a device-model database — per-instance parameters for every
 *      transistor/element in the netlist. Large, and read whenever the owning
 *      subcircuit is being evaluated.
 *   2. For each TIMESTEP: evaluate device models for ACTIVE devices, stamp their
 *      contributions into a sparse matrix, solve, and check convergence
 *      (Newton-Raphson — several iterations per step).
 *   3. ACCUMULATE waveform output. This grows monotonically for the whole run
 *      and is essentially write-once/read-rarely. On a long transient it is
 *      often the single largest allocation in the process.
 *   4. LATENCY / partitioning: at any instant most of a big mixed-signal design
 *      is quiescent. Real simulators exploit this (PrimeSim's partitioning,
 *      HSPICE's bypass). Activity moves through the design as signals propagate.
 *
 * WHY THIS SHAPE IS A FAIR TEST FOR MEXT
 *
 *   The cold tier here is NOT arbitrary — it is two things a real simulator
 *   genuinely leaves cold:
 *     - waveform history: written once as the run advances, then almost never
 *       re-read until post-processing. Perfectly sequential.
 *     - quiescent subcircuit state: resident, but only touched when that block
 *       becomes active.
 *   Both have STRUCTURE. Waveform writes are sequential; activity migrates
 *   between neighbouring blocks rather than jumping uniformly at random. That
 *   matters because MEXT's engine predicts SEQUENCES — feeding it a uniformly
 *   random cold stream measures its worst case and tells you nothing (see
 *   RESULTS_LOG.md and the withdrawn stride-1 result).
 *
 *   The active window sweeping through the design is deliberately the harder,
 *   more honest case: unlike STA's fixed critical cone, the hot set MOVES, so
 *   MEXT must keep re-tiering rather than settle once.
 *
 * Memory layout mirrors a real transient run:
 *   DEVICES   : per-device model params + operating point   (hot when active)
 *   MATRIX    : sparse solve state, re-touched every iteration (always hot)
 *   WAVEFORM  : output history, append-only                 (cold, sequential)
 *   SUBCKT    : per-block quiescent state                   (cold until active)
 *
 * Build:  gcc -O3 -march=native -fopenmp -o primesim_mem primesim_mem.c -lm
 * Usage:  ./primesim_mem <total_GB> <devices_M> <timesteps> [threads] [active_frac] [newton]
 *   e.g.  ./primesim_mem 410 40 3000 64 0.15 4
 *         410 GB, 40 M devices, 3000 timesteps, 64 threads,
 *         15% of the design active at a time, 4 Newton iterations per step.
 *
 * Reports wall time, timesteps/s, device evaluations/s and the cold-touch rate
 * needed to compute CDR. FAE-lab tooling: a proxy for PrimeSim, not a substitute.
 * The gold standard remains a real tool on a real design.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <math.h>
#include <time.h>
#include <omp.h>

#define PAGE 4096UL
#define TERMS 4                 /* terminals per device (drain/gate/source/bulk) */

/* Waveform bytes emitted per ACTIVE device per timestep. A real transient dumps
   a sample per probed node per step; this is the knob that makes the waveform
   region genuinely written rather than merely allocated. 64 B/device/step at
   the default 6 M active devices gives ~384 MB/step, which fills a 271 GB
   waveform region in ~700 steps and then wraps — i.e. the region is really in
   use, and is re-read by the post-processing pass at the end. */
#define WAVE_BYTES_PER_DEV 64UL

/* Per-device state: model parameters plus the current operating point.
   Hot while the owning block is active, cold otherwise. */
typedef struct {
    float vth, beta, cap, leak;      /* model parameters */
    float v[TERMS];                  /* terminal voltages — the operating point */
    uint32_t node[TERMS];            /* matrix rows this device stamps into */
    uint32_t block;                  /* which subcircuit owns it */
} device_t;

static inline uint64_t xnext(uint64_t *s){
    uint64_t x=s[0]; const uint64_t y=s[1];
    s[0]=y; x^=x<<23; s[1]=x^y^(x>>17)^(y>>26); return s[1]+y;
}

int main(int argc, char **argv){
    if (argc < 4){
        fprintf(stderr,
          "usage: %s <total_GB> <devices_M> <timesteps> [threads] [active_frac] [newton]\n"
          "  total_GB    : whole simulation footprint (devices + waveform + subckt)\n"
          "  devices_M   : circuit devices in millions\n"
          "  timesteps   : transient timesteps to advance\n"
          "  active_frac : fraction of the design switching at any instant (default 0.15)\n"
          "  newton      : Newton-Raphson iterations per timestep (default 4)\n",
          argv[0]);
        return 2;
    }
    double   total_gb  = atof(argv[1]);
    uint64_t ndev      = (uint64_t)(atof(argv[2]) * 1e6);
    int      nsteps    = atoi(argv[3]);
    int      threads   = (argc > 4) ? atoi(argv[4]) : omp_get_max_threads();
    double   act_frac  = (argc > 5) ? atof(argv[5]) : 0.15;
    int      newton    = (argc > 6) ? atoi(argv[6]) : 4;

    if (nsteps < 1 || newton < 1) { fprintf(stderr, "timesteps and newton must be >= 1\n"); return 2; }

    uint64_t total_bytes = (uint64_t)(total_gb * (1UL<<30));
    uint64_t dev_bytes   = ndev * sizeof(device_t);
    if (dev_bytes >= total_bytes) {
        fprintf(stderr, "devices (%.1f GB) exceed the total footprint (%.1f GB)\n",
                dev_bytes/1073741824.0, total_gb);
        return 2;
    }

    /* Matrix solve state: small relative to the DB, touched every iteration.
       This is the permanently-hot core that MUST stay in DRAM. */
    uint64_t nnodes_m   = ndev / 2 + 1;                  /* circuit nodes */
    uint64_t mat_bytes  = nnodes_m * 2 * sizeof(float);  /* rhs + solution */
    if (mat_bytes + dev_bytes >= total_bytes) {
        fprintf(stderr, "devices + matrix exceed the footprint\n"); return 2;
    }

    /* Split what is left between waveform history and quiescent subcircuit
       state — the two genuinely cold regions. Waveform dominates on a long
       transient, which is what makes these runs so memory-hungry. */
    uint64_t rest       = total_bytes - dev_bytes - mat_bytes;
    uint64_t wave_bytes = rest * 2 / 3;
    uint64_t sub_bytes  = rest - wave_bytes;

    uint64_t nblocks    = 4096;                          /* subcircuit partitions */
    uint64_t sub_stride = (sub_bytes / nblocks / PAGE) * PAGE;
    if (sub_stride == 0) sub_stride = PAGE;

    uint64_t wave_pages = wave_bytes / PAGE;
    if (wave_pages == 0) { fprintf(stderr, "footprint too small for waveform\n"); return 2; }

    uint64_t act_dev = (uint64_t)(ndev * act_frac);
    if (act_dev == 0) act_dev = 1;

    fprintf(stderr,
        "PrimeSim transient: %.1f GB total | %.1f M devices (%.1f GB) | "
        "matrix %.2f GB | waveform %.1f GB | subckt %.1f GB (%lu blocks)\n"
        "timesteps=%d newton=%d threads=%d active window=%.0f%% of design\n",
        total_gb, ndev/1e6, dev_bytes/1073741824.0, mat_bytes/1073741824.0,
        wave_bytes/1073741824.0, sub_bytes/1073741824.0, nblocks,
        nsteps, newton, threads, act_frac*100);

    device_t *dev  = (device_t*)malloc(dev_bytes);
    float    *mrhs = (float*)malloc(mat_bytes);
    char     *wave = (char*)malloc(wave_bytes);
    char     *sub  = (char*)malloc(sub_bytes);
    if (!dev || !mrhs || !wave || !sub) { perror("malloc"); return 1; }

    /* ---- build the circuit --------------------------------------------- */
    /* Devices are grouped into blocks, and a device's matrix nodes are drawn
       from a bounded window — real netlists are locally connected, not
       uniformly random, and that locality is what a page predictor can use. */
    fprintf(stderr, "Building circuit...\n");
    const uint32_t WINDOW = 2048;
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t i = 0; i < ndev; i++) {
        uint64_t seed[2] = { 0x9e3779b97f4a7c15UL ^ i, 0xbf58476d1ce4e5b9UL + i };
        dev[i].vth  = 0.35f + (i & 15) * 0.01f;
        dev[i].beta = 1.0f + (i & 7) * 0.1f;
        dev[i].cap  = 1e-15f * (1 + (i & 3));
        dev[i].leak = 1e-12f;
        dev[i].block = (uint32_t)((i * nblocks) / ndev);
        for (int t = 0; t < TERMS; t++) {
            dev[i].v[t] = 0.0f;
            uint32_t back = (uint32_t)(xnext(seed) % WINDOW) + 1;
            uint64_t n = (i > back) ? (i - back) : 0;
            dev[i].node[t] = (uint32_t)(n % nnodes_m);
        }
    }
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t i = 0; i < nnodes_m * 2; i++) mrhs[i] = 0.0f;

    /* First-touch waveform and subcircuit state so the whole footprint is
       genuinely resident before we start timing. */
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t p = 0; p < wave_pages; p++) wave[p*PAGE] = (char)(p & 0xFF);
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t p = 0; p < sub_bytes / PAGE; p++) sub[p*PAGE] = (char)(p & 0xFF);

    fprintf(stderr, "Circuit built. Running %d timesteps...\n", nsteps);

    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    double sink = 0.0;
    uint64_t cold_touches = 0, dev_evals = 0;
    uint64_t wcursor = 0, wave_written = 0;   /* append cursor + write accounting */

    for (int step = 0; step < nsteps; step++) {
        /* The active window MIGRATES through the design as signals propagate.
           Harder than STA's fixed cone: the hot set moves, so MEXT has to keep
           re-tiering instead of settling once. */
        uint64_t act_start = (uint64_t)((double)step / nsteps * (double)(ndev - act_dev));
        uint64_t act_end   = act_start + act_dev;

        double ssink = 0.0; uint64_t stouch = 0, sevals = 0;

        /* Newton-Raphson: iterate to convergence on the ACTIVE partition only.
           This is the hot inner loop — device eval + matrix stamp. */
        for (int it = 0; it < newton; it++) {
            #pragma omp parallel for num_threads(threads) schedule(static) \
                    reduction(+:ssink) reduction(+:sevals)
            for (uint64_t i = act_start; i < act_end; i++) {
                device_t *d = &dev[i];
                /* Device model evaluation — the compute that hides latency. */
                float vgs = d->v[1] - d->v[2];
                float vds = d->v[0] - d->v[2];
                float ov  = vgs - d->vth;
                float id;
                if (ov <= 0.0f) {
                    id = d->leak;
                } else if (vds < ov) {
                    id = d->beta * (ov * vds - 0.5f * vds * vds);   /* linear */
                } else {
                    id = 0.5f * d->beta * ov * ov;                  /* saturation */
                }
                /* Charge/discharge and a few transcendental-ish terms, the way a
                   real BSIM evaluation costs far more than the matrix stamp. */
                float q = d->cap * vds;
                for (int k = 0; k < 8; k++) q = fmaf(q, 1.0007f, id * 0.001f);

                /* Stamp into the sparse matrix. */
                for (int t = 0; t < TERMS; t++) {
                    uint32_t n = d->node[t];
                    mrhs[n] += id * 0.001f;
                    d->v[t]  = 0.9f * d->v[t] + 0.1f * (mrhs[n] + q * 0.5f);
                }
                ssink += id + q;
                sevals++;
            }
        }

        /* Waveform output: append-only and sequential.
           FIXED 2026-08-10 (RESULTS_LOG 7.17). This used to write ONE page per
           timestep, so a 271 GB waveform region received 0.076 GB of writes and
           99.97% of it was merely first-touched then abandoned. That made the
           region read "cold" to Idle Page Tracking and, worse, generated no
           fetch demand at all — MEXT could evict it for free, which inflated
           both the cold-fraction and the runtime ratio.
           A real transient dumps a sample per PROBED NODE per timestep, so the
           write volume scales with the active device count. Write that much. */
        uint64_t wpages_step = (act_end - act_start) * WAVE_BYTES_PER_DEV / PAGE;
        if (wpages_step == 0) wpages_step = 1;
        {
            uint64_t wbase = wcursor;
            #pragma omp parallel for num_threads(threads) schedule(static)
            for (uint64_t k = 0; k < wpages_step; k++)
                wave[((wbase + k) % wave_pages) * PAGE] = (char)((step + k) & 0xFF);
            wcursor = (wcursor + wpages_step) % wave_pages;
            stouch += wpages_step;
            wave_written += wpages_step;
        }

        /* Quiescent subcircuits: only the blocks owning the active window get
           their state touched. The rest stay genuinely cold. */
        uint32_t b0 = (uint32_t)((act_start * nblocks) / ndev);
        uint32_t b1 = (uint32_t)((act_end   * nblocks) / ndev);
        for (uint32_t b = b0; b <= b1 && b < nblocks; b++) {
            char *sp = sub + (uint64_t)b * sub_stride;
            ssink += (float)(unsigned char)sp[0] * 0.001f;
            sp[0] = (char)(step & 0xFF);
            stouch++;
        }

        sink += ssink; cold_touches += stouch; dev_evals += sevals;

        if (nsteps <= 20 || (step % (nsteps / 20 + 1)) == 0)
            fprintf(stderr, "  step %d/%d\n", step + 1, nsteps);
    }

    /* ---- post-processing: read the waveform back --------------------------
       A real flow measures, plots or post-processes the dump. Without this the
       waveform region is write-only, generates no fetch demand, and MEXT can
       evict it for free — which is exactly the defect in RESULTS_LOG 7.17.
       Reading it back is what makes the tiering actually have to work. */
    {
        uint64_t scanned = (wave_written < wave_pages) ? wave_written : wave_pages;
        double wsink = 0.0;
        fprintf(stderr, "Post-processing waveform (%.1f GB)...\n",
                scanned * (double)PAGE / 1073741824.0);
        #pragma omp parallel for num_threads(threads) schedule(static) reduction(+:wsink)
        for (uint64_t p = 0; p < scanned; p++)
            wsink += (double)(unsigned char)wave[p * PAGE];
        sink += wsink;
        cold_touches += scanned;
    }

    clock_gettime(CLOCK_MONOTONIC, &t1);
    double secs = (t1.tv_sec-t0.tv_sec) + (t1.tv_nsec-t0.tv_nsec)/1e9;
    double sps  = (double)nsteps / secs;
    double eps  = (double)dev_evals / secs;
    double f    = cold_touches / secs;

    /* wave_gb_written is the audit field: if it is a rounding error next to the
       allocated waveform size, the region is allocated-but-abandoned and no
       cold-fraction figure from the run should be trusted (RESULTS_LOG 7.17). */
    printf("primesim_mem: total_GB=%.1f devices_M=%.1f timesteps=%d newton=%d threads=%d "
           "active_frac=%.2f time_s=%.2f timesteps_per_s=%.2f device_evals_per_s=%.0f "
           "wave_gb_alloc=%.1f wave_gb_written=%.1f "
           "cold_touches=%lu cold_fault_rate=%.0f cold_demand_GBps=%.4f sink=%.3f\n",
           total_gb, ndev/1e6, nsteps, newton, threads, act_frac,
           secs, sps, eps,
           wave_bytes/1073741824.0, wave_written*(double)PAGE/1073741824.0,
           cold_touches, f, f*PAGE/1e9, sink);

    free(dev); free(mrhs); free(wave); free(sub);
    return 0;
}
