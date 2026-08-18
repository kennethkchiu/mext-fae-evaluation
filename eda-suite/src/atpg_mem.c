/*
 * atpg_mem.c — an automatic test pattern generation workload for MEXT A/B.
 *
 * MODELS: Siemens Tessent ATPG (Cadence Modus, Synopsys TestMAX are the same
 * shape). AMD's measured config: 6 GB/job x 96 jobs = 576 GB aggregate,
 * single-threaded, on a 664K instance 5nm tile. AMD lists the levers as
 * "Frequency, L3 size", affinity "Distributed for multiple jobs on socket".
 *
 * WHY THIS ONE IS GENUINELY AMBIGUOUS — two effects pull opposite ways
 *   FOR MEXT : the fault list COLLAPSES. Every generated pattern is fault-
 *              simulated against the whole remaining list and drops every fault
 *              it happens to detect, so the list shrinks fast — classic ATPG
 *              coverage curve. Detected entries never matter again. Patterns
 *              are also append-only and re-read only at final compaction.
 *   AGAINST  : the CIRCUIT stays hot. Every D-algorithm justification and
 *              propagation walks the netlist, and every fault simulation walks
 *              it again. That region never cools.
 *
 *   Which effect wins depends on the ratio of circuit size to fault-list plus
 *   pattern size. That is a measurement, not a prediction — which is exactly
 *   why this workload is in the suite. Predicted MEDIUM.
 *
 * WHAT THE REAL TOOL DOES
 *   1. Build the fault list (stuck-at faults on every net/pin).
 *   2. Pick an undetected fault; run PODEM / the D-algorithm: justify the fault
 *      site to a controlling value, propagate the D-frontier to an observable
 *      output, backtrack on conflict.
 *   3. Fault-simulate the resulting pattern against the WHOLE remaining fault
 *      list and drop every fault it detects. This is why the list collapses.
 *   4. Repeat to the coverage target, then compact the pattern set.
 *
 * MEMORY SHAPE — the three MEXT conditions, honestly assessed
 *   1. Hot set fits reduced DRAM?  DEPENDS — circuit + live fault list must fit.
 *   2. Genuinely cold region?      PARTIALLY — dropped faults and written
 *      patterns go cold, but the circuit does not.
 *   3. Cold access has structure?  YES — faults drop in roughly index order and
 *      patterns are appended sequentially.
 *   Condition 2 is the open question. Predicted MEDIUM.
 *
 * Memory layout mirrors a real ATPG run:
 *   CIRCUIT   : gate/net connectivity + values. HOT — walked constantly.
 *   FAULTLIST : per-fault status. Shrinks monotonically; dropped entries cool.
 *   PATTERNS  : generated vectors. APPEND-ONLY, re-read only at compaction.
 *   DFRONTIER : per-thread decision stack. Tiny, extremely hot.
 *
 * Build:  gcc -O3 -march=native -fopenmp -o atpg_mem atpg_mem.c -lm
 * Usage:  ./atpg_mem <total_GB> <faults_M> <patterns> [threads] [backtrack_limit]
 *   e.g.  ./atpg_mem 410 30 1200 64 40
 *
 * FAE-lab tooling: a proxy for Tessent, not a substitute.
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
#define GFANIN 3                /* fanins per gate */

/* A gate in the circuit under test. Hot for the whole run. */
typedef struct {
    uint32_t fanin[GFANIN];
    uint8_t  type, val, dfront, pad;
} gate_t;

/* Per-fault status. 1 byte of live state, but there are tens of millions. */
typedef struct {
    uint32_t site;              /* gate index the fault sits on */
    uint8_t  sa_value;          /* stuck-at 0 or 1 */
    uint8_t  detected;
    uint16_t pad;
} fault_t;

static inline uint64_t xnext(uint64_t *s){
    uint64_t x=s[0]; const uint64_t y=s[1];
    s[0]=y; x^=x<<23; s[1]=x^y^(x>>17)^(y>>26); return s[1]+y;
}

int main(int argc, char **argv){
    if (argc < 4){
        fprintf(stderr,
          "usage: %s <total_GB> <faults_M> <patterns> [threads] [backtrack_limit]\n"
          "  total_GB        : whole ATPG footprint (circuit + faults + patterns)\n"
          "  faults_M        : stuck-at faults in millions\n"
          "  patterns        : test patterns to generate\n"
          "  backtrack_limit : PODEM backtracks before abort (default 40)\n",
          argv[0]);
        return 2;
    }
    double   total_gb = atof(argv[1]);
    uint64_t nfaults  = (uint64_t)(atof(argv[2]) * 1e6);
    int      npat     = atoi(argv[3]);
    int      threads  = (argc > 4) ? atoi(argv[4]) : omp_get_max_threads();
    int      btlimit  = (argc > 5) ? atoi(argv[5]) : 40;

    if (nfaults < 1000 || npat < 1 || btlimit < 1) {
        fprintf(stderr, "faults_M, patterns and backtrack_limit must be positive\n"); return 2;
    }

    /* Roughly two stuck-at faults per gate, as in a real fault list. */
    uint64_t ngates      = nfaults / 2 + 1;
    uint64_t total_bytes = (uint64_t)(total_gb * (1UL<<30));
    uint64_t gate_bytes  = ngates * sizeof(gate_t);
    uint64_t flt_bytes   = nfaults * sizeof(fault_t);
    if (gate_bytes + flt_bytes >= total_bytes) {
        fprintf(stderr, "circuit (%.1f GB) + fault list (%.1f GB) exceed the footprint (%.1f GB)\n",
                gate_bytes/1073741824.0, flt_bytes/1073741824.0, total_gb);
        return 2;
    }
    uint64_t pat_bytes  = total_bytes - gate_bytes - flt_bytes;
    uint64_t pat_stride = (pat_bytes / (uint64_t)npat / PAGE) * PAGE;
    if (pat_stride == 0) pat_stride = PAGE;
    uint64_t pat_pages  = pat_bytes / PAGE;

    fprintf(stderr,
        "Tessent ATPG: %.1f GB total | %.1f M gates (%.1f GB circuit) | "
        "%.1f M faults (%.1f GB) | patterns %.1f GB\n"
        "patterns=%d backtrack_limit=%d threads=%d\n",
        total_gb, ngates/1e6, gate_bytes/1073741824.0,
        nfaults/1e6, flt_bytes/1073741824.0, pat_bytes/1073741824.0,
        npat, btlimit, threads);

    gate_t  *ckt  = (gate_t*)malloc(gate_bytes);
    fault_t *flt  = (fault_t*)malloc(flt_bytes);
    char    *pat  = (char*)malloc(pat_bytes);
    if (!ckt || !flt || !pat) { perror("malloc"); return 1; }

    /* ---- build the circuit and fault list ------------------------------ */
    fprintf(stderr, "Building circuit and fault list...\n");
    const uint32_t WINDOW = 2048;
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t i = 0; i < ngates; i++) {
        uint64_t seed[2] = { 0x9e3779b97f4a7c15UL ^ i, 0xbf58476d1ce4e5b9UL + i };
        for (int f = 0; f < GFANIN; f++) {
            uint32_t back = (uint32_t)(xnext(seed) % WINDOW) + 1;
            ckt[i].fanin[f] = (uint32_t)((i > back) ? (i - back) : 0);
        }
        ckt[i].type = (uint8_t)(i & 3);
        ckt[i].val = 0; ckt[i].dfront = 0; ckt[i].pad = 0;
    }
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t i = 0; i < nfaults; i++) {
        flt[i].site = (uint32_t)(i / 2);
        flt[i].sa_value = (uint8_t)(i & 1);
        flt[i].detected = 0;
        flt[i].pad = 0;
    }
    /* First-touch the pattern region so the whole footprint is resident. */
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t p = 0; p < pat_pages; p++) pat[p*PAGE] = (char)(p & 0xFF);

    fprintf(stderr, "Built. Generating %d patterns...\n", npat);

    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    double sink = 0.0;
    uint64_t cold_touches = 0, detected = 0, backtracks = 0;
    uint64_t cursor = 0;                  /* first still-undetected fault */

    for (int p = 0; p < npat; p++) {
        /* --- pick a target fault: scan forward from the cursor. Everything
           BEHIND the cursor is detected and permanently cold. --- */
        while (cursor < nfaults && flt[cursor].detected) cursor++;
        if (cursor >= nfaults) { fprintf(stderr, "  all faults detected at pattern %d\n", p); break; }
        uint64_t target = cursor;

        /* --- PODEM: justify and propagate. Walks the circuit; hot. --- */
        double psink = 0.0; uint64_t pbt = 0;
        {
            uint64_t g = flt[target].site;
            for (int bt = 0; bt < btlimit; bt++) {
                gate_t *gt = &ckt[g];
                uint32_t acc = gt->type;
                for (int f = 0; f < GFANIN; f++) {
                    gate_t *fg = &ckt[gt->fanin[f]];
                    acc += fg->val + fg->type;
                    fg->dfront = 1;
                }
                gt->val = (uint8_t)(acc & 1);
                psink += (double)acc;
                /* Walk toward an observable output. */
                g = gt->fanin[acc % GFANIN];
                pbt++;
                if ((acc & 7) == 0) break;      /* propagation succeeded */
            }
        }
        backtracks += pbt;

        /* --- write the pattern: append-only, never re-read until compaction --- */
        {
            char *pp = pat + ((uint64_t)p % (pat_bytes / pat_stride)) * pat_stride;
            uint64_t npg = pat_stride / PAGE; if (npg > 16) npg = 16;
            for (uint64_t k = 0; k < npg; k++) { pp[k*PAGE] = (char)((p + k) & 0xFF); cold_touches++; }
        }

        /* --- fault simulation: score this pattern against the WHOLE remaining
           fault list and drop everything it detects. This is what collapses
           the list, and it is also why the circuit never cools. --- */
        uint64_t dropped = 0;
        double fsink = 0.0;
        /* Detection probability falls as coverage rises — the classic ATPG
           curve. Early patterns drop many faults, late ones very few. */
        uint64_t hit_mod = 4 + (uint64_t)p * 4;
        #pragma omp parallel for num_threads(threads) schedule(static) \
                reduction(+:dropped) reduction(+:fsink)
        for (uint64_t i = cursor; i < nfaults; i++) {
            if (flt[i].detected) continue;
            gate_t *gt = &ckt[flt[i].site];
            uint32_t v = gt->val ^ flt[i].sa_value;
            fsink += (double)v;
            if (((i + (uint64_t)p) % hit_mod) == 0) { flt[i].detected = 1; dropped++; }
        }
        detected += dropped;
        sink += psink + fsink;

        if (npat <= 20 || (p % (npat / 20 + 1)) == 0)
            fprintf(stderr, "  pattern %d/%d: dropped %lu, coverage %.1f%%\n",
                    p + 1, npat, (unsigned long)dropped, 100.0 * detected / nfaults);
    }

    /* --- pattern compaction: the one time patterns are read back --- */
    fprintf(stderr, "Compacting pattern set...\n");
    {
        double csink = 0.0;
        #pragma omp parallel for num_threads(threads) schedule(static) reduction(+:csink)
        for (uint64_t k = 0; k < pat_pages; k++) csink += (double)(unsigned char)pat[k*PAGE];
        sink += csink; cold_touches += pat_pages;
    }

    clock_gettime(CLOCK_MONOTONIC, &t1);
    double secs = (t1.tv_sec-t0.tv_sec) + (t1.tv_nsec-t0.tv_nsec)/1e9;
    double pps  = (double)npat / secs;
    double f    = cold_touches / secs;

    printf("atpg_mem: total_GB=%.1f faults_M=%.1f patterns=%d threads=%d "
           "time_s=%.2f patterns_per_s=%.2f detected=%lu coverage_pct=%.1f "
           "backtracks=%lu cold_touches=%lu cold_fault_rate=%.0f "
           "cold_demand_GBps=%.4f sink=%.3f\n",
           total_gb, nfaults/1e6, npat, threads,
           secs, pps, (unsigned long)detected, 100.0 * detected / nfaults,
           (unsigned long)backtracks, (unsigned long)cold_touches,
           f, f*PAGE/1e9, sink);

    free(ckt); free(flt); free(pat);
    return 0;
}
