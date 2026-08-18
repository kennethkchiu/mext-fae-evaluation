/*
 * vcs_mem.c — an RTL logic simulation workload for MEXT A/B testing.
 *
 * MODELS: Synopsys VCS (Cadence Xcelium, Siemens QuestaSim are the same shape).
 * AMD's measured config: 4.5 GB/job x 96 jobs = 432 GB aggregate — the machine
 * filled with independent single-threaded jobs. AMD lists the levers as
 * "L3 size, frequency, memory LATENCY and bandwidth".
 *
 * THIS WORKLOAD EXISTS TO SHOW MEXT LOSING. THAT IS THE POINT.
 *
 * WHY RTL SIMULATION IS A BAD FIT — two independent reasons
 *   1. AMD's own table lists memory LATENCY as a performance lever. An
 *      event-driven simulator chases pointers: each event's address depends on
 *      the value loaded by the previous event, so the out-of-order engine
 *      cannot hide the miss. Adding a flash tier adds latency to the exact
 *      thing the tool is most sensitive to.
 *   2. Per-job footprint is only 4.5 GB. Each job's working set fits DRAM
 *      easily even at half capacity, so there is no capacity problem to solve.
 *      The aggregate is large only because there are 96 jobs — and 96 x 4.5 GB
 *      of INDEPENDENT hot sets is not the same as one tierable 432 GB job.
 *
 *   The second reason is the subtle one and it generalises: a large AGGREGATE
 *   footprint made of many small independent jobs is not a MEXT opportunity.
 *   What matters is whether an individual job has a cold region.
 *
 * WHAT THE REAL TOOL DOES
 *   1. Elaborate the design into a signal net + process graph.
 *   2. Event-driven loop: pop the earliest event from the time wheel, evaluate
 *      the sensitive processes, schedule resulting events at future times.
 *   3. Delta cycles settle combinational logic before time advances.
 *   4. Optionally dump waveforms (VCD/FSDB).
 *
 * MEMORY SHAPE — the three MEXT conditions, honestly assessed
 *   1. Hot set fits reduced DRAM?  YES, trivially — but see reason 2 above.
 *   2. Genuinely cold region?      BARELY — only the VCD dump. The nets and
 *      fanout lists are chased continuously and unpredictably.
 *   3. Cold access has structure?  The VCD is sequential, but it is a small
 *      fraction of the footprint, so it cannot pay for the latency added
 *      everywhere else.
 *   Predicted AVOID — for latency, not capacity.
 *
 * Memory layout mirrors a real simulation:
 *   NETS   : current + previous signal values. POINTER-CHASED via fanout lists.
 *   FANOUT : per-net list of sensitive processes. Chased constantly.
 *   WHEEL  : time wheel of pending events. Hot, churns constantly.
 *   VCD    : waveform dump — append-only, the one cold region.
 *
 * Build:  gcc -O3 -march=native -fopenmp -o vcs_mem vcs_mem.c -lm
 * Usage:  ./vcs_mem <total_GB> <nets_M> <events_M> [threads] [jobs]
 *   e.g.  ./vcs_mem 410 30 2000 64 96
 *
 * `jobs` models the real deployment: many INDEPENDENT simulations sharing the
 * host, each with its own small hot set, rather than one large job.
 *
 * FAE-lab tooling: a proxy for VCS, not a substitute.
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
#define FANOUT 4                /* sensitive processes per net */

/* A signal net. The fanout indices are what make this a pointer chase. */
typedef struct {
    uint32_t val, prev;
    uint32_t fanout[FANOUT];
    uint32_t last_time;
    uint32_t pad;
} net_t;

static inline uint64_t xnext(uint64_t *s){
    uint64_t x=s[0]; const uint64_t y=s[1];
    s[0]=y; x^=x<<23; s[1]=x^y^(x>>17)^(y>>26); return s[1]+y;
}

int main(int argc, char **argv){
    if (argc < 4){
        fprintf(stderr,
          "usage: %s <total_GB> <nets_M> <events_M> [threads] [jobs]\n"
          "  total_GB  : aggregate footprint across all concurrent jobs\n"
          "  nets_M    : signal nets in millions (per host, split across jobs)\n"
          "  events_M  : simulation events in millions\n"
          "  jobs      : concurrent independent simulations (default 96)\n",
          argv[0]);
        return 2;
    }
    double   total_gb = atof(argv[1]);
    uint64_t nnets    = (uint64_t)(atof(argv[2]) * 1e6);
    uint64_t nevents  = (uint64_t)(atof(argv[3]) * 1e6);
    int      threads  = (argc > 4) ? atoi(argv[4]) : omp_get_max_threads();
    int      njobs    = (argc > 5) ? atoi(argv[5]) : 96;

    if (nnets < 1000 || nevents < 1000 || njobs < 1) {
        fprintf(stderr, "nets_M, events_M and jobs must be positive\n"); return 2;
    }

    uint64_t total_bytes = (uint64_t)(total_gb * (1UL<<30));
    uint64_t net_bytes   = nnets * sizeof(net_t);
    uint64_t wheel_ents  = 1UL<<22;
    uint64_t wheel_bytes = wheel_ents * sizeof(uint32_t);
    if (net_bytes + wheel_bytes >= total_bytes) {
        fprintf(stderr, "nets (%.1f GB) + wheel exceed the footprint (%.1f GB)\n",
                net_bytes/1073741824.0, total_gb);
        return 2;
    }
    uint64_t vcd_bytes = total_bytes - net_bytes - wheel_bytes;
    uint64_t vcd_pages = vcd_bytes / PAGE;
    if (vcd_pages == 0) { fprintf(stderr, "footprint too small for VCD\n"); return 2; }

    /* Each job owns a contiguous slice of the net array — independent hot sets,
       exactly as 96 separate VCS processes would behave. */
    uint64_t nets_per_job = nnets / (uint64_t)njobs;
    if (nets_per_job == 0) { fprintf(stderr, "too many jobs for this net count\n"); return 2; }

    fprintf(stderr,
        "VCS RTL simulation: %.1f GB total | %.1f M nets (%.1f GB) | "
        "VCD %.1f GB | %d concurrent jobs (%.2f M nets each)\n"
        "events=%.1f M threads=%d  -- NOTE: pointer-chase, latency-bound\n",
        total_gb, nnets/1e6, net_bytes/1073741824.0,
        vcd_bytes/1073741824.0, njobs, nets_per_job/1e6,
        nevents/1e6, threads);

    net_t    *nets  = (net_t*)malloc(net_bytes);
    uint32_t *wheel = (uint32_t*)malloc(wheel_bytes);
    char     *vcd   = (char*)malloc(vcd_bytes);
    if (!nets || !wheel || !vcd) { perror("malloc"); return 1; }

    /* ---- elaborate the design ------------------------------------------ */
    /* Fanout targets stay WITHIN a job's own net slice — a simulation never
       reaches into another process's memory. Inside a slice the targets are
       scattered, which is what makes the chase latency-bound. */
    fprintf(stderr, "Elaborating...\n");
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t i = 0; i < nnets; i++) {
        uint64_t seed[2] = { 0x9e3779b97f4a7c15UL ^ i, 0xbf58476d1ce4e5b9UL + i };
        uint64_t job  = i / nets_per_job; if (job >= (uint64_t)njobs) job = njobs - 1;
        uint64_t base = job * nets_per_job;
        uint64_t span = nets_per_job;
        nets[i].val = (uint32_t)(i & 1);
        nets[i].prev = 0;
        nets[i].last_time = 0;
        for (int f = 0; f < FANOUT; f++)
            nets[i].fanout[f] = (uint32_t)(base + (xnext(seed) % span));
    }
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t i = 0; i < wheel_ents; i++) wheel[i] = (uint32_t)(i & 0xFFFF);
    /* First-touch the VCD region so the whole footprint is resident. */
    #pragma omp parallel for num_threads(threads) schedule(static)
    for (uint64_t p = 0; p < vcd_pages; p++) vcd[p*PAGE] = (char)(p & 0xFF);

    fprintf(stderr, "Elaborated. Simulating %.1f M events...\n", nevents/1e6);

    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    double sink = 0.0;
    uint64_t cold_touches = 0, evals = 0;

    /* Each thread drives one job's event loop, as independent processes would.
       The chase is genuinely dependent: the next net's address comes from the
       value just loaded, so the miss cannot be overlapped. */
    uint64_t ev_per_job = nevents / (uint64_t)njobs + 1;
    double gsink = 0.0; uint64_t gtouch = 0, gevals = 0;

    #pragma omp parallel for num_threads(threads) schedule(dynamic, 1) \
            reduction(+:gsink) reduction(+:gtouch) reduction(+:gevals)
    for (int job = 0; job < njobs; job++) {
        uint64_t base = (uint64_t)job * nets_per_job;
        uint64_t cur  = base;                 /* current event's net */
        double  jsink = 0.0;
        uint64_t jtouch = 0, jevals = 0;

        for (uint64_t e = 0; e < ev_per_job; e++) {
            net_t *n = &nets[cur];

            /* Evaluate the sensitive processes: read the fanout list and the
               nets it points at. THE POINTER CHASE. */
            uint32_t acc = n->val;
            for (int f = 0; f < FANOUT; f++) {
                net_t *m = &nets[n->fanout[f]];
                acc ^= m->val + (m->prev << 1);
            }
            n->prev = n->val;
            n->val  = acc & 0xFF;
            n->last_time = (uint32_t)e;

            /* Schedule into the time wheel — hot, churns constantly. */
            uint64_t w = (e + acc) & (wheel_ents - 1);
            wheel[w] = (uint32_t)(cur & 0xFFFFFFFF);

            /* Waveform dump: append-only, the one cold region. Only a value
               CHANGE gets dumped, as a real VCD does. */
            if (n->val != n->prev) {
                uint64_t pg = ((uint64_t)job * ev_per_job + e) % vcd_pages;
                vcd[pg * PAGE] = (char)(n->val & 0xFF);
                jtouch++;
            }

            /* THE DEPENDENT LOAD: the next net to process comes from the value
               we just computed. This is what makes RTL simulation
               latency-bound and what a flash tier makes worse. */
            cur = n->fanout[acc & (FANOUT - 1)];
            jsink += (double)acc;
            jevals++;
        }
        gsink += jsink; gtouch += jtouch; gevals += jevals;
    }
    sink += gsink; cold_touches += gtouch; evals += gevals;

    clock_gettime(CLOCK_MONOTONIC, &t1);
    double secs = (t1.tv_sec-t0.tv_sec) + (t1.tv_nsec-t0.tv_nsec)/1e9;
    double eps  = (double)evals / secs;
    double f    = cold_touches / secs;

    printf("vcs_mem: total_GB=%.1f nets_M=%.1f events_M=%.1f jobs=%d threads=%d "
           "time_s=%.2f events_per_s=%.0f cold_touches=%lu cold_fault_rate=%.0f "
           "cold_demand_GBps=%.4f sink=%.3f\n",
           total_gb, nnets/1e6, nevents/1e6, njobs, threads,
           secs, eps, (unsigned long)cold_touches, f, f*PAGE/1e9, sink);

    free(nets); free(wheel); free(vcd);
    return 0;
}
