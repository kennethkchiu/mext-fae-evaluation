/*
 * zipf_mem.c — Skewed-access memory workload (hot/cold proxy for MEXT).
 *
 * WHY: MEXT Predictive Memory offloads COLD pages to flash and predicts HOT pages
 * back into DRAM. Its value depends on a workload having a small hot set and a
 * large cold set (EDA signoff: ~15-30% hot per the MEXT EDA whitepaper). GAPBS
 * PageRank/BFS sweep the whole graph (≈100% hot) and defeat this by construction.
 *
 * This workload allocates a large region and issues accesses with a configurable
 * HOT fraction: HOT_FRAC of pages receive HOT_WEIGHT of all accesses. That models
 * the "small hot working set over a big cold dataset" pattern MEXT targets.
 *
 * Metric: reports total accesses, wall time, and effective throughput (accesses/s).
 * Compare baseline (all-DRAM) vs MEXT 50/50 — MEXT should track baseline closely
 * because the hot set stays resident and predicted, unlike the GAPBS full-sweep.
 *
 * Build:  gcc -O3 -fopenmp -o zipf_mem zipf_mem.c
 * Usage:  ./zipf_mem <total_GB> <hot_frac 0..1> <hot_weight 0..1> <accesses_millions> [threads]
 *   e.g.  ./zipf_mem 520 0.20 0.80 4000 64
 *         -> 520GB region, 20% of pages hot, 80% of accesses hit hot pages,
 *            4 billion accesses, 64 threads.
 *
 * NOTE: This is FAE-lab tooling, not a MEXT deliverable. It is a synthetic proxy;
 * the gold standard remains a real signoff/STA tool. Access is READ+WRITE touch of
 * one cacheline per page hit so pages genuinely resident-fault.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
#include <omp.h>

#define PAGE 4096UL

/* xorshift128+ per-thread PRNG — fast, no locks, no Math.random dependency */
static inline uint64_t xnext(uint64_t *s) {
    uint64_t x = s[0]; const uint64_t y = s[1];
    s[0] = y; x ^= x << 23; s[1] = x ^ y ^ (x >> 17) ^ (y >> 26);
    return s[1] + y;
}

int main(int argc, char **argv) {
    if (argc < 5) {
        fprintf(stderr,
          "usage: %s <total_GB> <hot_frac> <hot_weight> <accesses_millions> [threads]\n",
          argv[0]);
        return 2;
    }
    double total_gb    = atof(argv[1]);
    double hot_frac    = atof(argv[2]);      /* fraction of pages that are hot */
    double hot_weight  = atof(argv[3]);      /* fraction of accesses to hot pages */
    uint64_t accesses  = (uint64_t)(atof(argv[4]) * 1e6);
    int threads        = (argc > 5) ? atoi(argv[5]) : omp_get_max_threads();

    uint64_t bytes  = (uint64_t)(total_gb * (1UL<<30));
    uint64_t npages = bytes / PAGE;
    uint64_t hot_pages = (uint64_t)(npages * hot_frac);
    if (hot_pages == 0) hot_pages = 1;

    fprintf(stderr, "Allocating %.1f GB (%lu pages)...\n", total_gb, npages);
    /* Use a plain malloc + touch so pages are anonymous and MEXT-managed */
    char *region = (char*)malloc(bytes);
    if (!region) { perror("malloc"); return 1; }

    /* First-touch initialize so every page is resident/allocated up front,
       parallelized across NUMA-agnostic threads. */
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t p = 0; p < npages; p++) {
        region[p*PAGE] = (char)(p & 0xFF);
    }
    fprintf(stderr, "Init done. Running %lu accesses on %d threads "
                    "(hot_frac=%.2f hot_weight=%.2f)...\n",
            accesses, threads, hot_frac, hot_weight);

    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);

    volatile uint64_t sink = 0;
    #pragma omp parallel num_threads(threads) reduction(+:sink)
    {
        uint64_t seed[2];
        seed[0] = 0x9e3779b97f4a7c15UL ^ (0x1234567UL * (omp_get_thread_num()+1));
        seed[1] = 0xbf58476d1ce4e5b9UL + (0x9abcdefUL * (omp_get_thread_num()+1));
        uint64_t hw = (uint64_t)(hot_weight * (double)UINT64_MAX);

        #pragma omp for schedule(static)
        for (uint64_t i = 0; i < accesses; i++) {
            uint64_t r = xnext(seed);
            uint64_t page;
            if (r < hw) {
                /* hot access: land in the hot page band [0, hot_pages) */
                page = xnext(seed) % hot_pages;
            } else {
                /* cold access: land in the cold band [hot_pages, npages) */
                uint64_t cold = npages - hot_pages;
                page = hot_pages + (xnext(seed) % (cold ? cold : 1));
            }
            char *pp = region + page*PAGE;
            sink += (uint64_t)(unsigned char)pp[0];   /* read */
            pp[0] = (char)(sink & 0xFF);               /* write (dirties page) */
        }
    }

    clock_gettime(CLOCK_MONOTONIC, &t1);
    double secs = (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec)/1e9;
    double aps  = accesses / secs;

    printf("zipf_mem: total_GB=%.1f hot_frac=%.2f hot_weight=%.2f "
           "accesses=%lu threads=%d time_s=%.2f accesses_per_s=%.0f sink=%lu\n",
           total_gb, hot_frac, hot_weight, accesses, threads, secs, aps, (uint64_t)sink);
    free(region);
    return 0;
}
