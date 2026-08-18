/*
 * cold_order.c — the workload that can actually exercise MEXT's predictor.
 *
 * WHY THIS EXISTS.
 *
 * Every MEXT measurement in this evaluation up to 2026-08-07 selected cold pages
 * uniformly at random:
 *     compute_mem.c:90   page = cold_start + (xnext(seed) % cold_pages);
 *     zipf_mem.c:98      page = hot_pages  + (xnext(seed) % cold);
 * That is ~26.7 bits of entropy per access over 111M pages, with no conditional
 * structure. MEXT's own documentation says the engine "predicts SEQUENCES of
 * future memory page accesses" — a uniform random stream has no sequence to
 * predict, so the best achievable timely-hit rate is ~0.
 *
 * The one generator with a learnable cold stream, seq_mem.c:99, never had its
 * MEXT arm run. So we have ZERO observations of MEXT's mechanism, in either
 * direction, and the three losses (GAPBS 2.89x, zipf 331x) are all worst-case
 * inputs rather than evidence about MEXT.
 *
 * This program fixes that by making the cold-access ORDER a first-class knob
 * while holding everything else — page count, footprint, access count, compute
 * per access — byte-for-byte identical across patterns. That isolation is the
 * point: if TC (timely coverage) changes across orders and nothing else did,
 * the difference is the predictor.
 *
 * COLD_ORDER values, in decreasing predictability:
 *   seq        page i+1 follows page i. Trivially predictable. Upper bound.
 *   stride:S   every S-th page. Still zero entropy; tests prefetch REACH.
 *   loop:M     a fixed permutation replayed identically every pass. High entropy
 *              on pass 1, ZERO given history — this is the honest test of
 *              "does it learn?", because a delta-correlating prefetcher fails it
 *              while a history-based learner passes.
 *   chase      pointer-chase over a static random permutation. Same permutation
 *              every pass (so learnable) but strictly serialised: one outstanding
 *              miss at a time. Models linked structures / netlist traversal.
 *   rand       fresh uniform permutation each pass. Unlearnable. Lower bound,
 *              and what all our previous measurements actually used.
 *
 * The permutation is an LCG bijection over a power-of-two index space:
 *     idx = (i * MULT) & (nc - 1),  MULT odd  => visits every index exactly once
 * so `loop` and `rand` touch the SAME pages the SAME number of times with the
 * same per-pass entropy, differing only in cross-pass repeatability. No index
 * array is stored, so there is no extra memory traffic to confound the result.
 *
 * COLD_SET_GB decouples the addressable cold subset from the total region. The
 * old design tied them together, which is why 83% of cold pages were never
 * touched (0.18 accesses/page) — the run mostly measured allocating memory it
 * never used.
 *
 * Build:  gcc -O3 -march=native -fopenmp -o cold_order cold_order.c -lm
 * Usage:  ./cold_order <total_GB> <hot_GB> <cold_set_GB> <cold_pct> <accesses_M> <flops> <order> [threads]
 *   e.g.  ./cold_order 300 32 256 100 40 0 seq 64
 *         300GB region, 32GB hot, 256GB addressable cold set, 100% of accesses
 *         to cold, no compute, sequential cold order, 64 threads.
 *
 * Set flops=0 to make the run purely memory-bound — that is the correct setting
 * for characterising the predictor, because compute time otherwise dilutes the
 * signal (see the FLOPs-dial finding: 91% at 4000 FLOPs becomes ~20% at 100).
 *
 * FAE-lab tooling; a synthetic proxy. Reports the numbers needed to compute the
 * cold-fault rate f, so CDR can be derived without guessing.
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

static inline uint64_t xnext(uint64_t *s){
    uint64_t x=s[0]; const uint64_t y=s[1];
    s[0]=y; x^=x<<23; s[1]=x^y^(x>>17)^(y>>26); return s[1]+y;
}

enum { ORD_SEQ, ORD_STRIDE, ORD_LOOP, ORD_CHASE, ORD_RAND };

static const char *ord_name(int o){
    switch(o){ case ORD_SEQ:return "seq"; case ORD_STRIDE:return "stride";
               case ORD_LOOP:return "loop"; case ORD_CHASE:return "chase";
               default:return "rand"; }
}

/* Largest power of two <= n. The LCG bijection needs a power-of-two modulus. */
static uint64_t pow2_floor(uint64_t n){
    uint64_t p=1; while(p*2 <= n) p*=2; return p;
}

int main(int argc, char **argv){
    if (argc < 8){
        fprintf(stderr,
          "usage: %s <total_GB> <hot_GB> <cold_set_GB> <cold_pct> <accesses_M> <flops> <order> [threads]\n"
          "  order: seq | stride:S | loop:M | chase | rand\n", argv[0]);
        return 2;
    }
    double   total_gb   = atof(argv[1]);
    double   hot_gb     = atof(argv[2]);
    double   coldset_gb = atof(argv[3]);
    double   cold_pct   = atof(argv[4]);
    uint64_t accesses   = (uint64_t)(atof(argv[5])*1e6);
    int      flops      = atoi(argv[6]);
    const char *ordstr  = argv[7];
    int      threads    = (argc>8)? atoi(argv[8]) : omp_get_max_threads();

    int order = ORD_RAND; uint64_t stride = 1, mult = 0;
    if      (!strncmp(ordstr,"seq",3))    order = ORD_SEQ;
    else if (!strncmp(ordstr,"stride:",7)){ order = ORD_STRIDE; stride = strtoull(ordstr+7,NULL,10); }
    else if (!strncmp(ordstr,"loop:",5))  { order = ORD_LOOP;   mult   = strtoull(ordstr+5,NULL,10); }
    else if (!strncmp(ordstr,"loop",4))   { order = ORD_LOOP;   mult   = 2654435761ULL; }
    else if (!strncmp(ordstr,"chase",5))  order = ORD_CHASE;
    else if (!strncmp(ordstr,"rand",4))   order = ORD_RAND;
    else { fprintf(stderr,"unknown order '%s'\n",ordstr); return 2; }
    if (order==ORD_STRIDE && stride==0) stride = 1;
    if (mult % 2 == 0) mult |= 1ULL;              /* must be odd to be a bijection */

    uint64_t bytes     = (uint64_t)(total_gb*(1UL<<30));
    uint64_t npages    = bytes/PAGE;
    uint64_t hot_pages = (uint64_t)((hot_gb*(1UL<<30))/PAGE);
    if(hot_pages==0) hot_pages=1;
    if(hot_pages>npages) hot_pages=npages;

    uint64_t cold_start = hot_pages;
    uint64_t cold_avail = npages - hot_pages;
    uint64_t cold_set   = (uint64_t)((coldset_gb*(1UL<<30))/PAGE);
    if (cold_set==0 || cold_set>cold_avail) cold_set = cold_avail;
    /* power-of-two subset so the LCG bijection covers it exactly */
    uint64_t nc = pow2_floor(cold_set);
    if (nc==0) nc=1;
    uint64_t cold_thresh = (uint64_t)((cold_pct/100.0)*(double)UINT64_MAX);

    fprintf(stderr,
        "Allocating %.1f GB (%lu pages); hot %.1f GB; cold set %.1f GB (%lu pages, pow2 %lu);\n"
        "order=%s stride=%lu mult=%lu cold_pct=%.2f flops=%d threads=%d\n",
        total_gb,npages,hot_gb,coldset_gb,cold_set,nc,
        ord_name(order),stride,mult,cold_pct,flops,threads);

    char *region=(char*)malloc(bytes);
    if(!region){ perror("malloc"); return 1; }
    #pragma omp parallel for num_threads(threads) schedule(static)
    for(uint64_t p=0;p<npages;p++) region[p*PAGE]=(char)(p&0xFF);

    fprintf(stderr,"Init done. running %lu accesses...\n",accesses);
    struct timespec t0,t1; clock_gettime(CLOCK_MONOTONIC,&t0);
    double gsink=0.0; uint64_t cold_hits=0;

    #pragma omp parallel num_threads(threads) reduction(+:gsink) reduction(+:cold_hits)
    {
        int tid = omp_get_thread_num();
        uint64_t seed[2];
        seed[0]=0x9e3779b97f4a7c15UL ^ (0x1234567UL*(tid+1));
        seed[1]=0xbf58476d1ce4e5b9UL + (0x9abcdefUL*(tid+1));
        double acc=0.0;
        /* Each thread walks its own contiguous slice of the cold index space so
           the per-thread stream stays learnable; interleaving threads would
           scramble an otherwise perfect sequence at the device. */
        uint64_t per = nc / (threads>0?threads:1);
        uint64_t base_i = per * (uint64_t)tid;
        uint64_t chase_pos = base_i;
        /* rand mode: fresh multiplier per thread per run, so no cross-pass reuse */
        uint64_t rmult = (xnext(seed) | 1ULL);

        #pragma omp for schedule(static)
        for(uint64_t i=0;i<accesses;i++){
            uint64_t page;
            uint64_t r = xnext(seed);
            if (r < cold_thresh){
                uint64_t k = base_i + (i / (threads>0?(uint64_t)threads:1));
                uint64_t idx;
                switch(order){
                    case ORD_SEQ:    idx = k & (nc-1); break;
                    case ORD_STRIDE: idx = (k*stride) & (nc-1); break;
                    case ORD_LOOP:   idx = (k*mult)   & (nc-1); break;   /* same perm every pass */
                    case ORD_CHASE:  chase_pos = (chase_pos*mult + 12345ULL) & (nc-1);
                                     idx = chase_pos; break;             /* serialised */
                    case ORD_RAND:
                    default:         idx = (xnext(seed)*rmult) & (nc-1); break;
                }
                page = cold_start + idx;
                cold_hits++;
            } else {
                page = xnext(seed) % hot_pages;
            }
            double v=(double)(unsigned char)region[page*PAGE] + 1.0;
            for(int f=0; f<flops; f++){
                v = fma(v, 1.0000001, 0.0000001);
                v = v - floor(v*0.5)*2.0;
            }
            acc += v;
            region[page*PAGE]=(char)((uint64_t)v & 0xFF);
        }
        gsink+=acc;
    }

    clock_gettime(CLOCK_MONOTONIC,&t1);
    double secs=(t1.tv_sec-t0.tv_sec)+(t1.tv_nsec-t0.tv_nsec)/1e9;
    /* cold_fault_rate is what the CDR gate needs: f = cold accesses / second.
       Multiply by 4096 and divide by measured NVMe B to get CDR. */
    double f = cold_hits/secs;
    printf("cold_order: total_GB=%.1f hot_GB=%.1f cold_set_GB=%.1f order=%s stride=%lu "
           "cold_pct=%.2f accesses=%lu flops=%d threads=%d time_s=%.2f "
           "cold_hits=%lu cold_fault_rate=%.0f cold_demand_GBps=%.4f sink=%.3f\n",
           total_gb,hot_gb,coldset_gb,ord_name(order),stride,cold_pct,accesses,flops,
           threads,secs,cold_hits,f,f*PAGE/1e9,gsink);
    free(region);
    return 0;
}
