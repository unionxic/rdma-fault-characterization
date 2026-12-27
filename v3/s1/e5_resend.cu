// e5_resend.cu - E5: after a failure on QP A, re-send only the blocks that did not arrive, over QP B.
// PE 0 sends N blocks to PE 1: block i -> slot i, then version word ver[i] = E by the fused put-with-signal
// (SIGNAL_SET) pinned to explicit QP A (nvshmemx_qp_create). Modes:
//   N  no fault (baseline time)
//   F  bad put on QP A before block k; quiet A; if the error record is set (or always, in a build without
//      nvshmemx_get_op_error), read PE 1's version words over QP B and re-send only blocks whose word != E on QP B
//   W  bad put as in F; re-send the whole message on QP B
// PE 1 pre-fills every slot with the epoch E-1 pattern and ver[i] = E-1, runs a reader that accepts a block only
// when ver[i] == E and then checks the whole block (MON=1), and checks every block and word at the end.
// Two PEs share one GPU (time-sliced); bootstrap, host-side bounds and the tail-first check are from
// ../gpu/e1_sigorder.cu. The bad put is the one of ../../repro/shmem_fault.cu (KIND=0): 2 GiB past the slot base,
// outside the 1 GiB symmetric heap, which makes the NIC return a remote access error and puts QP A into error.
// usage: e5_resend <rank 0|1> <pe0_ip> <tcp_port> <N|F|W> <nblocks> <block_bytes> <k> [hang_s]
// env: SNAP=1 (F: after discovery, read the whole slot region back over QP B and classify each block)
//      MON=1 (PE 1 reader kernel)  POLLMS=0 (before quiet, poll the error record for this long)  HOLD_S=0
#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include <cuda_runtime.h>
#include <nvshmem.h>
#include <nvshmemx.h>

#define CK(x)                                                                                  \
    do {                                                                                       \
        cudaError_t e_ = (x);                                                                  \
        if (e_ != cudaSuccess) {                                                               \
            fprintf(stderr, "%s:%d %s: %s\n", __FILE__, __LINE__, #x, cudaGetErrorString(e_)); \
            _exit(4);                                                                          \
        }                                                                                      \
    } while (0)

static const uint64_t E = 2;          // epoch of the message; slots hold epoch E-1 before it
static const int MAXN = 256;
static const unsigned HOT_NS = 10000;  // reader saw the old word within 10 us before the new one: it was polling live

#if defined NO_OPERR || defined QRET  // no error record; NO_OPERR: verify-always, QRET: the quiet's return value
struct Err { int error_class; unsigned qpn, wqe_counter, syndrome, vendor_err; };
__host__ __device__ static int query(Err *e) { *e = {-1, 0, 0, 0, 0}; return -1; }
#ifdef QRET
static const bool VERIFY_ALWAYS = false;
#else
static const bool VERIFY_ALWAYS = true;
#endif
#else
typedef nvshmemx_op_error_t Err;
__host__ __device__ static int query(Err *e) { return nvshmemx_get_op_error(e); }
static const bool VERIFY_ALWAYS = false;
#endif

static double now_ms() {
    timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}
static long envl(const char *k, long d) { const char *v = getenv(k); return v ? atol(v) : d; }

static int xfer(int fd, void *p, size_t n, int send_) {
    char *c = (char *)p;
    while (n) {
        ssize_t r = send_ ? send(fd, c, n, 0) : recv(fd, c, n, 0);
        if (r <= 0) return -1;
        c += r;
        n -= r;
    }
    return 0;
}

__device__ static unsigned long long gtime() {
    unsigned long long t;
    asm volatile("mov.u64 %0, %%globaltimer;" : "=l"(t));
    return t;
}
__host__ __device__ static uint64_t pat(uint64_t e, uint64_t i, uint64_t j) { return e << 48 | i << 32 | j; }

__global__ void fill(uint64_t *buf, uint64_t *ver, int N, size_t W, uint64_t e) {
    size_t n = N * W, s = (size_t)gridDim.x * blockDim.x;
    for (size_t x = blockIdx.x * (size_t)blockDim.x + threadIdx.x; x < n; x += s) buf[x] = pat(e, x / W, x % W);
    for (size_t x = blockIdx.x * (size_t)blockDim.x + threadIdx.x; ver && x < N; x += s) ver[x] = e;
}

// In 3.8.0 a put-with-signal whose data crosses a registration chunk is split and the data leaves the pinned QP
// (the signal stays; fixed in 3.9.1). Keys are kept per 512 MiB granule of the heap (NVSHMEM_CUMEM_GRANULARITY
// default), so a chunk can end only on a granule boundary: count blocks that cross one, on either side.
__global__ void split_check(uint64_t *blk, uint64_t *src, int N, size_t W, int *split) {
    for (int i = 0; i < N; i++)
        for (uint64_t *p : {blk + i * W, src + i * W}) {
            uint64_t off = (char *)p - (char *)nvshmemi_device_state_d.heap_base;
            *split += off >> 29 != (off + W * 8 - 1) >> 29;
        }
}

__device__ static void publish(uint64_t *blk, uint64_t *src, uint64_t *ver, int i, size_t W, nvshmemx_qp_handle_t q) {
    nvshmemx_qp_uint64_put_signal_nbi(blk + i * W, src + i * W, W, ver + i, E, NVSHMEM_SIGNAL_SET, 1, q);
}
#ifdef QRET  // block-unit library: quiet(pe, &q, 1) waits for q alone and returns NVSHMEMX_ERROR_INTERNAL once q failed
__device__ static int qquiet(nvshmemx_qp_handle_t q) { return nvshmemx_qp_quiet(1, &q, 1); }
#else
// num_qps == 1 equals NVSHMEMX_QP_DEFAULT, which nvshmemi_ibgda_qp_quiet takes as "the default QPs": quiet(pe, &q, 1)
// returns without waiting for q (measured, 3.8.0 and 3.9.1). Passing the handle twice quiets q alone.
__device__ static int qquiet(nvshmemx_qp_handle_t q) {
    nvshmemx_qp_handle_t h[2] = {q, q};
    nvshmemx_qp_quiet(1, h, 2);
    return -1;
}
#endif

enum { T0, TBAD, TISS, TQA, TDISC, TSNAP, TRS0, TRS1, TQALL, NT };
struct Out {  // mapped host memory written by PE 0's kernel
    unsigned long long t[NT];
    int stage, cls_issue, st, poll_seen, qb;
    Err err;
    unsigned long long t_poll;
    int committed_before, delivered_after, missing, resent;
    int s_ok, s_old, s_badver, s_dataonly, s_other;  // snapshot: new+E, old+old, E but data not all new, data without E
    uint64_t dflt_get;
};

__global__ void __launch_bounds__(1024) sender(uint64_t *blk, uint64_t *src, uint64_t *chk, uint64_t *ver, uint64_t *vloc,
                                               int N, size_t W, int k, char mode, int snap, long pollns,
                                               nvshmemx_qp_handle_t A, nvshmemx_qp_handle_t B, Out *o) {
    __shared__ int need;
    __shared__ unsigned nnew, nold;
    volatile Out *vo = o;
    const bool t0 = threadIdx.x == 0;
    if (t0) {
        o->t[T0] = gtime();
        for (int i = 0; i < N; i++) {
            if (mode != 'N' && i == k) {
                nvshmemx_qp_int_p((int *)((char *)blk + (2ull << 30)), 1, 1, A);
                o->t[TBAD] = gtime();
            }
            publish(blk, src, ver, i, W, A);
        }
        o->t[TISS] = gtime();
        vo->stage = 1;
        Err e;
        query(&e);
        o->cls_issue = e.error_class;
        if (pollns) {  // nothing but the poll in a quiet reads the CQ: does the record appear without it?
            unsigned long long s = gtime();
            while (gtime() - s < (unsigned long long)pollns && (query(&e), e.error_class == 0)) {
            }
            o->poll_seen = e.error_class;
            o->t_poll = gtime();
        }
        int qa = qquiet(A);
        o->t[TQA] = gtime();
        vo->stage = 2;
        o->st = query(&e);
#ifdef QRET
        e.error_class = qa != NVSHMEMX_SUCCESS;
        o->st = qa;
#endif
        o->err = e;
        need = mode != 'N' && (VERIFY_ALWAYS || e.error_class > 0);
        if (need && mode == 'F') {
            nvshmemx_qp_uint64_get(vloc, ver, N, 1, B);
            o->t[TDISC] = gtime();
            for (int i = 0; i < N; i++) {
                bool c = vloc[i] == E;
                o->committed_before += c && i < k;
                o->delivered_after += c && i >= k;
                o->missing += !c;
            }
            if (snap) nvshmemx_qp_uint64_get(chk, blk, N * W, 1, B);
        }
        vo->stage = 3;
    }
    __syncthreads();
    if (need && mode == 'F' && snap) {
        const volatile uint64_t *c = chk;
        for (int i = 0; i < N; i++) {
            if (t0) nnew = nold = 0;
            __syncthreads();
            unsigned a = 0, b = 0;
            for (size_t j = threadIdx.x; j < W; j += blockDim.x) {
                uint64_t x = c[i * W + j];
                a += x == pat(E, i, j);
                b += x == pat(E - 1, i, j);
            }
            atomicAdd(&nnew, a);
            atomicAdd(&nold, b);
            __syncthreads();
            if (t0) {
                bool v = vloc[i] == E;
                if (v) (nnew == W ? o->s_ok : o->s_badver)++;
                else (nold == W ? o->s_old : nnew || nold ? o->s_dataonly : o->s_other)++;
            }
            __syncthreads();
        }
        if (t0) o->t[TSNAP] = gtime();
    }
    if (t0) {
        o->t[TRS0] = gtime();
        vo->stage = 4;
        if (need) {
            for (int i = 0; i < N; i++)
                if (mode == 'W' || vloc[i] != E) {
                    publish(blk, src, ver, i, W, B);
                    o->resent++;
                }
            o->qb = qquiet(B);
        }
        o->t[TRS1] = gtime();
        vo->stage = 5;
        nvshmem_quiet();  // every QP, including the failed QP A
        o->t[TQALL] = gtime();
        vo->stage = 6;
        o->dflt_get = nvshmem_uint64_g(ver + N - 1, 1);  // a get on the default QPs after QP A failed
    }
}

struct Mon {  // mapped host memory written by PE 1's reader
    unsigned bad[MAXN], gap[MAXN];
    unsigned accepted, weird;
    unsigned long long weird_val;
};

__global__ void __launch_bounds__(1024) reader(const uint64_t *blk, const uint64_t *ver, int N, size_t W,
                                               volatile int *stop, Mon *m) {
    __shared__ int cand, quit;
    __shared__ unsigned bad;
    __shared__ unsigned long long told[MAXN], tseen[MAXN];
    __shared__ char acc[MAXN];
    const volatile uint64_t *b = blk, *s = ver;  // volatile: no stale L1 line from the pre-fill
    for (int i = threadIdx.x; i < N; i += blockDim.x) acc[i] = 0, told[i] = tseen[i] = 0;
    __syncthreads();
    for (;;) {
        if (threadIdx.x == 0) cand = N, bad = 0, quit = *stop;  // stop read before the scan: one full scan follows it
        __syncthreads();
        if (threadIdx.x < 32)
            for (int i = threadIdx.x; i < N; i += 32) {
                if (acc[i]) continue;
                uint64_t v = s[i];
                unsigned long long t = gtime();
                if (v == E) {
                    if (!tseen[i]) tseen[i] = t;
                    atomicMin(&cand, i);
                } else if (v == E - 1) {
                    told[i] = t;
                } else {
                    atomicAdd(&m->weird, 1u);
                    m->weird_val = v;
                }
            }
        __syncthreads();
        int c = cand;
        if (c == N) {
            if (quit) break;
            continue;
        }
#pragma unroll 8
        for (size_t x = threadIdx.x; x < W; x += blockDim.x) {  // tail first: the tail lands last
            size_t j = W - 1 - x;
            if (b[c * W + j] != pat(E, c, j)) atomicAdd(&bad, 1u);
        }
        __syncthreads();
        if (threadIdx.x == 0) {
            m->bad[c] = bad;
            m->gap[c] = told[c] ? (unsigned)min(tseen[c] - told[c], 0xffffffffull) : 0xffffffffu;
            acc[c] = 1;
            m->accepted++;
        }
        __syncthreads();
    }
}

int main(int argc, char **argv) {
    if (argc < 8) {
        fprintf(stderr, "usage: %s <rank 0|1> <pe0_ip> <tcp_port> <N|F|W> <nblocks> <block_bytes> <k> [hang_s]\n", argv[0]);
        return 1;
    }
    int rank = atoi(argv[1]);
    const char *pe0_ip = argv[2];
    int port = atoi(argv[3]);
    char mode = argv[4][0];
    int N = atoi(argv[5]);
    size_t bs = strtoul(argv[6], 0, 10), W = bs / 8;
    int k = atoi(argv[7]);
    int hang_s = argc > 8 ? atoi(argv[8]) : 30;
    int snap = envl("SNAP", 1), mon = envl("MON", 1);
    long pollns = envl("POLLMS", 0) * 1000000;
    if (!strchr("NFW", mode) || N < 1 || N > MAXN || bs % 8 || !bs || k < 0 || k >= N) {
        fprintf(stderr, "bad arguments\n");
        return 1;
    }
    setvbuf(stdout, NULL, _IOLBF, 0);

    nvshmemx_uniqueid_t id = NVSHMEMX_UNIQUEID_INITIALIZER;
    int one = 1;
    sockaddr_in a{};
    a.sin_family = AF_INET;
    a.sin_port = htons(port);
    if (rank == 0) {
        nvshmemx_get_uniqueid(&id);
        int ls = socket(AF_INET, SOCK_STREAM, 0);
        setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
        a.sin_addr.s_addr = INADDR_ANY;
        if (bind(ls, (sockaddr *)&a, sizeof a) || listen(ls, 1)) {
            perror("bind/listen");
            return 1;
        }
        int cs = accept(ls, 0, 0);
        if (cs < 0 || xfer(cs, &id, sizeof id, 1)) {
            perror("send id");
            return 1;
        }
        close(cs);
        close(ls);
    } else {
        inet_pton(AF_INET, pe0_ip, &a.sin_addr);
        int cs = -1;
        for (int tries = 0;; tries++) {
            cs = socket(AF_INET, SOCK_STREAM, 0);
            if (connect(cs, (sockaddr *)&a, sizeof a) == 0) break;
            close(cs);
            if (tries > 300) {
                fprintf(stderr, "cannot reach PE 0\n");
                return 1;
            }
            usleep(200000);
        }
        if (xfer(cs, &id, sizeof id, 0)) {
            perror("recv id");
            return 1;
        }
        close(cs);
    }

    CK(cudaSetDevice(0));
    nvshmemx_init_attr_t attr = NVSHMEMX_INIT_ATTR_INITIALIZER;
    nvshmemx_set_attr_uniqueid_args(rank, 2, &id, &attr);
    if (nvshmemx_init_attr(NVSHMEMX_INIT_WITH_UNIQUEID, &attr)) {
        fprintf(stderr, "nvshmemx_init_attr failed\n");
        return 2;
    }
    int me = nvshmem_my_pe();
    size_t bytes = N * bs;
    uint64_t *blk = (uint64_t *)nvshmem_align(1 << 21, bytes);
    uint64_t *src = (uint64_t *)nvshmem_align(1 << 21, bytes);
    uint64_t *chk = (uint64_t *)nvshmem_align(1 << 21, bytes);
    uint64_t *ver = (uint64_t *)nvshmem_malloc(N * 8);
    uint64_t *vloc = (uint64_t *)nvshmem_malloc(N * 8);
    if (!blk || !src || !chk || !ver || !vloc) {
        fprintf(stderr, "nvshmem_malloc failed\n");
        return 2;
    }
    nvshmemx_qp_handle_t *qp = NULL;  // collective: both PEs create QP A = qp[0] and QP B = qp[1]
    if (nvshmemx_qp_create(2, &qp)) {
        fprintf(stderr, "nvshmemx_qp_create failed\n");
        return 2;
    }
    int *far;
    Out *o;
    Mon *m;
    volatile int *stop;
    CK(cudaHostAlloc(&far, sizeof *far, cudaHostAllocMapped));
    CK(cudaHostAlloc(&o, sizeof *o, cudaHostAllocMapped));
    CK(cudaHostAlloc(&m, sizeof *m, cudaHostAllocMapped));
    CK(cudaHostAlloc((void **)&stop, sizeof *stop, cudaHostAllocMapped));
    memset(o, 0, sizeof *o);
    memset(m, 0, sizeof *m);
    *stop = 0;
    *far = 0;
    if (me == 0) fill<<<256, 1024>>>(src, NULL, N, W, E), split_check<<<1, 1>>>(blk, src, N, W, far);
    else fill<<<256, 1024>>>(blk, ver, N, W, E - 1);
    CK(cudaDeviceSynchronize());
    printf("PE %d ready: mode=%c N=%d bs=%zu k=%d snap=%d mon=%d pollms=%ld qpA=%d qpB=%d split_blocks=%d\n", me, mode,
           N, bs, k, snap, mon, pollns / 1000000, qp[0], qp[1], *far);
    cudaStream_t st;
    CK(cudaStreamCreateWithFlags(&st, cudaStreamNonBlocking));
    if (me == 1 && mon) {
        reader<<<1, 1024, 0, st>>>(blk, ver, N, W, stop, m);
        CK(cudaGetLastError());
    }
    nvshmem_barrier_all();
    double t0 = now_ms();
    cudaError_t q;
    if (me == 0) {
        sender<<<1, 1024, 0, st>>>(blk, src, chk, ver, vloc, N, W, k, mode, snap, pollns, qp[0], qp[1], o);
        CK(cudaGetLastError());
        while ((q = cudaStreamQuery(st)) == cudaErrorNotReady) {
            if (now_ms() - t0 > hang_s * 1e3) {
                printf("PE 0 TIMEOUT: sender kernel still running after %d s at stage %d\n", hang_s, *(volatile int *)&o->stage);
                _exit(3);
            }
            usleep(200);
        }
        if (q != cudaSuccess) {
            printf("PE 0 kernel failed: %s\n", cudaGetErrorString(q));
            _exit(4);
        }
        Err h;
        int hst = query(&h);
        auto us = [&](int b, int e) { return (o->t[e] - o->t[b]) / 1e3; };
        double snap_us = mode == 'F' && snap && o->t[TSNAP] ? us(TDISC, TSNAP) : 0;
        bool f = mode != 'N';
        printf("TRIAL mode=%c N=%d bs=%zu k=%d snap=%d mon=%d detected_after_issue=%d dev_status=%d dev_class=%d dev_qpn=%#x "
               "dev_wqe=%u dev_synd=%#x dev_vendor=%#x host_status=%d host_class=%d host_qpn=%#x host_wqe=%u host_synd=%#x "
               "host_vendor=%#x bad_wqe_idx=%d committed_before=%d delivered_after=%d missing=%d s_ok=%d s_old=%d s_badver=%d "
               "s_dataonly=%d s_other=%d resent_blocks=%d resent_bytes=%zu issue_us=%.1f detect_us=%.1f disc_us=%.1f "
               "snap_us=%.1f resend_us=%.1f bad_to_end_us=%.1f total_us=%.1f quiet_all_us=%.1f stage=%d default_qp_get=%llu",
               mode, N, bs, k, snap, mon, o->cls_issue, o->st, o->err.error_class, o->err.qpn, o->err.wqe_counter,
               o->err.syndrome, o->err.vendor_err, hst, h.error_class, h.qpn, h.wqe_counter, h.syndrome, h.vendor_err,
               f ? 4 * k : -1, o->committed_before, o->delivered_after, o->missing, o->s_ok, o->s_old, o->s_badver,
               o->s_dataonly, o->s_other, o->resent, o->resent * bs, us(T0, TISS), f ? us(TBAD, TQA) : 0,
               mode == 'F' && o->t[TDISC] ? us(TQA, TDISC) : 0, snap_us, f ? us(TRS0, TRS1) : 0,
               f ? us(TBAD, TRS1) - snap_us : 0, f ? us(T0, TRS1) - snap_us : us(T0, TQA), us(TRS1, TQALL), o->stage, (unsigned long long)o->dflt_get);
        if (pollns) printf(" poll_class=%d poll_us=%.1f", o->poll_seen, (o->t_poll - o->t[TISS]) / 1e3);
        printf(" qb_status=%d\n", o->qb);
    }
    if (me == 1) usleep(envl("IDLE_MS", 0) * 1000);  // PE 1 stays off the GPU (the barrier kernel spins) while PE 0 sends
    printf("PE %d barrier2\n", me);
    nvshmem_barrier_all();  // default QPs, after QP A failed
    printf("PE %d barrier2 ok\n", me);
    if (me == 1) {
        *stop = 1;
        while (mon && (q = cudaStreamQuery(st)) == cudaErrorNotReady) {
            if (now_ms() - t0 > hang_s * 1e3) {
                printf("PE 1 TIMEOUT: reader still running after %d s, accepted %u of %d\n", hang_s, m->accepted, N);
                _exit(3);
            }
            usleep(200);
        }
        CK(cudaStreamSynchronize(st));
        uint64_t *hb = (uint64_t *)malloc(bytes), hv[MAXN];
        CK(cudaMemcpy(hb, blk, bytes, cudaMemcpyDeviceToHost));
        CK(cudaMemcpy(hv, ver, N * 8, cudaMemcpyDeviceToHost));
        size_t badw = 0;
        int badb = 0, badv = 0, viol = 0, hot = 0, first = -1;
        unsigned maxbad = 0;
        for (int i = 0; i < N; i++) {
            size_t b = 0;
            for (size_t j = 0; j < W; j++) b += hb[i * W + j] != pat(E, i, j);
            badw += b, badb += b > 0, badv += hv[i] != E;
            if ((b || hv[i] != E) && first < 0) first = i;
            viol += m->bad[i] > 0, hot += mon && m->gap[i] <= HOT_NS;
            maxbad = m->bad[i] > maxbad ? m->bad[i] : maxbad;
        }
        printf("FINAL bad_blocks=%d bad_words=%zu bad_versions=%d first_bad=%d reader_accepted=%u reader_violations=%d "
               "reader_max_bad_words=%u reader_hot=%d reader_weird=%u weird_val=%#llx\n",
               badb, badw, badv, first, m->accepted, viol, maxbad, hot, m->weird, m->weird_val);
        for (int i = 0, n = 0; i < N && n < 5; i++)
            if (m->bad[i]) printf("VIOL block=%d bad_words=%u gap_ns=%u\n", i, m->bad[i], m->gap[i]), n++;
    }
    nvshmem_barrier_all();
    printf("PE %d done in %.1f ms\n", me, now_ms() - t0);
    sleep(envl("HOLD_S", 0));
    _exit(0);  // as repro/shmem_fault.cu: no finalize after a failed QP
}
