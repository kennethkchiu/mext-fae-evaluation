/*
 * compute_mem.c — COMPUTE-bound workload with a hot set + rarely-touched cold
 * region. This is the pattern MEXT Predictive Memory actually accelerates.
 *
 * WHY the 3 prior synthetics failed:
 *   - GAPBS / zipf / seq were all MEMORY-BANDWIDTH or LATENCY bound with ~zero
 *     compute. Tiering can't help when you must stream every cold byte through
 *     slow flash and there's no compute to hide the latency behind.
 *
 * The MEXT-favorable pattern (from the EDA whitepaper: multi-HOUR compute-heavy
 * signoff jobs where only 15-30% of pages are hot):
 *   1. A HOT working set that fits in the REDUCED DRAM (stays resident).
 *   2. A large COLD region that is present but touched RARELY.
 *   3. The app is COMPUTE-bound on the hot set, so the occasional cold-page
 *      fetch from flash is amortized/hidden behind arithmetic.
 *
 * This program does exactly that:
 *   - Each access picks a page: (1-COLD_PCT) of the time from the HOT band,
 *     COLD_PCT of the time from the cold region.
 *   - For EACH access it runs FLOPS_PER_ACCESS fused-multiply-adds seeded by the
 *     page's bytes (real work, not optimizable away).
 * With high FLOPS_PER_ACCESS the runtime is dominated by compute, so baseline
 * (all-DRAM) and MEXT 50/50 should land CLOSE — demonstrating "same performance,
 * half the DRAM." Lower FLOPS_PER_ACCESS shifts it back toward memory-bound (a
 * useful knob to SHOW where MEXT stops helping).
 *
 * Build:  gcc -O3 -march=native -fopenmp -o compute_mem compute_mem.c -lm
 * Usage:  ./compute_mem <total_GB> <hot_GB> <cold_pct> <accesses_M> <flops> [threads]
 *   e.g.  ./compute_mem 520 96 1.0 2000 4000 64
 *         520GB region, 96GB hot, 1% accesses to cold, 2B accesses,
 *         4000 FLOPs/access, 64 threads.
 *
 * FAE-lab tooling; synthetic proxy. Gold standard remains a real STA/signoff tool.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <math.h>
#include <time.h>
#include <omp.h>

#define PAGE 4096UL

static inline uint64_t xnext(uint64_t *s){
    uint64_t x=s[0]; const uint64_t y=s[1];
    s[0]=y; x^=x<<23; s[1]=x^y^(x>>17)^(y>>26); return s[1]+y;
}

int main(int argc, char **argv){
    if (argc < 6){
        fprintf(stderr,"usage: %s <total_GB> <hot_GB> <cold_pct> <accesses_M> <flops_per_access> [threads]\n",argv[0]);
        return 2;
    }
    double   total_gb = atof(argv[1]);
    double   hot_gb   = atof(argv[2]);
    double   cold_pct = atof(argv[3]);          /* percent of accesses to cold, e.g. 1.0 */
    uint64_t accesses = (uint64_t)(atof(argv[4])*1e6);
    int      flops    = atoi(argv[5]);
    int      threads  = (argc>6)? atoi(argv[6]) : omp_get_max_threads();

    uint64_t bytes    = (uint64_t)(total_gb*(1UL<<30));
    uint64_t npages   = bytes/PAGE;
    uint64_t hot_pages= (uint64_t)((hot_gb*(1UL<<30))/PAGE);
    if(hot_pages==0) hot_pages=1; if(hot_pages>npages) hot_pages=npages;
    uint64_t cold_start=hot_pages, cold_pages=npages-hot_pages;
    uint64_t cold_thresh=(uint64_t)((cold_pct/100.0)*(double)UINT64_MAX);

    fprintf(stderr,"Allocating %.1f GB (%lu pages); hot %.1f GB; cold_pct=%.2f; %d FLOPs/acc...\n",
            total_gb,npages,hot_gb,cold_pct,flops);
    char *region=(char*)malloc(bytes);
    if(!region){perror("malloc");return 1;}
    #pragma omp parallel for num_threads(threads) schedule(static)
    for(uint64_t p=0;p<npages;p++) region[p*PAGE]=(char)(p&0xFF);

    fprintf(stderr,"Init done. %lu accesses x %d FLOPs on %d threads...\n",accesses,flops,threads);
    struct timespec t0,t1; clock_gettime(CLOCK_MONOTONIC,&t0);
    double gsink=0.0; uint64_t cold_hits=0;

    #pragma omp parallel num_threads(threads) reduction(+:gsink) reduction(+:cold_hits)
    {
        uint64_t seed[2];
        seed[0]=0x9e3779b97f4a7c15UL ^ (0x1234567UL*(omp_get_thread_num()+1));
        seed[1]=0xbf58476d1ce4e5b9UL + (0x9abcdefUL*(omp_get_thread_num()+1));
        double acc=0.0;
        #pragma omp for schedule(static)
        for(uint64_t i=0;i<accesses;i++){
            uint64_t r=xnext(seed);
            uint64_t page;
            if(r < cold_thresh && cold_pages>0){ page=cold_start+(xnext(seed)%cold_pages); cold_hits++; }
            else                               { page=xnext(seed)%hot_pages; }
            /* touch the page (fault it in if offloaded) */
            double v=(double)(unsigned char)region[page*PAGE] + 1.0;
            /* HEAVY compute seeded by the value — this is what hides flash latency */
            for(int f=0; f<flops; f++){
                v = fma(v, 1.0000001, 0.0000001);   /* fused multiply-add, not optimizable */
                v = v - floor(v*0.5)*2.0;           /* keep bounded */
            }
            acc += v;
            region[page*PAGE]=(char)((uint64_t)v & 0xFF);  /* write back (dirty) */
        }
        gsink+=acc;
    }

    clock_gettime(CLOCK_MONOTONIC,&t1);
    double secs=(t1.tv_sec-t0.tv_sec)+(t1.tv_nsec-t0.tv_nsec)/1e9;
    double aps=accesses/secs;
    double gflops=((double)accesses*flops*2.0)/1e9/secs;  /* 2 flops per fma+sub approx */
    printf("compute_mem: total_GB=%.1f hot_GB=%.1f cold_pct=%.2f accesses=%lu flops=%d "
           "threads=%d time_s=%.2f accesses_per_s=%.0f est_GFLOPS=%.1f cold_hits=%lu sink=%.3f\n",
           total_gb,hot_gb,cold_pct,accesses,flops,threads,secs,aps,gflops,cold_hits,gsink);
    free(region);
    return 0;
}
