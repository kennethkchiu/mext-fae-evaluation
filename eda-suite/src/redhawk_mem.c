/*
 * redhawk_mem.c — an IR-drop / EM analysis shaped workload for MEXT A/B testing.
 *
 * MODELS: Ansys RedHawk-SC (Cadence Voltus is the same shape).
 * AMD's measured config: 80 GB/job x 12 jobs = 960 GB aggregate — the LARGEST
 * footprint in AMD's whole EDA table. AMD lists the performance levers as
 * "Frequency, disk, single-thread performance".
 *
 * WHY THIS IS THE STRONGEST MEXT CANDIDATE
 *   "disk" appears as a LEVER. That means the tool is ALREADY spilling to
 *   storage at this footprint — the site is already paying storage latency, just
 *   through uncontrolled page-cache eviction rather than a managed tier. MEXT
 *   with a page predictor should be strictly better than that, because it gets
 *   to choose WHAT spills instead of letting the kernel guess.
 *
 * WHAT THE REAL TOOL DOES
 *   1. Build a power-grid mesh: millions of nodes across metal layers, tied to
 *      instances that draw switching current.
 *   2. Per timestep, compute a switching-current vector per instance (the
 *      "dynamic" in dynamic IR) and solve the resistive network for node V.
 *   3. Iterate the solve to convergence (multigrid / CG style).
 *   4. Accumulate per-node voltage history over all timesteps, then reduce it
 *      to worst-case IR maps and EM current densities.
 *
 * MEMORY SHAPE — the three MEXT conditions, honestly assessed
 *   1. Hot set fits reduced DRAM?  YES — the solver works LAYER BY LAYER, so
 *      only the layer under solve plus the instance currents are live.
 *   2. Genuinely cold region?      YES — HISTORY is written every timestep and
 *      read back ONLY in the final reduction. It is the bulk of the footprint.
 *   3. Cold access has structure?  YES — history is append-only and the layer
 *      sweep is cyclic, both of which are learnable sequences.
 *   All three hold. Predicted GOOD.
 *
 * Memory layout mirrors a real RedHawk run:
 *   GRID     : per-node voltage + conductance, touched every solve iteration (HOT)
 *   INSTANCE : per-instance current waveform tables, read per timestep (WARM)
 *   HISTORY  : per-node per-timestep voltage. Append-only. THE COLD TIER.
 *   LAYERMAP : per-layer parasitic/EM tables, read when that layer is solved
 *
 * Build:  gcc -O3 -march=native -fopenmp -o redhawk_mem redhawk_mem.c -lm
 * Usage:  ./redhawk_mem <total_GB> <nodes_M> <timesteps> [threads] [layers]
 *   e.g.  ./redhawk_mem 410 40 400 64 12
 *
 * FAE-lab tooling: a proxy for RedHawk-SC, not a substitute.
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
#define NEIGH 4                 /* mesh neighbours per grid node */

/* Per-node electrical state. Small, hot while its layer is being solved. */
typedef struct {
    float v, g, i;              /* voltage, conductance, injected current */
    uint32_t neigh[NEIGH];      /* mesh connectivity */
    uint32_t layer;
} gnode_t;

static inline uint64_t xnext(uint64_t *s){
    uint64_t x=s[0]; const uint64_t y=s[1];
    s[0]=y; x^=x<<23; s[1]=x^y^(x>>17)^(y>>26); return s[1]+y;
}

int main(int argc, char **argv){
    if (argc < 4){
        fprintf(stderr,
          "usage: %s <total_GB> <nodes_M> <timesteps> [threads] [layers]\n"
          "  total_GB  : whole analysis footprint (grid + history + layer tables)\n"
          "  nodes_M   : power-grid nodes in millions\n"
          "  timesteps : dynamic simulation timesteps\n"
          "  layers    : metal layers swept by the solver (default 12)\n",
          argv[0]);
        return 2;
    }
    double   total_gb = atof(argv[1]);
    uint64_t nnodes   = (uint64_t)(atof(argv[2]) * 1e6);
    int      nsteps   = atoi(argv[3]);
    int      threads  = (argc > 4) ? atoi(argv[4]) : omp_get_max_threads();
    int      nlayers  = (argc > 5) ? atoi(argv[5]) : 12;

    if (nnodes < 1000 || nsteps < 1 || nlayers < 1) {
        fprintf(stderr, "nodes_M, timesteps and layers must be positive\n"); return 2;
    }

    uint64_t total_bytes = (uint64_t)(total_gb * (1UL<<30));
    uint64_t grid_bytes  = nnodes * sizeof(gnode_t);
    /* Instance currents: one waveform entry per node per layer sweep position. */
    uint64_t inst_bytes  = nnodes * sizeof(float);
    if (grid_bytes + inst_bytes >= total_bytes) {
        fprintf(stderr, "grid (%.1f GB) + instances exceed the footprint (%.1f GB)\n",
                grid_bytes/1073741824.0, total_gb);
        return 2;
    }

    /* Everything left is voltage history plus per-layer tables. History
       dominates, which is exactly why these jobs are 80 GB each. */
    uint64_t rest       = total_bytes - grid_bytes - inst_bytes;
    uint64_t lay_bytes  = rest / 16;                 /* layer parasitic tables */
    uint64_t hist_bytes = rest - lay_bytes;
    uint64_t hist_pages = hist_bytes / PAGE;
    if (hist_pages == 0) { fprintf(stderr, "footprint too small for history\n"); return 2; }

    uint64_t lay_stride = (lay_bytes / (uint64_t)nlayers / PAGE) * PAGE;
    if (lay_stride == 0) lay_stride = PAGE;

    fprintf(stderr,
        "RedHawk IR/EM: %.1f GB total | %.1f M nodes (%.1f GB grid) | "
        "history %.1f GB | layer tables %.1f GB (%d layers)\n"
        "timesteps=%d threads=%d\n",
        total_gb, nnodes/1e6, grid_bytes/1073741824.0,
        hist_bytes/1073741824.0, lay_bytes/1073741824.0, nlayers,
        nsteps, threads);

    gnode_t *grid = (gnode_t*)malloc(grid_bytes);
    float   *inst = (float*)malloc(inst_bytes);
    char    *hist = (char*)malloc(hist_bytes);
    char    *lay  = (char*)malloc(lay_bytes);
    if (!grid || !inst || !hist || !lay) { perror("malloc"); return 1; }

    /* ---- build the power grid ------------------------------------------ */
    /* Mesh neighbours come from a bounded window: a power grid is a physically
       local structure, not a random graph. That locality is what a page
       predictor can exploit. */
    fprintf(stderr, "Building power grid...\n");
    const uint32_t WINDOW = 4096;
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t i = 0; i < nnodes; i++) {
        uint64_t seed[2] = { 0x9e3779b97f4a7c15UL ^ i, 0xbf58476d1ce4e5b9UL + i };
        grid[i].v = 0.8f;                       /* nominal supply */
        grid[i].g = 1.0f + (i & 7) * 0.1f;
        grid[i].i = 0.0f;
        grid[i].layer = (uint32_t)((i * (uint64_t)nlayers) / nnodes);
        for (int n = 0; n < NEIGH; n++) {
            uint32_t back = (uint32_t)(xnext(seed) % WINDOW) + 1;
            grid[i].neigh[n] = (uint32_t)((i > back) ? (i - back) : 0);
        }
        inst[i] = 1e-6f * (1 + (i & 15));       /* per-instance current */
    }
    /* First-touch history and layer tables so the whole footprint is resident
       before timing. Untouched pages are never tiered and the A/B would
       measure nothing. */
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t p = 0; p < hist_pages; p++) hist[p*PAGE] = (char)(p & 0xFF);
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t p = 0; p < lay_bytes / PAGE; p++) lay[p*PAGE] = (char)(p & 0xFF);

    fprintf(stderr, "Grid built. Running %d timesteps...\n", nsteps);

    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    double sink = 0.0;
    uint64_t cold_touches = 0;

    for (int step = 0; step < nsteps; step++) {
        /* The solver sweeps layer by layer. Nodes on other layers go cold —
           structured, cyclic, learnable. */
        int layer = step % nlayers;
        uint64_t lo = (uint64_t)layer * nnodes / (uint64_t)nlayers;
        uint64_t hi = (uint64_t)(layer + 1) * nnodes / (uint64_t)nlayers;
        if (hi > nnodes) hi = nnodes;

        double ssink = 0.0; uint64_t stouch = 0;

        /* Read this layer's parasitic/EM table. */
        char *lp = lay + (uint64_t)layer * lay_stride;
        ssink += (double)(unsigned char)lp[0] * 0.001;
        lp[0] = (char)(step & 0xFF);
        stouch++;

        /* Two CG-style relaxation iterations over the active layer. */
        for (int it = 0; it < 2; it++) {
            #pragma omp parallel for num_threads(threads) schedule(static) \
                    reduction(+:ssink)
            for (uint64_t i = lo; i < hi; i++) {
                gnode_t *g = &grid[i];
                float acc = 0.0f;
                for (int n = 0; n < NEIGH; n++) {
                    gnode_t *m = &grid[g->neigh[n]];
                    acc += (m->v - g->v) * m->g;
                }
                /* Injected switching current for this timestep. */
                float cur = inst[i] * (1.0f + 0.1f * (float)((step + i) & 7));
                float dv  = (acc - cur) * 0.02f;
                /* A few FMAs: the linear-solve arithmetic that hides latency. */
                for (int k = 0; k < 6; k++) dv = fmaf(dv, 0.998f, acc * 1e-4f);
                g->v += dv;
                g->i  = cur;
                ssink += g->v;
            }
        }

        /* Append this timestep's voltage slice to history. Write-once,
           sequential, and not read again until the final reduction. THE cold
           tier, and the reason these jobs are so large. */
        uint64_t slice = hist_pages / (uint64_t)nsteps + 1;
        uint64_t base  = ((uint64_t)step * slice) % hist_pages;
        for (uint64_t p = 0; p < slice && p < 64; p++) {
            uint64_t pg = (base + p) % hist_pages;
            hist[pg * PAGE] = (char)((step + p) & 0xFF);
            stouch++;
        }

        sink += ssink; cold_touches += stouch;

        if (nsteps <= 20 || (step % (nsteps / 20 + 1)) == 0)
            fprintf(stderr, "  timestep %d/%d (layer %d)\n", step + 1, nsteps, layer);
    }

    /* Final reduction: sweep the history back to build worst-case IR / EM maps.
       This is the ONLY time the cold region is read, and it is sequential. */
    fprintf(stderr, "Reducing history to worst-case IR/EM maps...\n");
    {
        double rsink = 0.0;
        #pragma omp parallel for num_threads(threads) schedule(static) reduction(+:rsink)
        for (uint64_t p = 0; p < hist_pages; p++)
            rsink += (double)(unsigned char)hist[p * PAGE];
        sink += rsink; cold_touches += hist_pages;
    }

    clock_gettime(CLOCK_MONOTONIC, &t1);
    double secs = (t1.tv_sec-t0.tv_sec) + (t1.tv_nsec-t0.tv_nsec)/1e9;
    double nps  = (double)nnodes * nsteps / secs;
    double f    = cold_touches / secs;

    printf("redhawk_mem: total_GB=%.1f nodes_M=%.1f timesteps=%d layers=%d threads=%d "
           "time_s=%.2f nodes_per_s=%.0f cold_touches=%lu cold_fault_rate=%.0f "
           "cold_demand_GBps=%.4f sink=%.3f\n",
           total_gb, nnodes/1e6, nsteps, nlayers, threads,
           secs, nps, (unsigned long)cold_touches, f, f*PAGE/1e9, sink);

    free(grid); free(inst); free(hist); free(lay);
    return 0;
}
