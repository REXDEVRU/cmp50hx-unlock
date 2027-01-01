/*
 * CMP 50HX TPC/SM correctness screen: INT32 mix, FP32/FP64 FMA chains,
 * shared-memory reduction, global atomicAdd and a sustained burn, every
 * value checked bit-exactly against a host recomputation. A defective or
 * wrongly enabled TPC/SM shows up as a mismatch or a CUDA launch error
 * (e.g. illegal memory access) instead of a silently wrong result.
 *
 * Adapted (MIT, see LICENSE.upstream) from ArseniiGoPro10's
 * cmp50hx-display-unlock HS57 GPC4 screening tool; local changes: device
 * selectable via argv[1], and the exit code is non-zero when any check
 * reports bad != 0 (upstream always returned 0).
 *
 * Build: nvcc -O2 -arch=sm_75 -o cuda_check cuda_check.cu
 * Run:   ./cuda_check [device]    (exit 0 only when every check is OK)
 */
#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <cuda_runtime.h>

#define CK(x) do { cudaError_t e=(x); if(e!=cudaSuccess){ printf("CUDA ERR %s at line %d: %s\n", #x, __LINE__, cudaGetErrorString(e)); return 1; } } while(0)

__device__ __forceinline__ uint32_t mix32(uint32_t x) {
    x ^= x >> 16; x *= 0x7feb352du; x ^= x >> 15; x *= 0x846ca68bu; x ^= x >> 16;
    return x;
}

__global__ void k_int(uint32_t *out, uint32_t n) {
    uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= n) return;
    uint32_t x = i * 2654435761u + 0x12345678u;
    for (int k = 0; k < 16; k++) x = mix32(x + i + (uint32_t)k);
    out[i] = x;
}

__global__ void k_fma(float *out, uint32_t n) {
    uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= n) return;
    float v = (float)(i & 1023u) * 0.125f + 1.0f;
    float a = 1.0009765625f; // exact 1 + 1/1024
    float b = 0.5f;
    for (int k = 0; k < 48; k++) v = fmaf(v, a, b);
    out[i] = v;
}

__global__ void k_fp64(double *out, uint32_t n) {
    uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i >= n) return;
    double v = (double)(i & 1023u) * 0.25 + 1.0;
    for (int k = 0; k < 24; k++) v = fma(v, 1.00000011920928955078125, 0.125);
    out[i] = v;
}

__global__ void k_atomic(uint32_t *cnt, uint32_t *bad) {
    uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
    uint32_t old = atomicAdd(cnt, 1u);
    if (old == 0xFFFFFFFFu) atomicAdd(bad, 1u);
}

__global__ void k_shared(const uint32_t *in, uint32_t *out, uint32_t n) {
    __shared__ uint32_t s[256];
    uint32_t tid = threadIdx.x;
    uint32_t g = blockIdx.x * blockDim.x + tid;
    uint32_t v = (g < n) ? in[g] : 0u;
    s[tid] = v;
    __syncthreads();
    for (int off = 128; off > 0; off >>= 1) {
        if (tid < (uint32_t)off) s[tid] += s[tid + off];
        __syncthreads();
    }
    if (tid == 0) out[blockIdx.x] = s[0];
}

__global__ void k_burn(float *out, uint32_t iters) {
    uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
    float v = (float)(i & 255u) * 0.01f;
    for (uint32_t k = 0; k < iters; k++) {
        v = fmaf(v, 0.9999f, 0.0001f);
        if (v > 2.0f) v -= 1.0f;
    }
    out[i] = v;
}

static uint32_t hmix32(uint32_t x) {
    x ^= x >> 16; x *= 0x7feb352du; x ^= x >> 15; x *= 0x846ca68bu; x ^= x >> 16;
    return x;
}

int main(int argc, char **argv) {
    const uint32_t N = 1u << 24; // 16.7M elements
    const size_t bytes4 = (size_t)N * 4, bytes8 = (size_t)N * 8;
    int dev = (argc > 1) ? atoi(argv[1]) : 0;
    uint32_t total_bad = 0;
    CK(cudaSetDevice(dev));
    cudaDeviceProp prop; CK(cudaGetDeviceProperties(&prop, dev));
    int sm = 0; CK(cudaDeviceGetAttribute(&sm, cudaDevAttrMultiProcessorCount, dev));
    printf("device=%s SM=%d\n", prop.name, sm);

    uint32_t *d_u = nullptr; float *d_f = nullptr; double *d_d = nullptr; uint32_t *d_sh = nullptr;
    CK(cudaMalloc(&d_u, bytes4)); CK(cudaMalloc(&d_f, bytes4)); CK(cudaMalloc(&d_d, bytes8));
    const uint32_t blocks = (N + 255) / 256;
    CK(cudaMalloc(&d_sh, blocks * 4));

    // 1) int32 mix
    k_int<<<blocks, 256>>>(d_u, N); CK(cudaDeviceSynchronize());
    uint32_t *h_u = (uint32_t*)malloc(bytes4); CK(cudaMemcpy(h_u, d_u, bytes4, cudaMemcpyDeviceToHost));
    uint32_t bad_int = 0;
    for (uint32_t i = 0; i < N; i++) {
        uint32_t x = i * 2654435761u + 0x12345678u;
        for (int k = 0; k < 16; k++) x = hmix32(x + i + (uint32_t)k);
        if (h_u[i] != x) { if (bad_int < 5) printf("INT mismatch i=%u got=%08x want=%08x\n", i, h_u[i], x); bad_int++; }
    }
    printf("INT32 mix: checked=%u bad=%u %s\n", N, bad_int, bad_int ? "FAIL" : "OK");
    total_bad += bad_int;

    // 2) FP32 FMA chain
    k_fma<<<blocks, 256>>>(d_f, N); CK(cudaDeviceSynchronize());
    float *h_f = (float*)malloc(bytes4); CK(cudaMemcpy(h_f, d_f, bytes4, cudaMemcpyDeviceToHost));
    uint32_t bad_fma = 0;
    for (uint32_t i = 0; i < N; i++) {
        float v = (float)(i & 1023u) * 0.125f + 1.0f;
        for (int k = 0; k < 48; k++) v = fmaf(v, 1.0009765625f, 0.5f);
        uint32_t a, b; memcpy(&a, &h_f[i], 4); memcpy(&b, &v, 4);
        if (a != b) { if (bad_fma < 5) printf("FMA mismatch i=%u got=%08x(%g) want=%08x(%g)\n", i, a, h_f[i], b, v); bad_fma++; }
    }
    printf("FP32 fma chain: checked=%u bad=%u %s\n", N, bad_fma, bad_fma ? "FAIL" : "OK");
    total_bad += bad_fma;

    // 3) FP64 FMA chain
    k_fp64<<<blocks, 256>>>(d_d, N); CK(cudaDeviceSynchronize());
    double *h_d = (double*)malloc(bytes8); CK(cudaMemcpy(h_d, d_d, bytes8, cudaMemcpyDeviceToHost));
    uint32_t bad_d = 0;
    for (uint32_t i = 0; i < N; i++) {
        double v = (double)(i & 1023u) * 0.25 + 1.0;
        for (int k = 0; k < 24; k++) v = fma(v, 1.00000011920928955078125, 0.125);
        uint64_t a, b; memcpy(&a, &h_d[i], 8); memcpy(&b, &v, 8);
        if (a != b) { if (bad_d < 5) printf("FP64 mismatch i=%u got=%016llx want=%016llx\n", i, (unsigned long long)a, (unsigned long long)b); bad_d++; }
    }
    printf("FP64 fma chain: checked=%u bad=%u %s\n", N, bad_d, bad_d ? "FAIL" : "OK");
    total_bad += bad_d;

    // 4) Shared-memory block reduction over N values (value = i)
    uint32_t *h_in = (uint32_t*)malloc(bytes4); for (uint32_t i = 0; i < N; i++) h_in[i] = i;
    CK(cudaMemcpy(d_u, h_in, bytes4, cudaMemcpyHostToDevice));
    k_shared<<<blocks, 256>>>(d_u, d_sh, N); CK(cudaDeviceSynchronize());
    uint32_t *h_sh = (uint32_t*)malloc(blocks * 4); CK(cudaMemcpy(h_sh, d_sh, blocks * 4, cudaMemcpyDeviceToHost));
    uint64_t sum = 0, expected_sum = (uint64_t)N * (N - 1) / 2;
    uint32_t bad_blocks = 0;
    for (uint32_t b = 0; b < blocks; b++) {
        uint64_t want = 0;
        uint32_t s = b * 256, e = s + 256; if (e > N) e = N;
        for (uint32_t x = s; x < e; x++) want += x;
        if (h_sh[b] != (uint32_t)want) { if (bad_blocks < 5) printf("SHM mismatch block=%u got=%08x want=%08x\n", b, h_sh[b], (uint32_t)want); bad_blocks++; }
        sum += h_sh[b];
    }
    printf("SMEM reduce: blocks=%u bad=%u sum=%llu expected=%llu %s\n", blocks, bad_blocks, (unsigned long long)sum, (unsigned long long)expected_sum, (bad_blocks || sum != expected_sum) ? "FAIL" : "OK");
    total_bad += bad_blocks + (sum != expected_sum ? 1u : 0u);

    // 5) Global atomicAdd N times
    uint32_t *d_cnt = nullptr; CK(cudaMalloc(&d_cnt, 8)); CK(cudaMemset(d_cnt, 0, 8));
    k_atomic<<<blocks, 256>>>(d_cnt, d_cnt + 1); CK(cudaDeviceSynchronize());
    uint32_t h_cnt[2]; CK(cudaMemcpy(h_cnt, d_cnt, 8, cudaMemcpyDeviceToHost));
    printf("AtomicAdd: count=%u expected=%u bad=%u %s\n", h_cnt[0], N, h_cnt[1], (h_cnt[0] == N && h_cnt[1] == 0) ? "OK" : "FAIL");
    total_bad += !(h_cnt[0] == N && h_cnt[1] == 0) ? 1u : 0u;

    // 6) Sustained burn (throughput / stability)
    cudaEvent_t e0, e1; CK(cudaEventCreate(&e0)); CK(cudaEventCreate(&e1));
    const uint32_t NB = 1u << 20; float *d_b; CK(cudaMalloc(&d_b, (size_t)NB * 4));
    CK(cudaEventRecord(e0));
    for (int r = 0; r < 200; r++) k_burn<<<NB / 256, 256>>>(d_b, 400);
    CK(cudaEventRecord(e1)); CK(cudaEventSynchronize(e1));
    float ms = 0; CK(cudaEventElapsedTime(&ms, e0, e1));
    CK(cudaGetLastError());
    printf("Burn: %.1f ms, no launch errors\n", ms);

    free(h_u); free(h_f); free(h_d); free(h_in); free(h_sh);
    cudaFree(d_u); cudaFree(d_f); cudaFree(d_d); cudaFree(d_sh); cudaFree(d_cnt); cudaFree(d_b);
    printf("RESULT %s total_bad=%u device=%d SM=%d\n",
           total_bad ? "FAIL" : "PASS", total_bad, dev, sm);
    return total_bad ? 1 : 0;
}
