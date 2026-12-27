// qpq.cu - stage 1 checks of the per-QP quiet (change A) and of the quiet status (changes B1, B2) on NVSHMEM 3.9.1 IBGDA.
// Two PEs on one GPU, P2P off, unique-id bootstrap (as ../gpu5/e5_resend.cu). PE 0 sends to PE 1 over explicit QPs
// A = qp[0] and B = qp[1] (nvshmemx_qp_create).
// usage: qpq <rank 0|1> <pe0_ip> <tcp_port> <mode> [args]
//   A <bytes> <iters>  put <bytes> on A, nvshmemx_qp_quiet(1, &A, 1), time it, then read the last word at PE 1 over B;
//                      PE 1 checks the whole buffer after a barrier.
//   P                  persistence: a bad put fails A, then quiets of A in several forms (thread 0 again and again,
//                      64 threads at once, warp, block, after a new put, after 100 ms idle, in a second kernel);
//                      every quiet records its status (QRET builds) and the raw CQE of A read by the same thread.
//                      Healthy B and the healthy default path are quieted the same way.
//   D                  default path: a bad put on the default QP, then nvshmemx_quiet/flush<Auto, Network, scope>().
//                      The default QPs are dead afterwards: no barrier, both PEs _exit.
//   E <iters>          cost of quiets with nothing outstanding: nvshmem_quiet(), the default path
//                      nvshmemx_quiet<Auto, Network, thread>(), and B quieted with the handle passed twice.
//   R <seconds>        retry exceeded (run with ../../repro/libqperr.so in PE 1): put 64 KiB on A and quiet A in a
//                      loop until a quiet fails or the time is up; reports the duration of the failing quiet.
// Build with -DQRET against a library where nvshmemx_qp_quiet* return int (change B2).
#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define NVSHMEMX_ENABLE_TRANSPORT_POLICY  // nvshmemx_quiet/flush<Addressing, TransportPolicy, Scope>()
#include <cuda_runtime.h>
#include <infiniband/mlx5dv.h>
#include <nvshmem.h>
#include <nvshmemx.h>
#include "non_abi/device/transport/nvshmem_common_ibgda.h"

#define CK(x)                                                                                  \
    do {                                                                                       \
        cudaError_t e_ = (x);                                                                  \
        if (e_ != cudaSuccess) {                                                               \
            fprintf(stderr, "%s:%d %s: %s\n", __FILE__, __LINE__, #x, cudaGetErrorString(e_)); \
            _exit(4);                                                                          \
        }                                                                                      \
    } while (0)

#ifdef QRET
#define ST(call) (call)
#else
#define ST(call) ((call), -1)  // the quiet returns void: no status
#endif

using tg = nvshmemx::threadgroup;
using Net = nvshmemx::transport_policy::Network;
using AutoA = nvshmemx::addressing::Auto;

static const int NT = 64;  // threads of the P and D kernels (two warps)
static const int NS = 24;  // steps

static double now_ms() {
    timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}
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
__host__ __device__ static uint64_t pat(uint64_t e, uint64_t j) { return e << 48 | j; }

// Raw CQE of RC index i (handle + pe, or a default RC): op_own, syndrome, vendor_err, wqe_counter.
__device__ static unsigned long long raw_rc(int i) {
    volatile mlx5_err_cqe *c = (volatile mlx5_err_cqe *)nvshmemi_ibgda_device_state_d.globalmem.rcs[i].tx_wq.cq->cqe;
    uint16_t w = c->wqe_counter;
    return (unsigned long long)c->op_own << 40 | (unsigned long long)c->syndrome << 32 |
           (unsigned long long)c->vendor_err_synd << 24 | (uint16_t)(w << 8 | w >> 8);
}

struct Out {
    int st[NS][NT];                 // status per step and thread (-1: no status, -2: step not run by this thread)
    unsigned long long raw[NS][NT]; // raw CQE read by the same thread right after its quiet
    unsigned long long dt[NS];      // thread 0 duration of the step, ns
    unsigned long long pre;         // raw CQE of A after the bad put and before any quiet
    unsigned long long dflt[8];     // D: raw CQEs of the default RCs to PE 1
    int ndflt, stage;
    long rounds;                    // R: quiets before the failing one
    unsigned long long r_last_ok_ns, r_fail_ns, r_max_ok_ns;
    int r_status, r_again;
    unsigned long long r_raw;
    uint64_t tail;                  // A: last word at PE 1 read over B right after the quiet
};

#define REC(s, call, h)                                    \
    do {                                                   \
        unsigned long long t_ = gtime();                   \
        int st_ = call;                                    \
        o->st[s][tid] = st_;                               \
        o->raw[s][tid] = raw_rc((h) + 1);                  \
        if (!tid) o->dt[s] = gtime() - t_;                 \
    } while (0)

__global__ void kA(uint64_t *dst, uint64_t *src, size_t W, nvshmemx_qp_handle_t A, nvshmemx_qp_handle_t B, Out *o) {
    const int tid = 0;
    unsigned long long t0 = gtime();
    nvshmemx_qp_uint64_put_nbi(dst, src, W, 1, A);
    o->dt[0] = gtime() - t0;  // issue
    REC(1, ST(nvshmemx_qp_quiet(1, &A, 1)), A);
    o->tail = nvshmemx_qp_uint64_g(dst + W - 1, 1, B);
}

// Step map of P (A unless noted): 0 t0 quiet after bad put + 8 puts; 1 t0 again, nothing new; 2 all threads at once;
// 3 warp; 4 block; 5 t0 after a new put; 6 t0 after 100 ms idle; 7 B t0 after a put; 8 B all threads; 9 B warp;
// 10 B block; 11 default path block quiet<Auto,Network>; 12 default path t0 flush; 13 default t0 quiet (QP_DEFAULT
// handle); kernel 2: 14 t0; 15 all threads; 16 block; 17 B t0.
__global__ void kP(uint64_t *dst, uint64_t *src, size_t W, nvshmemx_qp_handle_t A, nvshmemx_qp_handle_t B, int second,
                   Out *o) {
    const int tid = threadIdx.x;
    nvshmemx_qp_handle_t dflt = NVSHMEMX_QP_DEFAULT;
    if (!second) {
        if (!tid) {
            nvshmemx_qp_int_p((int *)((char *)dst + (2ull << 30)), 1, 1, A);  // outside the 1 GiB heap: remote access error
            for (int i = 0; i < 8; i++) nvshmemx_qp_uint64_put_nbi(dst + i * W, src + i * W, W, 1, A);
            o->pre = raw_rc(A + 1);
            REC(0, ST(nvshmemx_qp_quiet(1, &A, 1)), A);
            REC(1, ST(nvshmemx_qp_quiet(1, &A, 1)), A);
        }
        __syncthreads();
        REC(2, ST(nvshmemx_qp_quiet(1, &A, 1)), A);
        __syncthreads();
        REC(3, ST(nvshmemx_qp_quiet_warp(1, &A, 1)), A);
        REC(4, ST(nvshmemx_qp_quiet_block(1, &A, 1)), A);
        if (!tid) {
            nvshmemx_qp_uint64_put_nbi(dst, src, W, 1, A);
            REC(5, ST(nvshmemx_qp_quiet(1, &A, 1)), A);
            unsigned long long s = gtime();
            while (gtime() - s < 100000000ull) {
            }
            REC(6, ST(nvshmemx_qp_quiet(1, &A, 1)), A);
            nvshmemx_qp_uint64_put_nbi(dst + 8 * W, src, W, 1, B);
            REC(7, ST(nvshmemx_qp_quiet(1, &B, 1)), B);
        }
        __syncthreads();
        REC(8, ST(nvshmemx_qp_quiet(1, &B, 1)), B);
        __syncthreads();
        REC(9, ST(nvshmemx_qp_quiet_warp(1, &B, 1)), B);
        REC(10, ST(nvshmemx_qp_quiet_block(1, &B, 1)), B);
        REC(11, (nvshmemx_quiet<AutoA, Net, tg::block>()), 0);
        if (!tid) {
            REC(12, (nvshmemx_flush<AutoA, Net, tg::thread>()), 0);
            REC(13, ST(nvshmemx_qp_quiet(1, &dflt, 1)), 0);
        }
    } else {
        if (!tid) REC(14, ST(nvshmemx_qp_quiet(1, &A, 1)), A);
        __syncthreads();
        REC(15, ST(nvshmemx_qp_quiet(1, &A, 1)), A);
        REC(16, ST(nvshmemx_qp_quiet_block(1, &A, 1)), A);
        if (!tid) REC(17, ST(nvshmemx_qp_quiet(1, &B, 1)), B);
    }
}

// Step map of D: 0 t0 quiet<Auto,Network,thread>; 1 t0 again; 2 all threads; 3 warp; 4 block; 5 block flush;
// 6 t0 per-handle quiet of healthy B.
__global__ void kD(nvshmemx_qp_handle_t B, uint64_t *dst, Out *o) {
    const int tid = threadIdx.x;
    if (!tid) {
        nvshmem_int_p((int *)((char *)dst + (2ull << 30)), 1, 1);
        REC(0, (nvshmemx_quiet<AutoA, Net, tg::thread>()), 0);
        REC(1, (nvshmemx_quiet<AutoA, Net, tg::thread>()), 0);
    }
    __syncthreads();
    REC(2, (nvshmemx_quiet<AutoA, Net, tg::thread>()), 0);
    __syncthreads();
    REC(3, (nvshmemx_quiet<AutoA, Net, tg::warp>()), 0);
    REC(4, (nvshmemx_quiet<AutoA, Net, tg::block>()), 0);
    REC(5, (nvshmemx_flush<AutoA, Net, tg::block>()), 0);
    if (!tid) {
        REC(6, ST(nvshmemx_qp_quiet(1, &B, 1)), B);
        const nvshmemi_ibgda_device_state_t *s = &nvshmemi_ibgda_device_state_d;
        o->ndflt = s->num_default_rc_per_pe * s->num_devices_initialized;
        for (int i = 0; i < o->ndflt && i < 8; i++) o->dflt[i] = raw_rc(i * nvshmemi_device_state_d.npes + 1);
    }
}

__global__ void kE(nvshmemx_qp_handle_t B, int n, Out *o) {
    nvshmemx_qp_handle_t h[2] = {B, B};
    unsigned long long t = gtime();
    for (int i = 0; i < n; i++) nvshmem_quiet();
    o->dt[0] = gtime() - t, t = gtime();
    for (int i = 0; i < n; i++) o->st[0][0] = nvshmemx_quiet<AutoA, Net, tg::thread>();
    o->dt[1] = gtime() - t, t = gtime();
    for (int i = 0; i < n; i++) nvshmemx_qp_quiet(1, h, 2);
    o->dt[2] = gtime() - t;
}

__global__ void kR(uint64_t *dst, uint64_t *src, size_t W, nvshmemx_qp_handle_t A, long ns, Out *o) {
    unsigned long long start = gtime();
    for (long r = 0;; r++) {
        unsigned long long t = gtime();
        nvshmemx_qp_uint64_put_nbi(dst, src, W, 1, A);
        int st = ST(nvshmemx_qp_quiet(1, &A, 1));
        unsigned long long d = gtime() - t, c = raw_rc(A + 1);
        if (st > 0 || c >> 44 == MLX5_CQE_REQ_ERR || gtime() - start > (unsigned long long)ns) {
            o->rounds = r, o->r_fail_ns = d, o->r_status = st, o->r_raw = c;
            o->r_again = ST(nvshmemx_qp_quiet(1, &A, 1));  // nothing new posted
            return;
        }
        o->r_last_ok_ns = d;
        if (d > o->r_max_ok_ns) o->r_max_ok_ns = d;
    }
}

static void dump(const char *tag, Out *o, int s, int nthr) {
    int c[4] = {0, 0, 0, 0};  // status 0, >0, -1, other
    unsigned long long r0 = o->raw[s][0];
    int rawsame = 0, rawerr = 0;
    for (int t = 0; t < nthr; t++) {
        int v = o->st[s][t];
        c[v == 0 ? 0 : v > 0 ? 1 : v == -1 ? 2 : 3]++;
        rawsame += o->raw[s][t] == r0;
        rawerr += (o->raw[s][t] >> 44) == MLX5_CQE_REQ_ERR;
    }
    printf("STEP %s s=%d threads=%d st_ok=%d st_err=%d st_none=%d st_other=%d st0=%d raw0_op=%#llx synd=%#llx vendor=%#llx "
           "wqe=%llu raw_err=%d raw_same=%d t0_us=%.1f\n",
           tag, s, nthr, c[0], c[1], c[2], c[3], o->st[s][0], r0 >> 44, r0 >> 32 & 0xff, r0 >> 24 & 0xff, r0 & 0xffff,
           rawerr, rawsame, o->dt[s] / 1e3);
}

int main(int argc, char **argv) {
    if (argc < 5) {
        fprintf(stderr, "usage: %s <rank 0|1> <pe0_ip> <tcp_port> <A bytes iters|P|D|E iters|R seconds>\n", argv[0]);
        return 1;
    }
    int rank = atoi(argv[1]), port = atoi(argv[3]);
    char mode = argv[4][0];
    size_t bytes = mode == 'A' ? strtoul(argv[5], 0, 10) : 65536, W = bytes / 8;
    int iters = mode == 'A' ? atoi(argv[6]) : 1;
    double rsec = mode == 'R' ? atof(argv[5]) : 0;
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
        if (bind(ls, (sockaddr *)&a, sizeof a) || listen(ls, 1)) return perror("bind/listen"), 1;
        int cs = accept(ls, 0, 0);
        if (cs < 0 || xfer(cs, &id, sizeof id, 1)) return perror("send id"), 1;
        close(cs);
        close(ls);
    } else {
        inet_pton(AF_INET, argv[2], &a.sin_addr);
        int cs = -1;
        for (int tries = 0;; tries++) {
            cs = socket(AF_INET, SOCK_STREAM, 0);
            if (connect(cs, (sockaddr *)&a, sizeof a) == 0) break;
            close(cs);
            if (tries > 300) return fprintf(stderr, "cannot reach PE 0\n"), 1;
            usleep(200000);
        }
        if (xfer(cs, &id, sizeof id, 0)) return perror("recv id"), 1;
        close(cs);
    }
    CK(cudaSetDevice(0));
    nvshmemx_init_attr_t attr = NVSHMEMX_INIT_ATTR_INITIALIZER;
    nvshmemx_set_attr_uniqueid_args(rank, 2, &id, &attr);
    if (nvshmemx_init_attr(NVSHMEMX_INIT_WITH_UNIQUEID, &attr)) return fprintf(stderr, "nvshmemx_init_attr failed\n"), 2;
    int me = nvshmem_my_pe();
    size_t nb = mode == 'P' ? 9 * bytes : bytes;
    uint64_t *dst = (uint64_t *)nvshmem_align(1 << 21, nb), *src = (uint64_t *)nvshmem_align(1 << 21, nb);
    if (!dst || !src) return fprintf(stderr, "nvshmem_align failed\n"), 2;
    nvshmemx_qp_handle_t *qp = NULL;
    if (nvshmemx_qp_create(2, &qp)) return fprintf(stderr, "nvshmemx_qp_create failed\n"), 2;
    Out *o;
    CK(cudaHostAlloc(&o, sizeof *o, cudaHostAllocMapped));
    memset(o, 0, sizeof *o);
    for (int s = 0; s < NS; s++)
        for (int t = 0; t < NT; t++) o->st[s][t] = -2;
    uint64_t *h = (uint64_t *)malloc(nb);
    printf("PE %d ready: mode=%c bytes=%zu iters=%d qpA=%d qpB=%d\n", me, mode, bytes, iters, qp[0], qp[1]);
    nvshmem_barrier_all();

    if (mode == 'A') {
        for (int e = 1; e <= iters; e++) {
            if (me == 0) {
                for (size_t j = 0; j < W; j++) h[j] = pat(e, j);
                CK(cudaMemcpy(src, h, bytes, cudaMemcpyHostToDevice));
                kA<<<1, 1>>>(dst, src, W, qp[0], qp[1], o);
                CK(cudaDeviceSynchronize());
                printf("ITER e=%d bytes=%zu issue_us=%.1f quiet_us=%.1f status=%d tail_ok_after_quiet=%d raw_op=%#llx\n", e,
                       bytes, o->dt[0] / 1e3, o->dt[1] / 1e3, o->st[1][0], o->tail == pat(e, W - 1), o->raw[1][0] >> 44);
            }
            nvshmem_barrier_all();
            if (me == 1) {
                CK(cudaMemcpy(h, dst, bytes, cudaMemcpyDeviceToHost));
                size_t bad = 0;
                for (size_t j = 0; j < W; j++) bad += h[j] != pat(e, j);
                printf("CHECK e=%d bad_words=%zu\n", e, bad);
            }
            nvshmem_barrier_all();
        }
    } else if (mode == 'P') {
        if (me == 0) {
            for (size_t j = 0; j < 9 * W; j++) h[j] = pat(7, j);
            CK(cudaMemcpy(src, h, nb, cudaMemcpyHostToDevice));
            kP<<<1, NT>>>(dst, src, W, qp[0], qp[1], 0, o);
            CK(cudaDeviceSynchronize());
            usleep(200000);
            kP<<<1, NT>>>(dst, src, W, qp[0], qp[1], 1, o);
            CK(cudaDeviceSynchronize());
            printf("PRE raw_op=%#llx synd=%#llx\n", o->pre >> 44, o->pre >> 32 & 0xff);
            const char *tag[] = {"A_t0_first", "A_t0_again_nothing_new", "A_64thr", "A_warp", "A_block",
                                 "A_t0_after_new_put", "A_t0_after_100ms", "B_t0_after_put", "B_64thr", "B_warp",
                                 "B_block", "dflt_net_quiet_block", "dflt_net_flush_t0", "dflt_qp_quiet_t0",
                                 "k2_A_t0", "k2_A_64thr", "k2_A_block", "k2_B_t0"};
            int nthr[] = {1, 1, NT, NT, NT, 1, 1, 1, NT, NT, NT, NT, 1, 1, 1, NT, NT, 1};
            for (int s = 0; s < 18; s++) dump(tag[s], o, s, nthr[s]);
        }
        nvshmem_barrier_all();  // default QPs are healthy
        printf("PE %d barrier ok\n", me);
    } else if (mode == 'D') {
        if (me == 0) {
            kD<<<1, NT>>>(qp[1], dst, o);
            CK(cudaDeviceSynchronize());
            const char *tag[] = {"D_net_quiet_t0", "D_net_quiet_t0_again", "D_net_quiet_64thr", "D_net_quiet_warp",
                                 "D_net_quiet_block", "D_net_flush_block", "D_B_qp_quiet_t0"};
            int nthr[] = {1, 1, NT, NT, NT, NT, 1};
            for (int s = 0; s < 7; s++) dump(tag[s], o, s, nthr[s]);
            for (int i = 0; i < o->ndflt && i < 8; i++)
                printf("DFLT rc=%d raw_op=%#llx synd=%#llx vendor=%#llx\n", i, o->dflt[i] >> 44, o->dflt[i] >> 32 & 0xff,
                       o->dflt[i] >> 24 & 0xff);
        } else {
            sleep(15);
        }
        printf("PE %d done (no barrier: default QPs are in error)\n", me);
        _exit(0);
    } else if (mode == 'E') {
        int n = atoi(argv[5]);
        if (me == 0) {
            kE<<<1, 1>>>(qp[1], n, o);
            CK(cudaDeviceSynchronize());
            printf("EMPTY iters=%d quiet_all_ns=%.1f net_quiet_ns=%.1f qp_quiet_B_twice_ns=%.1f net_status=%d\n", n,
                   (double)o->dt[0] / n, (double)o->dt[1] / n, (double)o->dt[2] / n, o->st[0][0]);
        }
    } else if (mode == 'R') {
        if (me == 0) {
            double t0 = now_ms();
            timespec w;
            clock_gettime(CLOCK_REALTIME, &w);
            printf("LAUNCH wall_ms=%.1f\n", w.tv_sec * 1e3 + w.tv_nsec / 1e6);  // compare with the QPERR line
            kR<<<1, 1>>>(dst, src, W, qp[0], (long)(rsec * 1e9), o);
            CK(cudaDeviceSynchronize());
            printf("RETRY rounds=%ld fail_quiet_ms=%.1f status=%d again_status=%d raw_op=%#llx synd=%#llx vendor=%#llx last_ok_us=%.1f "
                   "max_ok_us=%.1f kernel_ms=%.0f\n",
                   o->rounds, o->r_fail_ns / 1e6, o->r_status, o->r_again, o->r_raw >> 44, o->r_raw >> 32 & 0xff,
                   o->r_raw >> 24 & 0xff, o->r_last_ok_ns / 1e3, o->r_max_ok_ns / 1e3, now_ms() - t0);
        } else {
            sleep((unsigned)rsec + 8);
        }
        printf("PE %d done (no barrier: QPs to PE 1 are in error)\n", me);
        _exit(0);
    }
    nvshmem_barrier_all();
    printf("PE %d done\n", me);
    _exit(0);
}
