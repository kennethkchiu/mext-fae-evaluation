/*
 * sta_mem.c — a static-timing-analysis shaped workload for MEXT A/B testing.
 *
 * WHY THIS AND NOT THE EARLIER SYNTHETICS
 *
 * The MEXT EDA engagement targets Synopsys PrimeTime, Cadence Tempus and large
 * P&R — "extremely high memory footprint, long runtimes, frequent memory
 * pressure / OOM risk". Our earlier proxies did not look like any of those:
 *   compute_mem.c:90 / zipf_mem.c:98 picked cold pages UNIFORMLY AT RANDOM,
 *   which is the one thing a real timing graph never does.
 *
 * What STA actually does, and what this reproduces:
 *
 *   1. LOAD a huge timing graph — netlist + parasitics + liberty data. This is
 *      the footprint, and most of it is NOT hot at any given instant.
 *   2. LEVELIZE and propagate arrival / required times in topological order.
 *      Each node reads its fanin nodes and writes its own slack. That is
 *      pointer-chasing with STRUCTURE — neighbours are correlated in memory,
 *      which is exactly what a page predictor can exploit and what a uniform
 *      random stream denies it.
 *   3. Repeat per CORNER / MODE (slow/fast, setup/hold, OCV). The same graph is
 *      re-traversed many times — the reuse that makes tiering viable at all.
 *   4. Report/ECO phases hammer a small "critical cone" repeatedly while the
 *      bulk of the design goes cold.
 *
 * Memory layout mirrors a real timing database:
 *   NODES  : per-node timing state, touched every corner        (the working set)
 *   FANIN  : edge lists — the traversal reads these constantly
 *   PARASITICS / LIBERTY : large per-node payload, read once per corner and
 *                          otherwise idle. THIS is the genuinely cold tier that
 *                          MEXT is supposed to offload.
 *
 * Locality is deliberately realistic, not adversarial: nodes are visited in
 * level order, and a node's fanins are drawn from nearby earlier levels, so the
 * access stream has the short-range correlation a real netlist has.
 *
 * Build:  gcc -O3 -march=native -fopenmp -o sta_mem sta_mem.c -lm
 * Usage:  ./sta_mem <total_GB> <nodes_M> <corners> [threads] [hot_frac]
 *   e.g.  ./sta_mem 520 120 8 64 0.20
 *         520 GB timing DB, 120 M nodes, 8 corners, 64 threads, 20% hot cone.
 *
 * Reports wall time, per-corner times, nodes/s, and the cold-fault rate needed
 * to compute CDR. FAE-lab tooling: a proxy for STA, not a substitute for
 * PrimeTime. The gold standard remains a real tool on a real design.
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
#define FANIN 4                 /* average fanin of a timing node */

/* Per-node timing state — small, hot, touched every corner. */
typedef struct {
    float arrival, required, slack, load;
    uint32_t fanin[FANIN];
    uint32_t level;
    uint32_t pad;
} node_t;

static inline uint64_t xnext(uint64_t *s){
    uint64_t x=s[0]; const uint64_t y=s[1];
    s[0]=y; x^=x<<23; s[1]=x^y^(x>>17)^(y>>26); return s[1]+y;
}

int main(int argc, char **argv){
    if (argc < 4){
        fprintf(stderr,
          "usage: %s <total_GB> <nodes_M> <corners> [threads] [hot_frac]\n"
          "  total_GB : whole timing DB footprint (nodes + parasitics)\n"
          "  nodes_M  : timing nodes in millions\n"
          "  corners  : analysis corners/modes (passes over the graph)\n"
          "  hot_frac : fraction of the design in the active/critical cone (default 0.20)\n",
          argv[0]);
        return 2;
    }
    double   total_gb = atof(argv[1]);
    uint64_t nnodes   = (uint64_t)(atof(argv[2]) * 1e6);
    int      corners  = atoi(argv[3]);
    int      threads  = (argc > 4) ? atoi(argv[4]) : omp_get_max_threads();
    double   hot_frac = (argc > 5) ? atof(argv[5]) : 0.20;

    uint64_t total_bytes = (uint64_t)(total_gb * (1UL<<30));
    uint64_t node_bytes  = nnodes * sizeof(node_t);
    if (node_bytes >= total_bytes) {
        fprintf(stderr, "nodes (%.1f GB) exceed the total footprint (%.1f GB)\n",
                node_bytes/1073741824.0, total_gb);
        return 2;
    }
    /* Everything not held by node state is parasitic/liberty payload — the cold tier. */
    uint64_t para_bytes  = total_bytes - node_bytes;
    uint64_t para_per    = para_bytes / nnodes;          /* payload bytes per node */
    if (para_per < PAGE) para_per = PAGE;
    uint64_t para_stride = (para_per / PAGE) * PAGE;     /* page-aligned */
    if (para_stride == 0) para_stride = PAGE;

    uint64_t hot_nodes = (uint64_t)(nnodes * hot_frac);
    if (hot_nodes == 0) hot_nodes = 1;

    fprintf(stderr,
        "STA timing DB: %.1f GB total | %.1f M nodes (%.1f GB state) | "
        "%.1f GB parasitics (%lu B/node)\n"
        "corners=%d threads=%d critical cone=%.0f%% of design\n",
        total_gb, nnodes/1e6, node_bytes/1073741824.0,
        para_bytes/1073741824.0, para_stride, corners, threads, hot_frac*100);

    node_t *nodes = (node_t*)malloc(node_bytes);
    char   *para  = (char*)malloc(para_bytes);
    if (!nodes || !para) { perror("malloc"); return 1; }

    /* ---- build a levelized graph -------------------------------------- */
    /* Fanins come from a bounded window of earlier nodes, which is what gives
       the traversal realistic short-range locality. A real netlist is far from
       uniform-random, and that difference is the whole point of this workload. */
    fprintf(stderr, "Building timing graph...\n");
    const uint32_t WINDOW = 4096;
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t i = 0; i < nnodes; i++) {
        uint64_t seed[2] = { 0x9e3779b97f4a7c15UL ^ i, 0xbf58476d1ce4e5b9UL + i };
        nodes[i].arrival = 0.0f; nodes[i].required = 1e9f;
        nodes[i].slack = 0.0f;   nodes[i].load = 1.0f + (i & 7);
        nodes[i].level = (uint32_t)(i / (nnodes / 1000 + 1));   /* ~1000 levels */
        for (int f = 0; f < FANIN; f++) {
            uint32_t back = (uint32_t)(xnext(seed) % WINDOW) + 1;
            nodes[i].fanin[f] = (i > back) ? (uint32_t)(i - back) : 0;
        }
    }
    /* First-touch the parasitics so the whole DB is genuinely resident. */
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t p = 0; p < para_bytes / PAGE; p++) para[p*PAGE] = (char)(p & 0xFF);

    fprintf(stderr, "Graph built. Running %d corners...\n", corners);

    struct timespec t0, t1, c0, c1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    double sink = 0.0;
    uint64_t cold_touches = 0;

    for (int corner = 0; corner < corners; corner++) {
        clock_gettime(CLOCK_MONOTONIC, &c0);
        double csink = 0.0; uint64_t ctouch = 0;

        /* Forward propagation in level order — the arrival-time sweep. */
        #pragma omp parallel for num_threads(threads) schedule(static) \
                reduction(+:csink) reduction(+:ctouch)
        for (uint64_t i = 0; i < nnodes; i++) {
            node_t *n = &nodes[i];
            float worst = 0.0f;
            for (int f = 0; f < FANIN; f++) {
                uint32_t fi = n->fanin[f];
                float a = nodes[fi].arrival + nodes[fi].load * 0.013f;
                if (a > worst) worst = a;
            }
            /* Cell delay: liberty lookup + interconnect.
               CRITICAL MODELLING POINT. A real multi-corner STA run does NOT
               re-read every parasitic on every corner: corner 0 loads the
               annotation, and later corners re-use the resident timing state,
               touching detailed parasitics only for the ACTIVE CONE being
               re-timed. Re-reading all 457 GB every corner would make the whole
               design permanently hot — the same mistake that made GAPBS a
               useless MEXT proxy, just wearing STA clothing.
               So: corner 0 streams everything (the load phase); later corners
               touch parasitics only inside the critical cone, leaving the bulk
               of the design genuinely cold — which is the state MEXT tiers. */
            float rc;
            if (corner == 0 || i < hot_nodes) {
                char *pp = para + (i % (para_bytes / para_stride)) * para_stride;
                rc = (float)(unsigned char)pp[0] * 0.001f;
                pp[0] = (char)((int)(worst) & 0xFF);      /* annotate back */
                ctouch++;
            } else {
                rc = n->load * 0.0007f;                   /* cached annotation */
            }

            /* Only the critical cone gets the expensive full timing arc. */
            if (i < hot_nodes) {
                float d = 0.0f;
                for (int k = 0; k < 24; k++)          /* liberty interpolation */
                    d = fmaf(d, 1.0009f, n->load * 0.011f + rc);
                n->arrival = worst + d;
            } else {
                n->arrival = worst + n->load * 0.021f + rc;
            }
            n->slack = n->required - n->arrival;
            csink += n->arrival;
        }

        /* Backward required-time pass over the critical cone only — the
           report/ECO phase, hammering a small hot subset. */
        #pragma omp parallel for num_threads(threads) schedule(static) reduction(+:csink)
        for (uint64_t i = 0; i < hot_nodes; i++) {
            node_t *n = &nodes[i];
            float req = n->required;
            for (int f = 0; f < FANIN; f++) {
                node_t *fn = &nodes[n->fanin[f]];
                float r = req - fn->load * 0.013f;
                if (r < fn->required) fn->required = r;
            }
            csink += n->slack;
        }

        clock_gettime(CLOCK_MONOTONIC, &c1);
        double cs = (c1.tv_sec-c0.tv_sec) + (c1.tv_nsec-c0.tv_nsec)/1e9;
        fprintf(stderr, "  corner %d/%d: %.2f s\n", corner+1, corners, cs);
        sink += csink; cold_touches += ctouch;
    }

    clock_gettime(CLOCK_MONOTONIC, &t1);
    double secs = (t1.tv_sec-t0.tv_sec) + (t1.tv_nsec-t0.tv_nsec)/1e9;
    double nps  = (double)nnodes * corners / secs;
    double f    = cold_touches / secs;               /* cold-page touch rate */

    printf("sta_mem: total_GB=%.1f nodes_M=%.1f corners=%d threads=%d hot_frac=%.2f "
           "time_s=%.2f nodes_per_s=%.0f parasitic_touches=%lu cold_fault_rate=%.0f "
           "cold_demand_GBps=%.4f sink=%.3f\n",
           total_gb, nnodes/1e6, corners, threads, hot_frac,
           secs, nps, cold_touches, f, f*PAGE/1e9, sink);

    free(nodes); free(para);
    return 0;
}
