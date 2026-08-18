/*
 * calibre_mem.c — a physical DRC workload for MEXT A/B testing.
 *
 * MODELS: Siemens Calibre nmDRC (Synopsys IC Validator is the same shape).
 * AMD's measured config: 4 GB/job x 96 jobs = 384 GB aggregate, checking 165M
 * geometries in a 5nm tile. AMD lists the levers as "Number of cores,
 * frequency, shared L3", affinity "None".
 *
 * THIS WORKLOAD EXISTS TO SHOW MEXT LOSING. THAT IS THE POINT.
 *
 * WHY DRC IS A BAD FIT — and it is a CONDITION 2 failure, not a tuning problem
 *   DRC is a geometric sweep. Every rule pass streams the entire layout
 *   database through a scanline algorithm. There is no region that stays
 *   resident-but-untouched, so there is nothing to tier: the "cold" region a
 *   tiering product needs simply does not exist. Adding a flash tier can only
 *   cost, because every page it evicts will be demanded again on the next rule.
 *
 *   Note this is NOT the same failure as a random-access workload. The access
 *   here is beautifully sequential and the predictor will happily prefetch it —
 *   it just cannot help, because the working set IS the database. A tiering
 *   product cannot make a bandwidth-bound full sweep faster than DRAM.
 *
 *   An FAE needs this result to tell a customer "do not deploy MEXT on your DRC
 *   farm" with a measurement rather than an opinion.
 *
 * WHAT THE REAL TOOL DOES
 *   1. Load the layout: polygons/edges per layer for the tile.
 *   2. Per rule (width, spacing, enclosure, density...), run a scanline sweep
 *      over the relevant layers, maintaining an active edge list.
 *   3. Boolean layer operations (AND/OR/NOT/GROW) produce derived layers, each
 *      of which is another full pass over its inputs.
 *   4. Report violations.
 *
 * MEMORY SHAPE — the three MEXT conditions, honestly assessed
 *   1. Hot set fits reduced DRAM?  NO — the hot set is the whole database.
 *   2. Genuinely cold region?      NO — every rule pass touches everything.
 *   3. Cold access has structure?  N/A — there is no cold region to structure.
 *   Condition 2 fails outright. Predicted AVOID.
 *
 * Memory layout mirrors a real DRC run:
 *   GEOM     : polygon/edge database. STREAMED IN FULL every rule pass.
 *   DERIVED  : output layers from boolean ops, written then read by later rules.
 *   SCANLINE : per-thread active edge list. Small, extremely hot.
 *
 * Build:  gcc -O3 -march=native -fopenmp -o calibre_mem calibre_mem.c -lm
 * Usage:  ./calibre_mem <total_GB> <geoms_M> <rules> [threads] [derived_layers]
 *   e.g.  ./calibre_mem 410 200 24 64 6
 *
 * FAE-lab tooling: a proxy for Calibre, not a substitute.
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

/* A layout edge. Real DRC works on edges, not whole polygons. */
typedef struct {
    int32_t  x0, y0, x1, y1;    /* edge endpoints in database units */
    uint32_t layer;
    uint32_t flags;
} edge_t;

static inline uint64_t xnext(uint64_t *s){
    uint64_t x=s[0]; const uint64_t y=s[1];
    s[0]=y; x^=x<<23; s[1]=x^y^(x>>17)^(y>>26); return s[1]+y;
}

int main(int argc, char **argv){
    if (argc < 4){
        fprintf(stderr,
          "usage: %s <total_GB> <geoms_M> <rules> [threads] [derived_layers]\n"
          "  total_GB       : whole layout footprint (geometry + derived layers)\n"
          "  geoms_M        : layout edges in millions\n"
          "  rules          : DRC rule passes over the database\n"
          "  derived_layers : boolean-op output layers (default 6)\n",
          argv[0]);
        return 2;
    }
    double   total_gb = atof(argv[1]);
    uint64_t ngeom    = (uint64_t)(atof(argv[2]) * 1e6);
    int      nrules   = atoi(argv[3]);
    int      threads  = (argc > 4) ? atoi(argv[4]) : omp_get_max_threads();
    int      nderiv   = (argc > 5) ? atoi(argv[5]) : 6;

    if (ngeom < 1000 || nrules < 1 || nderiv < 1) {
        fprintf(stderr, "geoms_M, rules and derived_layers must be positive\n"); return 2;
    }

    uint64_t total_bytes = (uint64_t)(total_gb * (1UL<<30));
    uint64_t geom_bytes  = ngeom * sizeof(edge_t);
    if (geom_bytes >= total_bytes) {
        fprintf(stderr, "geometry (%.1f GB) exceeds the footprint (%.1f GB)\n",
                geom_bytes/1073741824.0, total_gb);
        return 2;
    }
    uint64_t deriv_bytes  = total_bytes - geom_bytes;
    uint64_t deriv_stride = (deriv_bytes / (uint64_t)nderiv / PAGE) * PAGE;
    if (deriv_stride == 0) deriv_stride = PAGE;

    fprintf(stderr,
        "Calibre nmDRC: %.1f GB total | %.1f M edges (%.1f GB geometry) | "
        "derived %.1f GB (%d layers)\n"
        "rules=%d threads=%d  -- NOTE: every rule streams the FULL database\n",
        total_gb, ngeom/1e6, geom_bytes/1073741824.0,
        deriv_bytes/1073741824.0, nderiv, nrules, threads);

    edge_t *geom  = (edge_t*)malloc(geom_bytes);
    char   *deriv = (char*)malloc(deriv_bytes);
    if (!geom || !deriv) { perror("malloc"); return 1; }

    /* ---- load the layout ----------------------------------------------- */
    /* Edges are stored in scanline (y-major) order, which is how a real layout
       database is organised so the sweep can be sequential. */
    fprintf(stderr, "Loading layout...\n");
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t i = 0; i < ngeom; i++) {
        uint64_t seed[2] = { 0x9e3779b97f4a7c15UL ^ i, 0xbf58476d1ce4e5b9UL + i };
        int32_t y = (int32_t)(i >> 4);                 /* y-major ordering */
        geom[i].y0 = y;
        geom[i].y1 = y + 1 + (int32_t)(xnext(seed) % 8);
        geom[i].x0 = (int32_t)(xnext(seed) % 100000);
        geom[i].x1 = geom[i].x0 + 1 + (int32_t)(xnext(seed) % 500);
        geom[i].layer = (uint32_t)(i % 16);
        geom[i].flags = 0;
    }
    /* First-touch the derived layers so the whole footprint is resident. */
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t p = 0; p < deriv_bytes / PAGE; p++) deriv[p*PAGE] = (char)(p & 0xFF);

    fprintf(stderr, "Layout loaded. Running %d rule passes...\n", nrules);

    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    double sink = 0.0;
    uint64_t cold_touches = 0, violations = 0, checks = 0;

    for (int rule = 0; rule < nrules; rule++) {
        double rsink = 0.0; uint64_t rviol = 0, rchecks = 0;

        /* THE FULL SWEEP. Every rule pass touches EVERY edge, in scanline
           order. This is the honest model of DRC and the reason there is no
           cold tier: nothing is ever resident-but-untouched. */
        #pragma omp parallel for num_threads(threads) schedule(static) \
                reduction(+:rsink) reduction(+:rviol) reduction(+:rchecks)
        for (uint64_t i = 0; i < ngeom; i++) {
            edge_t *e = &geom[i];
            /* Scanline neighbourhood: compare against the next few edges, which
               in y-major order are the ones that could interact. */
            float worst = 1e30f;
            for (int n = 1; n <= 4; n++) {
                uint64_t j = i + (uint64_t)n;
                if (j >= ngeom) break;
                edge_t *o = &geom[j];
                if (o->layer != e->layer) continue;
                float dx = (float)(o->x0 - e->x1);
                float dy = (float)(o->y0 - e->y1);
                float d  = sqrtf(dx*dx + dy*dy);
                if (d < worst) worst = d;
            }
            /* Rule check: width / spacing / enclosure depending on the pass. */
            float lim = 20.0f + (float)(rule % 5) * 5.0f;
            if (worst < lim) { e->flags |= 1u << (rule & 31); rviol++; }
            rsink += worst;
            rchecks++;
        }

        /* Boolean op: write a derived layer, then read one produced earlier.
           Derived layers ARE re-read by later rules, so they do not go cold
           either. */
        {
            char *dp = deriv + (uint64_t)(rule % nderiv) * deriv_stride;
            uint64_t npg = deriv_stride / PAGE;
            double dsink = 0.0;
            #pragma omp parallel for num_threads(threads) schedule(static) reduction(+:dsink)
            for (uint64_t p = 0; p < npg; p++) {
                dsink += (double)(unsigned char)dp[p * PAGE];
                dp[p * PAGE] = (char)((rule + p) & 0xFF);
            }
            rsink += dsink;
            cold_touches += npg;
        }

        sink += rsink; violations += rviol; checks += rchecks;
        fprintf(stderr, "  rule %d/%d: %lu violations\n",
                rule + 1, nrules, (unsigned long)rviol);
    }

    clock_gettime(CLOCK_MONOTONIC, &t1);
    double secs = (t1.tv_sec-t0.tv_sec) + (t1.tv_nsec-t0.tv_nsec)/1e9;
    double cps  = (double)checks / secs;
    double f    = cold_touches / secs;

    printf("calibre_mem: total_GB=%.1f geoms_M=%.1f rules=%d threads=%d "
           "time_s=%.2f checks_per_s=%.0f violations=%lu cold_touches=%lu "
           "cold_fault_rate=%.0f cold_demand_GBps=%.4f sink=%.3f\n",
           total_gb, ngeom/1e6, nrules, threads,
           secs, cps, (unsigned long)violations, (unsigned long)cold_touches,
           f, f*PAGE/1e9, sink);

    free(geom); free(deriv);
    return 0;
}
