/*
 * formality_mem.c — a formal equivalence checking workload for MEXT A/B testing.
 *
 * MODELS: Synopsys Formality (Cadence Conformal, Siemens FormalPro are the same
 * shape). AMD's measured config: 15 GB/job x 48 jobs = 720 GB aggregate.
 * AMD lists the levers as "Frequency, L3 size", affinity "Distributed".
 *
 * WHY THIS IS THE BEST STRUCTURAL FIT IN AMD'S TABLE
 *   Equivalence checking matches compare points (registers, primary outputs)
 *   and proves the logic cone feeding each one. Once a cone is PROVEN
 *   EQUIVALENT it is never revisited. So the verified fraction of the design
 *   grows monotonically and goes permanently cold — a textbook MEXT case:
 *   a large, GROWING, genuinely cold region, retired in sequential order.
 *
 * WHAT THE REAL TOOL DOES
 *   1. Read two designs (reference RTL, implementation gate netlist) and build
 *      a logic cone per compare point in each.
 *   2. Match compare points between the designs by name and structure.
 *   3. Per matched point: extract both cones, canonicalise (BDD/AIG), prove
 *      equivalence. Hard cones escalate to a SAT solver.
 *   4. Failing points produce counterexamples; passing points retire forever.
 *
 * MEMORY SHAPE — the three MEXT conditions, honestly assessed
 *   1. Hot set fits reduced DRAM?  YES — only the cones under active comparison
 *      plus the BDD pool are live. That is a small window.
 *   2. Genuinely cold region?      YES, and it GROWS. Retired cone pairs are
 *      resident but never touched again.
 *   3. Cold access has structure?  YES — points are processed in order, so the
 *      cold region grows as a contiguous sweep.
 *   All three hold. Predicted GOOD.
 *
 * Memory layout mirrors a real Formality run:
 *   CONE_REF / CONE_IMP : per-compare-point cone storage for both designs.
 *                         Once proven, BOTH go cold forever. THE COLD TIER.
 *   BDD_POOL            : canonical-form working memory. Small, very hot, reused.
 *   MATCH               : compare-point matching table, scanned once up front.
 *
 * A few percent of points are "hard" and cost far more BDD work. This is real —
 * most compare points are trivial and a handful dominate runtime.
 *
 * Build:  gcc -O3 -march=native -fopenmp -o formality_mem formality_mem.c -lm
 * Usage:  ./formality_mem <total_GB> <points_M> <hard_pct> [threads] [bdd_iters]
 *   e.g.  ./formality_mem 410 20 3 64 700
 *
 * FAE-lab tooling: a proxy for Formality, not a substitute.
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

/* Per-compare-point bookkeeping. Tiny; the cones themselves are the bulk. */
typedef struct {
    uint32_t ref_cone, imp_cone;   /* cone slot indices in each design */
    uint32_t inputs;               /* cone support size — drives BDD cost */
    uint8_t  hard, proven;
} cpoint_t;

static inline uint64_t xnext(uint64_t *s){
    uint64_t x=s[0]; const uint64_t y=s[1];
    s[0]=y; x^=x<<23; s[1]=x^y^(x>>17)^(y>>26); return s[1]+y;
}

int main(int argc, char **argv){
    if (argc < 4){
        fprintf(stderr,
          "usage: %s <total_GB> <points_M> <hard_pct> [threads] [bdd_iters]\n"
          "  total_GB  : whole verification footprint (both designs' cones)\n"
          "  points_M  : compare points in millions\n"
          "  hard_pct  : percent of points needing SAT escalation (e.g. 3)\n"
          "  bdd_iters : canonicalisation work per hard point (default 700)\n",
          argv[0]);
        return 2;
    }
    double   total_gb  = atof(argv[1]);
    uint64_t npoints   = (uint64_t)(atof(argv[2]) * 1e6);
    double   hard_pct  = atof(argv[3]);
    int      threads   = (argc > 4) ? atoi(argv[4]) : omp_get_max_threads();
    int      bdd_iters = (argc > 5) ? atoi(argv[5]) : 700;

    if (npoints < 1000 || bdd_iters < 1) {
        fprintf(stderr, "points_M and bdd_iters must be positive\n"); return 2;
    }
    if (hard_pct < 0.0) hard_pct = 0.0;
    if (hard_pct > 100.0) hard_pct = 100.0;

    uint64_t total_bytes = (uint64_t)(total_gb * (1UL<<30));
    uint64_t pt_bytes    = npoints * sizeof(cpoint_t);
    /* The BDD pool is deliberately small — a few GB of working set is what
       makes this shape tierable at all. */
    uint64_t bdd_bytes   = 2UL<<30;
    if (pt_bytes + bdd_bytes >= total_bytes) {
        fprintf(stderr, "compare points (%.1f GB) + BDD pool exceed the footprint (%.1f GB)\n",
                pt_bytes/1073741824.0, total_gb);
        return 2;
    }

    /* Everything else is cone storage, split between the two designs. */
    uint64_t cone_total = total_bytes - pt_bytes - bdd_bytes;
    uint64_t cone_each  = cone_total / 2;
    uint64_t cone_stride = (cone_each / npoints / PAGE) * PAGE;
    if (cone_stride == 0) cone_stride = PAGE;
    uint64_t cone_slots = cone_each / cone_stride;
    if (cone_slots == 0) { fprintf(stderr, "footprint too small for cones\n"); return 2; }

    uint64_t bdd_pages = bdd_bytes / PAGE;

    fprintf(stderr,
        "Formality equivalence: %.1f GB total | %.1f M compare points | "
        "cones %.1f GB x2 (%lu B/cone) | BDD pool %.1f GB\n"
        "hard=%.1f%% bdd_iters=%d threads=%d\n",
        total_gb, npoints/1e6, cone_each/1073741824.0,
        (unsigned long)cone_stride, bdd_bytes/1073741824.0,
        hard_pct, bdd_iters, threads);

    cpoint_t *pts  = (cpoint_t*)malloc(pt_bytes);
    char     *cref = (char*)malloc(cone_each);
    char     *cimp = (char*)malloc(cone_each);
    float    *bdd  = (float*)malloc(bdd_bytes);
    if (!pts || !cref || !cimp || !bdd) { perror("malloc"); return 1; }

    /* ---- build the compare-point list ---------------------------------- */
    fprintf(stderr, "Matching compare points...\n");
    uint64_t hard_mod = (hard_pct > 0.0) ? (uint64_t)(100.0 / hard_pct) : 0;
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t i = 0; i < npoints; i++) {
        uint64_t seed[2] = { 0x9e3779b97f4a7c15UL ^ i, 0xbf58476d1ce4e5b9UL + i };
        /* Matched points map to nearby cone slots in both designs — synthesis
           preserves rough ordering, so this locality is realistic. */
        uint64_t slot = i % cone_slots;
        pts[i].ref_cone = (uint32_t)slot;
        pts[i].imp_cone = (uint32_t)((slot + (xnext(seed) % 8)) % cone_slots);
        pts[i].inputs   = 4 + (uint32_t)(xnext(seed) % 28);
        pts[i].hard     = (hard_mod && (i % hard_mod) == 0) ? 1 : 0;
        pts[i].proven   = 0;
    }
    /* First-touch every region so the whole footprint is genuinely resident. */
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t p = 0; p < cone_each / PAGE; p++) {
        cref[p*PAGE] = (char)(p & 0xFF);
        cimp[p*PAGE] = (char)(p & 0xFF);
    }
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t p = 0; p < bdd_pages; p++) bdd[p*PAGE/sizeof(float)] = 1.0f;

    fprintf(stderr, "Proving %.1f M compare points...\n", npoints/1e6);

    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    double sink = 0.0;
    uint64_t cold_touches = 0, proven = 0, sat_calls = 0;

    /* Points are proven in order. Everything BEHIND the cursor is retired and
       goes permanently cold — that growing cold region is the whole reason
       this shape suits MEXT. */
    const uint64_t CHUNK = 4096;
    for (uint64_t base = 0; base < npoints; base += CHUNK) {
        uint64_t end = base + CHUNK; if (end > npoints) end = npoints;
        double csink = 0.0; uint64_t ctouch = 0, csat = 0;

        #pragma omp parallel for num_threads(threads) schedule(dynamic, 64) \
                reduction(+:csink) reduction(+:ctouch) reduction(+:csat)
        for (uint64_t i = base; i < end; i++) {
            cpoint_t *cp = &pts[i];

            /* Extract both cones — the ONLY time these pages are touched. */
            char *rp = cref + (uint64_t)cp->ref_cone * cone_stride;
            char *ip = cimp + (uint64_t)cp->imp_cone * cone_stride;
            float acc = (float)(unsigned char)rp[0] + (float)(unsigned char)ip[0];
            ctouch += 2;

            /* Canonicalise into the BDD pool. Hot, reused across points. */
            uint64_t slot = (i * 64) % (bdd_bytes / sizeof(float) - 64);
            int work = cp->hard ? bdd_iters : (int)cp->inputs;
            for (int k = 0; k < work; k++) {
                float x = bdd[slot + (k & 63)];
                x = fmaf(x, 1.0001f, acc * 1e-6f);
                bdd[slot + (k & 63)] = x;
                acc += x * 1e-3f;
            }
            if (cp->hard) csat++;

            /* Retire: mark proven. The cone pages are now cold forever. */
            cp->proven = 1;
            rp[0] = (char)(i & 0xFF);              /* proof annotation */
            csink += acc;
        }
        sink += csink; cold_touches += ctouch; proven += (end - base); sat_calls += csat;

        if ((base / CHUNK) % 64 == 0)
            fprintf(stderr, "  proven %.1f M / %.1f M (%.0f%% retired, cold)\n",
                    proven/1e6, npoints/1e6, 100.0 * proven / npoints);
    }

    clock_gettime(CLOCK_MONOTONIC, &t1);
    double secs = (t1.tv_sec-t0.tv_sec) + (t1.tv_nsec-t0.tv_nsec)/1e9;
    double pps  = (double)proven / secs;
    double f    = cold_touches / secs;

    printf("formality_mem: total_GB=%.1f points_M=%.1f hard_pct=%.1f threads=%d "
           "time_s=%.2f points_per_s=%.0f sat_calls=%lu cold_touches=%lu "
           "cold_fault_rate=%.0f cold_demand_GBps=%.4f sink=%.3f\n",
           total_gb, npoints/1e6, hard_pct, threads,
           secs, pps, (unsigned long)sat_calls, (unsigned long)cold_touches,
           f, f*PAGE/1e9, sink);

    free(pts); free(cref); free(cimp); free(bdd);
    return 0;
}
