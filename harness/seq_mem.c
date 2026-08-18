/*
 * seq_mem.c — PREDICTABLE-access memory workload (proper MEXT proxy).
 *
 * WHY the previous zipf_mem.c failed (331x slower on MEXT): it made 20% of pages
 * "hot" but accessed the cold region PURELY RANDOMLY. MEXT works by PREDICTING
 * which offloaded pages will soon be needed and prefetching them into DRAM ahead
 * of use. Random access is unpredictable => every cold hit is an un-prefetchable
 * flash read => predictor is useless. Skew (hot/cold volume) is necessary but not
 * sufficient; the pattern must also be LEARNABLE.
 *
 * This workload models real memory-bound apps (incl. EDA sweeps): a small HOT
 * working set accessed repeatedly, PLUS large SEQUENTIAL/STRIDED sweeps over the
 * cold region. Sequential sweeps are exactly what a prefetcher (MEXT's predictor)
 * can learn: "after cold page N, page N+1..N+k will be needed" — so MEXT can stage
 * the next pages into DRAM before the app asks, hiding flash latency.
 *
 * Structure of one "iteration":
 *   - PASS over the whole region in order (stride S), touching each page once
 *     (the predictable cold sweep). This dominates footprint + is prefetchable.
 *   - Between cold pages, do HOT_REVISITS touches of the hot working set
 *     (models reuse of active data structures).
 *  Repeat for ITERS iterations (gives MEXT's engine time to learn + adapt).
 *
 * Build:  gcc -O3 -fopenmp -o seq_mem seq_mem.c
 * Usage:  ./seq_mem <total_GB> <hot_GB> <iters> [threads] [hot_revisits]
 *   e.g.  ./seq_mem 520 96 4 64 8
 *         520GB region, 96GB hot set, 4 sweep iterations, 64 threads,
 *         8 hot-set touches per cold page.
 *
 * Metric: reports total bytes swept, wall time, effective GB/s. Compare baseline
 * (all-DRAM) vs MEXT 50/50. If MEXT's predictor tracks the sequential sweep, the
 * MEXT run should land MUCH closer to baseline than the random workload did.
 *
 * FAE-lab tooling; synthetic proxy. Gold standard remains a real STA/signoff tool.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
#include <omp.h>

#define PAGE 4096UL

static inline uint64_t xnext(uint64_t *s){
    uint64_t x=s[0]; const uint64_t y=s[1];
    s[0]=y; x^=x<<23; s[1]=x^y^(x>>17)^(y>>26); return s[1]+y;
}

int main(int argc, char **argv){
    if (argc < 4){
        fprintf(stderr,"usage: %s <total_GB> <hot_GB> <iters> [threads] [hot_revisits]\n",argv[0]);
        return 2;
    }
    double total_gb = atof(argv[1]);
    double hot_gb   = atof(argv[2]);
    int    iters    = atoi(argv[3]);
    int    threads  = (argc>4)? atoi(argv[4]) : omp_get_max_threads();
    int    revisits = (argc>5)? atoi(argv[5]) : 8;

    uint64_t bytes    = (uint64_t)(total_gb*(1UL<<30));
    uint64_t npages   = bytes/PAGE;
    uint64_t hot_pages= (uint64_t)((hot_gb*(1UL<<30))/PAGE);
    if (hot_pages==0) hot_pages=1;
    if (hot_pages>npages) hot_pages=npages;

    fprintf(stderr,"Allocating %.1f GB (%lu pages), hot set %.1f GB (%lu pages)...\n",
            total_gb,npages,hot_gb,hot_pages);
    char *region=(char*)malloc(bytes);
    if(!region){perror("malloc");return 1;}

    /* first-touch init in parallel so all pages are allocated */
    #pragma omp parallel for num_threads(threads) schedule(static)
    for(uint64_t p=0;p<npages;p++) region[p*PAGE]=(char)(p&0xFF);

    fprintf(stderr,"Init done. %d iterations of sequential sweep + hot revisits on %d threads...\n",
            iters,threads);

    struct timespec t0,t1; clock_gettime(CLOCK_MONOTONIC,&t0);
    volatile uint64_t sink=0;

    /* Cold pages start after the hot band. Hot band = [0, hot_pages). */
    uint64_t cold_start = hot_pages;
    uint64_t cold_pages = npages - hot_pages;

    for(int it=0; it<iters; it++){
        /* SEQUENTIAL sweep over the cold region — the predictable pattern.
           Parallel chunks are each internally sequential (still strided-forward),
           which MEXT can prefetch per-thread. */
        #pragma omp parallel num_threads(threads) reduction(+:sink)
        {
            uint64_t seed[2];
            seed[0]=0x9e3779b97f4a7c15UL ^ (0x1234567UL*(omp_get_thread_num()+1+it));
            seed[1]=0xbf58476d1ce4e5b9UL + (0x9abcdefUL*(omp_get_thread_num()+1+it));

            #pragma omp for schedule(static)
            for(uint64_t c=0; c<cold_pages; c++){
                uint64_t page = cold_start + c;          /* forward sequential */
                char *pp = region + page*PAGE;
                sink += (unsigned char)pp[0];            /* read cold page (prefetchable) */
                pp[0] = (char)(sink & 0xFF);             /* write (dirties) */

                /* revisit the HOT working set a few times (stays resident in DRAM) */
                for(int h=0; h<revisits; h++){
                    uint64_t hp = xnext(seed) % hot_pages;
                    char *hh = region + hp*PAGE;
                    sink += (unsigned char)hh[0];
                    hh[0] = (char)(sink & 0xFF);
                }
            }
        }
        fprintf(stderr,"  iter %d/%d done\n",it+1,iters);
    }

    clock_gettime(CLOCK_MONOTONIC,&t1);
    double secs=(t1.tv_sec-t0.tv_sec)+(t1.tv_nsec-t0.tv_nsec)/1e9;
    /* effective cold bytes swept = cold_pages * PAGE * iters */
    double cold_bytes=(double)cold_pages*PAGE*iters;
    double gbps=(cold_bytes/(1UL<<30))/secs;

    printf("seq_mem: total_GB=%.1f hot_GB=%.1f iters=%d threads=%d revisits=%d "
           "time_s=%.2f cold_sweep_GBps=%.2f sink=%lu\n",
           total_gb,hot_gb,iters,threads,revisits,secs,gbps,(uint64_t)sink);
    free(region);
    return 0;
}
