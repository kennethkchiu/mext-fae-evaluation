/*
 * synth_mem.c — a logic synthesis workload for MEXT A/B testing.
 *
 * MODELS: Synopsys Fusion Compiler synthesis (Cadence Genus is the same shape).
 * AMD's measured config: 56 GB/job x 12 jobs = 672 GB aggregate on a 664K
 * instance 5nm tile. AMD lists the levers as "Frequency, single-thread
 * performance", affinity "None".
 *
 * WHY THIS IS A MEDIUM-TO-POOR FIT — and the reason is instructive
 *   Synthesis holds the WHOLE netlist under active transformation. Optimisation
 *   passes sweep the entire design repeatedly — map, resize, buffer, re-time —
 *   so very little of the netlist stays cold for long. Under the three
 *   conditions that is a condition-2 problem, the same one that sinks DRC.
 *
 *   BUT there is one legitimate cold tier: the technology LIBRARY. A
 *   characterised .lib is large (cells x PVT corners x load/slew NLDM grids)
 *   and only the cells actually TRIED during mapping are ever read. For a given
 *   design that is a modest fraction of the library, and cells are tried in
 *   cost order — so the access has learnable structure.
 *
 *   The question is whether a cold library is enough to pay for tiering a hot
 *   netlist. That is a measurement. Predicted MEDIUM.
 *
 * WHAT THE REAL TOOL DOES
 *   1. Read RTL, elaborate to a generic technology-independent netlist.
 *   2. Logic optimisation on the generic netlist (restructuring, sharing).
 *   3. Technology mapping: match subgraphs against library cells, choosing by
 *      area/delay/power cost. This is where the .lib gets hammered.
 *   4. Incremental optimisation: resize, buffer, clone, re-time to close
 *      timing. Each pass sweeps the whole netlist again.
 *
 * MEMORY SHAPE — the three MEXT conditions, honestly assessed
 *   1. Hot set fits reduced DRAM?  MARGINAL — the netlist plus timing state is
 *      the hot set, and it is most of the footprint.
 *   2. Genuinely cold region?      PARTIALLY — the unused fraction of the
 *      library, plus undo/checkpoint history.
 *   3. Cold access has structure?  YES — candidate cells are drawn with
 *      locality; similar cells are adjacent in the library.
 *   Predicted MEDIUM.
 *
 * Memory layout mirrors a real synthesis run:
 *   NETLIST : gates + nets under transformation. HOT — swept every pass.
 *   LIBRARY : characterised cell tables. Only tried cells are read. COLD TIER.
 *   TIMING  : per-node arrival/slack, recomputed every pass. HOT.
 *   HISTORY : undo/checkpoint state per pass. Append-only, rarely read back.
 *
 * Build:  gcc -O3 -march=native -fopenmp -o synth_mem synth_mem.c -lm
 * Usage:  ./synth_mem <total_GB> <gates_M> <passes> [threads] [lib_cells_K]
 *   e.g.  ./synth_mem 410 30 24 64 400
 *
 * FAE-lab tooling: a proxy for Fusion Compiler, not a substitute.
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
#define NFANIN 3

/* A gate under transformation. Hot for the whole run. */
typedef struct {
    uint32_t fanin[NFANIN];
    uint32_t cell;              /* index into the technology library */
    float    arrival, slack, load;
    uint32_t pad;
} sgate_t;

static inline uint64_t xnext(uint64_t *s){
    uint64_t x=s[0]; const uint64_t y=s[1];
    s[0]=y; x^=x<<23; s[1]=x^y^(x>>17)^(y>>26); return s[1]+y;
}

int main(int argc, char **argv){
    if (argc < 4){
        fprintf(stderr,
          "usage: %s <total_GB> <gates_M> <passes> [threads] [lib_cells_K]\n"
          "  total_GB    : whole synthesis footprint (netlist + library + history)\n"
          "  gates_M     : netlist gates in millions\n"
          "  passes      : optimisation passes over the design\n"
          "  lib_cells_K : technology library cells in thousands (default 400)\n",
          argv[0]);
        return 2;
    }
    double   total_gb = atof(argv[1]);
    uint64_t ngates   = (uint64_t)(atof(argv[2]) * 1e6);
    int      npasses  = atoi(argv[3]);
    int      threads  = (argc > 4) ? atoi(argv[4]) : omp_get_max_threads();
    uint64_t ncells   = (uint64_t)((argc > 5 ? atof(argv[5]) : 400.0) * 1e3);

    if (ngates < 1000 || npasses < 1 || ncells < 16) {
        fprintf(stderr, "gates_M, passes and lib_cells_K must be positive\n"); return 2;
    }

    uint64_t total_bytes = (uint64_t)(total_gb * (1UL<<30));
    uint64_t gate_bytes  = ngates * sizeof(sgate_t);
    uint64_t tim_bytes   = ngates * 2 * sizeof(float);   /* arrival + required */
    if (gate_bytes + tim_bytes >= total_bytes) {
        fprintf(stderr, "netlist (%.1f GB) + timing exceed the footprint (%.1f GB)\n",
                gate_bytes/1073741824.0, total_gb);
        return 2;
    }

    /* Split what is left between the technology library and undo history.
       The library dominates — a full multi-corner .lib really is enormous. */
    uint64_t rest      = total_bytes - gate_bytes - tim_bytes;
    uint64_t lib_bytes = rest * 3 / 4;
    uint64_t his_bytes = rest - lib_bytes;
    uint64_t cell_stride = (lib_bytes / ncells / PAGE) * PAGE;
    if (cell_stride == 0) cell_stride = PAGE;
    uint64_t cell_slots  = lib_bytes / cell_stride;
    if (cell_slots == 0) { fprintf(stderr, "footprint too small for the library\n"); return 2; }
    uint64_t his_pages = his_bytes / PAGE;
    if (his_pages == 0) { fprintf(stderr, "footprint too small for history\n"); return 2; }

    fprintf(stderr,
        "Fusion Compiler synthesis: %.1f GB total | %.1f M gates (%.1f GB) | "
        "library %.1f GB (%.0f K cells, %lu B/cell) | history %.1f GB\n"
        "passes=%d threads=%d\n",
        total_gb, ngates/1e6, gate_bytes/1073741824.0,
        lib_bytes/1073741824.0, ncells/1e3, (unsigned long)cell_stride,
        his_bytes/1073741824.0, npasses, threads);

    sgate_t *net = (sgate_t*)malloc(gate_bytes);
    float   *tim = (float*)malloc(tim_bytes);
    char    *lib = (char*)malloc(lib_bytes);
    char    *his = (char*)malloc(his_bytes);
    if (!net || !tim || !lib || !his) { perror("malloc"); return 1; }

    /* ---- elaborate the netlist ----------------------------------------- */
    fprintf(stderr, "Elaborating netlist...\n");
    const uint32_t WINDOW = 4096;
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t i = 0; i < ngates; i++) {
        uint64_t seed[2] = { 0x9e3779b97f4a7c15UL ^ i, 0xbf58476d1ce4e5b9UL + i };
        for (int f = 0; f < NFANIN; f++) {
            uint32_t back = (uint32_t)(xnext(seed) % WINDOW) + 1;
            net[i].fanin[f] = (uint32_t)((i > back) ? (i - back) : 0);
        }
        /* Initial mapping: gates of a given function land in a narrow band of
           the library, which is what gives library access its locality. */
        net[i].cell    = (uint32_t)((xnext(seed) % 64) + (i % 97) * 64) % (uint32_t)cell_slots;
        net[i].arrival = 0.0f;
        net[i].slack   = 1.0f;
        net[i].load    = 1.0f + (i & 7) * 0.1f;
        net[i].pad     = 0;
    }
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t i = 0; i < ngates * 2; i++) tim[i] = 0.0f;
    /* First-touch library and history so the whole footprint is resident. */
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t p = 0; p < lib_bytes / PAGE; p++) lib[p*PAGE] = (char)(p & 0xFF);
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t p = 0; p < his_pages; p++) his[p*PAGE] = (char)(p & 0xFF);

    fprintf(stderr, "Elaborated. Running %d optimisation passes...\n", npasses);

    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    double sink = 0.0;
    uint64_t cold_touches = 0, remaps = 0;

    for (int p = 0; p < npasses; p++) {
        double psink = 0.0; uint64_t ptouch = 0, premap = 0;

        /* THE FULL NETLIST SWEEP. Every pass touches every gate — this is what
           keeps synthesis hot and limits how much MEXT can help. */
        #pragma omp parallel for num_threads(threads) schedule(static) \
                reduction(+:psink) reduction(+:ptouch) reduction(+:premap)
        for (uint64_t i = 0; i < ngates; i++) {
            sgate_t *g = &net[i];

            /* Timing update: arrival from fanins. Hot. */
            float worst = 0.0f;
            for (int f = 0; f < NFANIN; f++) {
                sgate_t *fg = &net[g->fanin[f]];
                float a = fg->arrival + fg->load * 0.011f;
                if (a > worst) worst = a;
            }

            /* Technology mapping: try candidate cells for the gates that are
               failing timing. Only these gates read the library — that is what
               keeps most of the .lib cold. Candidates are drawn from a NEARBY
               band, so the access is structured, not uniformly random. */
            float rc = g->load * 0.0007f;
            if (g->slack < 0.02f) {
                uint32_t base = g->cell;
                for (int cand = 0; cand < 3; cand++) {
                    uint64_t slot = (base + (uint64_t)cand * 7 + (uint64_t)p) % cell_slots;
                    char *cp = lib + slot * cell_stride;
                    rc += (float)(unsigned char)cp[0] * 0.0001f;
                    ptouch++;
                    if (cand == 0) { g->cell = (uint32_t)slot; premap++; }
                }
            }

            float d = 0.0f;
            for (int k = 0; k < 10; k++)                 /* cost evaluation */
                d = fmaf(d, 1.0007f, g->load * 0.009f + rc);
            g->arrival = worst + d;
            g->slack   = 1.0f - g->arrival * 0.001f;
            tim[i*2]   = g->arrival;
            tim[i*2+1] = g->slack;
            psink += g->arrival;
        }

        /* Checkpoint: append this pass's undo state. Rarely read back. */
        {
            uint64_t slice = his_pages / (uint64_t)npasses + 1;
            uint64_t base  = ((uint64_t)p * slice) % his_pages;
            for (uint64_t k = 0; k < slice && k < 32; k++) {
                his[((base + k) % his_pages) * PAGE] = (char)((p + k) & 0xFF);
                ptouch++;
            }
        }

        sink += psink; cold_touches += ptouch; remaps += premap;
        fprintf(stderr, "  pass %d/%d: %lu cells remapped\n",
                p + 1, npasses, (unsigned long)premap);
    }

    clock_gettime(CLOCK_MONOTONIC, &t1);
    double secs = (t1.tv_sec-t0.tv_sec) + (t1.tv_nsec-t0.tv_nsec)/1e9;
    double gps  = (double)ngates * npasses / secs;
    double f    = cold_touches / secs;

    printf("synth_mem: total_GB=%.1f gates_M=%.1f passes=%d threads=%d "
           "time_s=%.2f gates_per_s=%.0f remaps=%lu cold_touches=%lu "
           "cold_fault_rate=%.0f cold_demand_GBps=%.4f sink=%.3f\n",
           total_gb, ngates/1e6, npasses, threads,
           secs, gps, (unsigned long)remaps, (unsigned long)cold_touches,
           f, f*PAGE/1e9, sink);

    free(net); free(tim); free(lib); free(his);
    return 0;
}
