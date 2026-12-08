// Cohere Transcribe 2.0 Nano: every GPU kernel the engine runs.
//
// Conventions
//   - Exported weights are fp16, row-major [out, in] (PyTorch's Linear layout). Small vectors (norm weights, biases) are
//     fp32. The decoder's matrices are re-packed at load into 4-bit groups (see gemv_q4), the encoder's stay fp16.
//   - Activations entering a matrix multiply are fp16; the residual streams stay fp32 (the encoder's reaches ~900,
//     where fp16 keeps only half a unit of precision).
//   - Matrix multiplies on whole sequences use Metal 4 tensor ops (MetalPerformancePrimitives), which run on the
//     GPU's matrix units; the work after a multiply (bias, activation, residual add) happens on the result while it is
//     still in registers ("epilogue"), so nothing makes an extra trip through memory.
//   - The decoder runs one token at a time (the prompt in one step), so it is bound by how fast the GPU can stream its
//     weights: the matrix-vector products are written to keep many loads in flight, and steps are queued far ahead
//     of the CPU, with the position and the end-of-text flag kept on the GPU.

#include <metal_stdlib>
#include <metal_tensor>
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

using namespace metal;
using namespace mpp::tensor_ops;

// ---------------------------------------------------------------------------------------------------------------------
// Sequence matrix multiply:  Y[M, N] = X[M, K] · W[N, K]ᵀ, then an epilogue.
//
//   EPI_STORE     y = acc + b                       -> half out[M, N]
//   EPI_SWIGLU    y = silu(acc_g + b_g) * (acc_u + b_u), g = column n, u = column n + N   -> half out[M, N]
//   EPI_GLU       y = (acc_a + b_a) * sigmoid(acc_b + b_b), same pairing                     -> half out[M, N]
//   EPI_SILU      y = silu(acc + b)                 -> half out[M, N]
//   EPI_RESIDUAL  x[m, n] += scale * (acc + b)      -> float residual[M, N]
//   EPI_FLOAT     y = acc + b                       -> float out[M, N]
//
// For the paired epilogues N is the output width and W has 2N rows (the gate/a rows first, then the up/b rows), so the
// threadgroup runs two multiplies with the same descriptor: their cooperative results share one layout, which pairs
// element i of one with element i of the other.
// ---------------------------------------------------------------------------------------------------------------------

constant int EPI [[function_constant(0)]];
constant bool HAS_BIAS [[function_constant(1)]];
constant int EPI_STORE = 0, EPI_SWIGLU = 1, EPI_GLU = 2, EPI_SILU = 3, EPI_RESIDUAL = 4, EPI_FLOAT = 5;

struct GemmParams {
    int M, N, K;
    float scale;
};

inline float silu(float x) { return x / (1.0f + exp(-x)); }
inline float sigmoid(float x) { return 1.0f / (1.0f + exp(-x)); }

// The tile (TM x TN, NSG simdgroups) is a template parameter; the engine picks one per shape (see Engine.gemmTile).
template <int TM, int TN, int NSG>
kernel void gemm(device const half *X [[buffer(0)]],
                 device const half *W [[buffer(1)]],
                 device const float *bias [[buffer(2)]],
                 device void *out [[buffer(3)]],
                 constant GemmParams &p [[buffer(4)]],
                 uint2 tg [[threadgroup_position_in_grid]])
{
    const bool paired = EPI == EPI_SWIGLU || EPI == EPI_GLU;
    const int m0 = tg.y * TM, n0 = tg.x * TN;

    auto tX = tensor<device half, dextents<int32_t, 2>, tensor_inline>((device half *)X, dextents<int32_t, 2>(p.K, p.M));
    auto tW = tensor<device half, dextents<int32_t, 2>, tensor_inline>((device half *)W,
                                                                       dextents<int32_t, 2>(p.K, paired ? 2 * p.N : p.N));
    constexpr auto desc = matmul2d_descriptor(TM, TN, static_cast<int>(dynamic_extent), false, true, false);
    matmul2d<desc, execution_simdgroups<NSG>> op;

    auto mX = tX.slice(0, m0);
    auto mW = tW.slice(0, n0);
    auto acc = op.template get_destination_cooperative_tensor<decltype(mX), decltype(mW), float>();
    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i)
        if (acc.is_valid_element(i)) acc[i] = 0;
    op.run(mX, mW, acc);

    if (paired) {
        auto mW2 = tW.slice(0, n0 + p.N);
        auto acc2 = op.template get_destination_cooperative_tensor<decltype(mX), decltype(mW2), float>();
        _Pragma("unroll")
        for (uint16_t i = 0; i < acc2.get_capacity(); ++i)
            if (acc2.is_valid_element(i)) acc2[i] = 0;
        op.run(mX, mW2, acc2);
        device half *Y = (device half *)out;
        _Pragma("unroll")
        for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
            if (!acc.is_valid_element(i)) continue;
            auto idx = acc.get_multidimensional_index(i);  // (n, m) within the tile
            int n = n0 + idx[0], m = m0 + idx[1];
            if (n >= p.N || m >= p.M) continue;
            float a = acc[i], b = acc2[i];
            if (HAS_BIAS) { a += bias[n]; b += bias[n + p.N]; }
            Y[m * p.N + n] = half(EPI == EPI_SWIGLU ? silu(a) * b : a * sigmoid(b));
        }
        return;
    }

    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (!acc.is_valid_element(i)) continue;
        auto idx = acc.get_multidimensional_index(i);
        int n = n0 + idx[0], m = m0 + idx[1];
        if (n >= p.N || m >= p.M) continue;
        float y = acc[i];
        if (HAS_BIAS) y += bias[n];
        if (EPI == EPI_RESIDUAL) {
            device float *R = (device float *)out;
            R[m * p.N + n] += p.scale * y;
        } else if (EPI == EPI_FLOAT) {
            ((device float *)out)[m * p.N + n] = y;
        } else {
            ((device half *)out)[m * p.N + n] = half(EPI == EPI_SILU ? silu(y) : y);
        }
    }
}

template [[host_name("gemm_64x32_4")]] kernel void gemm<64, 32, 4>(device const half *, device const half *,
    device const float *, device void *, constant GemmParams &, uint2);
template [[host_name("gemm_32x32_4")]] kernel void gemm<32, 32, 4>(device const half *, device const half *,
    device const float *, device void *, constant GemmParams &, uint2);
template [[host_name("gemm_32x64_4")]] kernel void gemm<32, 64, 4>(device const half *, device const half *,
    device const float *, device void *, constant GemmParams &, uint2);
template [[host_name("gemm_64x64_4")]] kernel void gemm<64, 64, 4>(device const half *, device const half *,
    device const float *, device void *, constant GemmParams &, uint2);
template [[host_name("gemm_128x64_4")]] kernel void gemm<128, 64, 4>(device const half *, device const half *,
    device const float *, device void *, constant GemmParams &, uint2);
template [[host_name("gemm_16x32_4")]] kernel void gemm<16, 32, 4>(device const half *, device const half *,
    device const float *, device void *, constant GemmParams &, uint2);
template [[host_name("gemm_32x16_4")]] kernel void gemm<32, 16, 4>(device const half *, device const half *,
    device const float *, device void *, constant GemmParams &, uint2);
template [[host_name("gemm_16x64_4")]] kernel void gemm<16, 64, 4>(device const half *, device const half *,
    device const float *, device void *, constant GemmParams &, uint2);
template [[host_name("gemm_32x32_2")]] kernel void gemm<32, 32, 2>(device const half *, device const half *,
    device const float *, device void *, constant GemmParams &, uint2);
template [[host_name("gemm_64x32_2")]] kernel void gemm<64, 32, 2>(device const half *, device const half *,
    device const float *, device void *, constant GemmParams &, uint2);
template [[host_name("gemm_16x32_2")]] kernel void gemm<16, 32, 2>(device const half *, device const half *,
    device const float *, device void *, constant GemmParams &, uint2);
template [[host_name("gemm_32x128_4")]] kernel void gemm<32, 128, 4>(device const half *, device const half *,
    device const float *, device void *, constant GemmParams &, uint2);
template [[host_name("gemm_64x128_4")]] kernel void gemm<64, 128, 4>(device const half *, device const half *,
    device const float *, device void *, constant GemmParams &, uint2);
template [[host_name("gemm_128x32_4")]] kernel void gemm<128, 32, 4>(device const half *, device const half *,
    device const float *, device void *, constant GemmParams &, uint2);
template [[host_name("gemm_64x64_8")]] kernel void gemm<64, 64, 8>(device const half *, device const half *,
    device const float *, device void *, constant GemmParams &, uint2);
template [[host_name("gemm_128x64_8")]] kernel void gemm<128, 64, 8>(device const half *, device const half *,
    device const float *, device void *, constant GemmParams &, uint2);
template [[host_name("gemm_128x128_8")]] kernel void gemm<128, 128, 8>(device const half *, device const half *,
    device const float *, device void *, constant GemmParams &, uint2);

// ---------------------------------------------------------------------------------------------------------------------
// Decoder state, shared by every per-token kernel. The decoder's steps are encoded many at a time without waiting for
// the CPU; once a step writes the end token, `done` is set and every later kernel returns at once.
//
// A step feeds in M consecutive tokens ending at position `pos` (row i is position pos - (M - 1) + i): the first step
// feeds the whole prompt at once (its matrices are read once for all its tokens), every later step one token.
// ---------------------------------------------------------------------------------------------------------------------

struct DecState {
    int pos;        // position of the last token being fed in
    int done;
    int promptLen;
    int maxLen;
    int eos;
    int pad[3];
};

constant bool GATED [[function_constant(2)]];
constant bool GATED_ = is_function_constant_defined(GATED) ? GATED : false;

inline bool skip_step(device const DecState *st) { return GATED_ && st->done; }

// Decoder rows fed per step at most (the prompt is 6 tokens).
constant int MAX_ROWS = 8;

// ---------------------------------------------------------------------------------------------------------------------
// RMSNorm of fp32 rows into fp16 rows (the input of the next matrix multiply).
// ---------------------------------------------------------------------------------------------------------------------

struct NormParams {
    int D;
    float eps;
};

kernel void rmsnorm_rows(device const float *x [[buffer(0)]],
                         device const float *w [[buffer(1)]],
                         device half *y [[buffer(2)]],
                         constant NormParams &p [[buffer(3)]],
                         uint row [[threadgroup_position_in_grid]],
                         uint tid [[thread_position_in_threadgroup]],
                         uint tpg [[threads_per_threadgroup]],
                         uint lane [[thread_index_in_simdgroup]],
                         uint sg [[simdgroup_index_in_threadgroup]])
{
    threadgroup float part[32];
    device const float *xr = x + row * p.D;
    float ss = 0;
    for (int i = tid; i < p.D; i += tpg) ss += xr[i] * xr[i];
    ss = simd_sum(ss);
    if (lane == 0) part[sg] = ss;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (sg == 0) {
        float t = lane < (tpg + 31) / 32 ? part[lane] : 0.0f;
        t = simd_sum(t);
        if (lane == 0) part[0] = t;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const float r = rsqrt(part[0] / p.D + p.eps);
    device half *yr = y + row * p.D;
    for (int i = tid; i < p.D; i += tpg) yr[i] = half(xr[i] * r * w[i]);
}

// ---------------------------------------------------------------------------------------------------------------------
// Matrix-vector products for the decoder: y[v][N] = W[N, K] · x[v][K] for the M (<= NV) rows v of a step, over quantised
// weights, so each token reads far fewer bytes. Epilogues as in `gemm`: EPI_STORE, EPI_SWIGLU (W has 2N rows),
// EPI_RESIDUAL, EPI_FLOAT. Rows are strided by K (x) and N (y). The weights of a group are loaded once for all rows.
//
// With NORM, x is the fp32 residual stream and the product includes the RMSNorm in front of it: each lane scales the x
// values it reads by the norm's weight, and the 1/rms factor comes from the squares of those same values, so the norm
// costs no extra pass. (Folding the weight into W before quantising would be cheaper still, but a few large norm
// weights then set each row's scale and cost the other columns precision: 16 of 200 test transcripts changed.)
//
// Each simdgroup owns GV_ROWS output rows (template parameter, chosen per shape by the engine).
// ---------------------------------------------------------------------------------------------------------------------

constant bool NORM [[function_constant(4)]];
constant bool NORM_ = is_function_constant_defined(NORM) ? NORM : false;

struct GemvParams {
    int N, K;
    int M;        // rows fed this step (<= NV)
    float scale;  // EPI_RESIDUAL multiplier
    float eps;    // NORM epsilon
};

template <int GV_ROWS, int NV>
inline void gemv_store(thread float (&acc)[GV_ROWS][NV], thread float (&acc2)[GV_ROWS][NV], thread float (&ss)[NV],
                       device void *out, constant GemvParams &p, int M, int row0, uint lane)
{
    const bool paired = EPI == EPI_SWIGLU;
    for (int v = 0; v < NV; ++v) {
        if (v >= M) break;
        const float inv = NORM_ ? rsqrt(simd_sum(ss[v]) / p.K + p.eps) : 1.0f;
        for (int r = 0; r < GV_ROWS; ++r) {
            const float a = simd_sum(acc[r][v]) * inv;
            const float b = paired ? simd_sum(acc2[r][v]) * inv : 0.0f;
            if (lane != 0) continue;
            const int n = row0 + r, o = v * p.N + n;
            if (EPI == EPI_SWIGLU) ((device half *)out)[o] = half(silu(a) * b);
            else if (EPI == EPI_RESIDUAL) ((device float *)out)[o] += p.scale * a;
            else if (EPI == EPI_FLOAT) ((device float *)out)[o] = a;
            else ((device half *)out)[o] = half(a);
        }
    }
}

// int8 weights, one fp32 scale per row (w = q * scale). Each lane reads 16 weights at a time; K must be a multiple of 512.
template <int GV_ROWS, int NV>
kernel void gemv_q8(device const char *W [[buffer(0)]],
                    device const void *xin [[buffer(1)]],
                    device const float *rowScale [[buffer(2)]],
                    device void *out [[buffer(3)]],
                    constant GemvParams &p [[buffer(4)]],
                    device const DecState *st [[buffer(5)]],
                    device const float *normW [[buffer(6)]],
                    uint tg [[threadgroup_position_in_grid]],
                    uint lane [[thread_index_in_simdgroup]],
                    uint sg [[simdgroup_index_in_threadgroup]],
                    uint nsg [[simdgroups_per_threadgroup]])
{
    if (skip_step(st)) return;
    const bool paired = EPI == EPI_SWIGLU;
    const int row0 = (tg * nsg + sg) * GV_ROWS;
    if (row0 >= p.N) return;
    const int M = NV == 1 ? 1 : p.M;
    float acc[GV_ROWS][NV], acc2[GV_ROWS][NV], ss[NV];
    for (int v = 0; v < NV; ++v) {
        ss[v] = 0;
        for (int r = 0; r < GV_ROWS; ++r) { acc[r][v] = 0; acc2[r][v] = 0; }
    }
    for (int k = lane * 16; k < p.K; k += 512) {
        for (int v = 0; v < NV; ++v) {
            if (v >= M) break;
            float4 x0, x1, x2, x3;
            if (NORM_) {
                device const float4 *xf = (device const float4 *)((device const float *)xin + v * p.K + k);
                x0 = xf[0]; x1 = xf[1]; x2 = xf[2]; x3 = xf[3];
                ss[v] += dot(x0, x0) + dot(x1, x1) + dot(x2, x2) + dot(x3, x3);
                device const float4 *nw = (device const float4 *)(normW + k);
                x0 *= nw[0]; x1 *= nw[1]; x2 *= nw[2]; x3 *= nw[3];
            } else {
                device const half4 *xh = (device const half4 *)((device const half *)xin + v * p.K + k);
                x0 = float4(xh[0]); x1 = float4(xh[1]); x2 = float4(xh[2]); x3 = float4(xh[3]);
            }
            _Pragma("unroll")
            for (int r = 0; r < GV_ROWS; ++r) {
                for (int half_ = 0; half_ < (paired ? 2 : 1); ++half_) {
                    const int row = row0 + r + half_ * p.N;
                    const uint4 w = *(device const uint4 *)(W + row * p.K + k);
                    const float d = (dot(float4(as_type<char4>(w.x)), x0) + dot(float4(as_type<char4>(w.y)), x1)
                                   + dot(float4(as_type<char4>(w.z)), x2) + dot(float4(as_type<char4>(w.w)), x3)) * rowScale[row];
                    if (half_ == 0) acc[r][v] += d; else acc2[r][v] += d;
                }
            }
        }
    }
    gemv_store<GV_ROWS, NV>(acc, acc2, ss, out, p, M, row0, lane);
}

// 4-bit weights: each row is split into groups of 32 along K, and each group has its own scale and offset
// (w = q * scale + offset, q in 0..15). A group is one 16-byte load: byte j holds element j in its low nibble and
// element j + 16 in its high nibble. Each lane takes whole groups, so its 32 x values serve all its rows; the offset
// term needs only their sum. (Groups of 64 read 10% fewer bytes, ~4% faster per token, but moved further from fp16:
// 158 of 200 test transcripts identical against 163 for 32.)
template <int GV_ROWS, int NV>
kernel void gemv_q4(device const uint4 *W [[buffer(0)]],
                    device const void *xin [[buffer(1)]],
                    device const half2 *sm [[buffer(2)]],
                    device void *out [[buffer(3)]],
                    constant GemvParams &p [[buffer(4)]],
                    device const DecState *st [[buffer(5)]],
                    device const float *normW [[buffer(6)]],
                    uint tg [[threadgroup_position_in_grid]],
                    uint lane [[thread_index_in_simdgroup]],
                    uint sg [[simdgroup_index_in_threadgroup]],
                    uint nsg [[simdgroups_per_threadgroup]])
{
    if (skip_step(st)) return;
    const bool paired = EPI == EPI_SWIGLU;
    const int row0 = (tg * nsg + sg) * GV_ROWS;
    if (row0 >= p.N) return;
    const int G = p.K / 32, M = NV == 1 ? 1 : p.M;
    float acc[GV_ROWS][NV], acc2[GV_ROWS][NV], ss[NV];
    for (int v = 0; v < NV; ++v) {
        ss[v] = 0;
        for (int r = 0; r < GV_ROWS; ++r) { acc[r][v] = 0; acc2[r][v] = 0; }
    }
    for (int g = lane; g < G; g += 32) {
        for (int v = 0; v < NV; ++v) {
            if (v >= M) break;
            float4 xv[8];
            if (NORM_) {
                device const float4 *xf = (device const float4 *)((device const float *)xin + v * p.K + g * 32);
                device const float4 *nw = (device const float4 *)(normW + g * 32);
                _Pragma("unroll")
                for (int i = 0; i < 8; ++i) { xv[i] = xf[i]; ss[v] += dot(xv[i], xv[i]); xv[i] *= nw[i]; }
            } else {
                device const half4 *xh = (device const half4 *)((device const half *)xin + v * p.K + g * 32);
                _Pragma("unroll")
                for (int i = 0; i < 8; ++i) xv[i] = float4(xh[i]);
            }
            float4 xs4 = 0;
            _Pragma("unroll")
            for (int i = 0; i < 8; ++i) xs4 += xv[i];
            const float xsum = xs4.x + xs4.y + xs4.z + xs4.w;
            _Pragma("unroll")
            for (int r = 0; r < GV_ROWS; ++r) {
                for (int half_ = 0; half_ < (paired ? 2 : 1); ++half_) {
                    const int row = row0 + r + half_ * p.N;
                    const uint4 w = W[row * G + g];
                    const float2 m = float2(sm[row * G + g]);
                    const uchar4 b0 = as_type<uchar4>(w.x), b1 = as_type<uchar4>(w.y), b2 = as_type<uchar4>(w.z), b3 = as_type<uchar4>(w.w);
                    const float d = dot(float4(b0 & 15), xv[0]) + dot(float4(b1 & 15), xv[1]) + dot(float4(b2 & 15), xv[2])
                                  + dot(float4(b3 & 15), xv[3]) + dot(float4(b0 >> 4), xv[4]) + dot(float4(b1 >> 4), xv[5])
                                  + dot(float4(b2 >> 4), xv[6]) + dot(float4(b3 >> 4), xv[7]);
                    const float val = m.x * d + m.y * xsum;
                    if (half_ == 0) acc[r][v] += val; else acc2[r][v] += val;
                }
            }
        }
    }
    gemv_store<GV_ROWS, NV>(acc, acc2, ss, out, p, M, row0, lane);
}

template [[host_name("gemv_q8_r1")]] kernel void gemv_q8<1, 1>(device const char *, device const void *,
    device const float *, device void *, constant GemvParams &, device const DecState *, device const float *, uint, uint, uint, uint);
template [[host_name("gemv_q8_r2")]] kernel void gemv_q8<2, 1>(device const char *, device const void *,
    device const float *, device void *, constant GemvParams &, device const DecState *, device const float *, uint, uint, uint, uint);
template [[host_name("gemv_q8_r4")]] kernel void gemv_q8<4, 1>(device const char *, device const void *,
    device const float *, device void *, constant GemvParams &, device const DecState *, device const float *, uint, uint, uint, uint);
template [[host_name("gemv_q8_r8")]] kernel void gemv_q8<8, 1>(device const char *, device const void *,
    device const float *, device void *, constant GemvParams &, device const DecState *, device const float *, uint, uint, uint, uint);
template [[host_name("gemv_q8_r1_rows")]] kernel void gemv_q8<1, 8>(device const char *, device const void *,
    device const float *, device void *, constant GemvParams &, device const DecState *, device const float *, uint, uint, uint, uint);
template [[host_name("gemv_q4_r1")]] kernel void gemv_q4<1, 1>(device const uint4 *, device const void *,
    device const half2 *, device void *, constant GemvParams &, device const DecState *, device const float *, uint, uint, uint, uint);
template [[host_name("gemv_q4_r2")]] kernel void gemv_q4<2, 1>(device const uint4 *, device const void *,
    device const half2 *, device void *, constant GemvParams &, device const DecState *, device const float *, uint, uint, uint, uint);
template [[host_name("gemv_q4_r4")]] kernel void gemv_q4<4, 1>(device const uint4 *, device const void *,
    device const half2 *, device void *, constant GemvParams &, device const DecState *, device const float *, uint, uint, uint, uint);
template [[host_name("gemv_q4_r8")]] kernel void gemv_q4<8, 1>(device const uint4 *, device const void *,
    device const half2 *, device void *, constant GemvParams &, device const DecState *, device const float *, uint, uint, uint, uint);
template [[host_name("gemv_q4_r1_rows")]] kernel void gemv_q4<1, 8>(device const uint4 *, device const void *,
    device const half2 *, device void *, constant GemvParams &, device const DecState *, device const float *, uint, uint, uint, uint);

// 4-bit quantisation of fp16 rows in groups of 32 (layout as gemv_q4 reads it), with each group's scale and offset from
// its range. Run once at load; one thread per group.
kernel void quantize_rows_q4(device const half *W [[buffer(0)]],
                             device uchar *Q [[buffer(1)]],
                             device half2 *SM [[buffer(2)]],
                             constant int &K [[buffer(3)]],
                             uint2 gid [[thread_position_in_grid]])  // (group, row)
{
    const int G = K / 32, g = gid.x, row = gid.y;
    if (g >= G) return;
    device const half *w = W + size_t(row) * K + g * 32;
    float lo = 65504.0f, hi = -65504.0f;
    for (int j = 0; j < 32; ++j) { lo = min(lo, float(w[j])); hi = max(hi, float(w[j])); }
    const half2 m = half2(half((hi - lo) / 15.0f), half(lo));
    const float scale = float(m.x), offset = float(m.y), inv = scale > 0 ? 1.0f / scale : 0.0f;
    device uchar *q = Q + (size_t(row) * G + g) * 16;
    for (int j = 0; j < 16; ++j) {
        const int a = int(clamp(rint((float(w[j]) - offset) * inv), 0.0f, 15.0f));
        const int b = int(clamp(rint((float(w[j + 16]) - offset) * inv), 0.0f, 15.0f));
        q[j] = uchar(a | (b << 4));
    }
    SM[size_t(row) * G + g] = m;
}

// Symmetric int8 quantisation of fp16 rows, one scale per row (run once at load). One threadgroup of 256 per row.
kernel void quantize_rows(device const half *W [[buffer(0)]],
                          device char *Q [[buffer(1)]],
                          device float *S [[buffer(2)]],
                          constant int &K [[buffer(3)]],
                          uint row [[threadgroup_position_in_grid]],
                          uint tid [[thread_position_in_threadgroup]],
                          uint lane [[thread_index_in_simdgroup]],
                          uint sg [[simdgroup_index_in_threadgroup]])
{
    threadgroup float part[8];
    device const half *w = W + size_t(row) * K;
    float mx = 0;
    for (int i = tid; i < K; i += 256) mx = max(mx, abs(float(w[i])));
    mx = simd_max(mx);
    if (lane == 0) part[sg] = mx;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float M = 0;
    for (int g = 0; g < 8; ++g) M = max(M, part[g]);
    const float inv = M > 0 ? 127.0f / M : 0.0f;
    for (int i = tid; i < K; i += 256) Q[size_t(row) * K + i] = char(clamp(rint(float(w[i]) * inv), -127.0f, 127.0f));
    if (tid == 0) S[row] = M / 127.0f;
}

// ---------------------------------------------------------------------------------------------------------------------
// Per-head RMSNorm of Q and K, then rotary position embedding (rotate-half form), in place.
// One simdgroup per (row, head); heads [0, qHeads) are Q at qOff, the next kHeads are K at kOff.
// ---------------------------------------------------------------------------------------------------------------------

struct NormRopeParams {
    int rowStride;
    int qHeads, kHeads;
    int qOff, kOff;
    int pos0;
    int rope;
    float eps;
};

template <int HD>
kernel void qk_norm_rope(device half *buf [[buffer(0)]],
                         device const float *qw [[buffer(1)]],
                         device const float *kw [[buffer(2)]],
                         device const float *cosT [[buffer(3)]],
                         device const float *sinT [[buffer(4)]],
                         constant NormRopeParams &p [[buffer(5)]],
                         uint2 tg [[threadgroup_position_in_grid]],
                         uint lane [[thread_index_in_simdgroup]])
{
    constexpr int PER = HD / 32, HALF = HD / 2;
    threadgroup float t[HD];
    const int row = tg.x, h = tg.y;
    const bool isQ = h < p.qHeads;
    device half *v = buf + row * p.rowStride + (isQ ? p.qOff + h * HD : p.kOff + (h - p.qHeads) * HD);
    device const float *w = isQ ? qw : kw;
    float x[PER];
    float ss = 0;
    for (int i = 0; i < PER; ++i) { x[i] = float(v[lane + 32 * i]); ss += x[i] * x[i]; }
    const float r = rsqrt(simd_sum(ss) / HD + p.eps);
    for (int i = 0; i < PER; ++i) { const int d = lane + 32 * i; x[i] *= r * w[d]; t[d] = x[i]; }
    if (p.rope) {
        simdgroup_barrier(mem_flags::mem_threadgroup);
        const int pos = p.pos0 + row;
        for (int i = 0; i < PER; ++i) {
            const int d = lane + 32 * i, f = d % HALF;
            const float c = cosT[pos * HALF + f], s = sinT[pos * HALF + f];
            const float partner = d < HALF ? -t[d + HALF] : t[d - HALF];
            x[i] = x[i] * c + partner * s;
        }
    }
    for (int i = 0; i < PER; ++i) v[lane + 32 * i] = half(x[i]);
}

template [[host_name("qk_norm_rope96")]] kernel void qk_norm_rope<96>(device half *, device const float *, device const float *,
    device const float *, device const float *, constant NormRopeParams &, uint2, uint);
template [[host_name("qk_norm_rope128")]] kernel void qk_norm_rope<128>(device half *, device const float *, device const float *,
    device const float *, device const float *, constant NormRopeParams &, uint2, uint);

// Encoder self-attention (bidirectional), flash-style. qkv: half [T(+32 padding rows), 3D] = q | k | v. out: half [T, D].
// Grid (ceil(T / 32), heads), 4 simdgroups: each simdgroup owns 8 queries. Keys and values stream through threadgroup
// memory 32 at a time (rows past T are zeros), scores and outputs use 8x8 simdgroup matrix multiplies, and the softmax
// runs online per row. Output rows are rescaled by multiplying with a diagonal matrix.
kernel void attn_enc(device const half *qkv [[buffer(0)]],
                     device half *out [[buffer(1)]],
                     constant int &T [[buffer(2)]],
                     uint2 tg [[threadgroup_position_in_grid]],
                     uint tid [[thread_index_in_threadgroup]],
                     uint lane [[thread_index_in_simdgroup]],
                     uint sg [[simdgroup_index_in_threadgroup]])
{
    constexpr int HD = 96, D = 768, ST = 3 * D, BK = 32, DT = HD / 8;
    const int h = tg.y, q0 = tg.x * 32 + sg * 8;
    threadgroup half kv[2 * BK * HD];      // K block | V block; reused for the output at the end
    threadgroup float scores[4][8 * BK];
    threadgroup half probs[4][8 * BK];
    threadgroup float diag[4][64];
    threadgroup half *Ks = kv, *Vs = kv + BK * HD;

    simdgroup_half8x8 Q[DT];
    for (int d = 0; d < DT; ++d) simdgroup_load(Q[d], qkv + size_t(q0) * ST + h * HD + d * 8, ST);
    simdgroup_float8x8 O[DT];
    for (int d = 0; d < DT; ++d) O[d] = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);

    const float scale = rsqrt(float(HD));
    const int r = lane / 4, c0 = (lane % 4) * 8;  // this lane's row of the 8 and its 8 columns of the 32
    float m = -1e30f, l = 0;
    for (int k0 = 0; k0 < T; k0 += BK) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (int i = tid; i < BK * HD / 4; i += 128) {
            const int row = i / (HD / 4), col = (i % (HD / 4)) * 4, j = k0 + row;
            half4 kk = 0, vv = 0;
            if (j < T) {
                kk = *(device const half4 *)(qkv + size_t(j) * ST + D + h * HD + col);
                vv = *(device const half4 *)(qkv + size_t(j) * ST + 2 * D + h * HD + col);
            }
            *(threadgroup half4 *)(Ks + row * HD + col) = kk;
            *(threadgroup half4 *)(Vs + row * HD + col) = vv;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        // scores (8 x 32) = Q (8 x 96) . K^T
        for (int jt = 0; jt < BK / 8; ++jt) {
            simdgroup_float8x8 acc = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
            for (int d = 0; d < DT; ++d) {
                simdgroup_half8x8 kt;
                simdgroup_load(kt, Ks + jt * 8 * HD + d * 8, HD, ulong2(0, 0), true);
                simdgroup_multiply_accumulate(acc, Q[d], kt, acc);
            }
            simdgroup_store(acc, scores[sg] + jt * 8, BK);
        }
        simdgroup_barrier(mem_flags::mem_threadgroup);

        // online softmax over this block; the 4 lanes of a row share its max and sum
        float sv[8], mx = -1e30f;
        for (int c = 0; c < 8; ++c) {
            sv[c] = k0 + c0 + c < T ? scores[sg][r * BK + c0 + c] * scale : -1e30f;
            mx = max(mx, sv[c]);
        }
        mx = max(mx, simd_shuffle_xor(mx, 1));
        mx = max(mx, simd_shuffle_xor(mx, 2));
        const float mn = max(m, mx), corr = exp(m - mn);
        float sum = 0;
        for (int c = 0; c < 8; ++c) {
            const float pk = exp(sv[c] - mn);
            probs[sg][r * BK + c0 + c] = half(pk);
            sum += pk;
        }
        sum += simd_shuffle_xor(sum, 1);
        sum += simd_shuffle_xor(sum, 2);
        l = l * corr + sum;
        m = mn;
        if (lane % 4 == 0)
            for (int c = 0; c < 8; ++c) diag[sg][r * 8 + c] = c == r ? corr : 0.0f;
        simdgroup_barrier(mem_flags::mem_threadgroup);

        // O = diag(corr) . O + P (8 x 32) . V (32 x 96)
        simdgroup_float8x8 dm;
        simdgroup_load(dm, diag[sg], 8);
        simdgroup_half8x8 P[BK / 8];
        for (int kt = 0; kt < BK / 8; ++kt) simdgroup_load(P[kt], probs[sg] + kt * 8, BK);
        for (int d = 0; d < DT; ++d) {
            simdgroup_multiply(O[d], dm, O[d]);
            for (int kt = 0; kt < BK / 8; ++kt) {
                simdgroup_half8x8 vt;
                simdgroup_load(vt, Vs + kt * 8 * HD + d * 8, HD);
                simdgroup_multiply_accumulate(O[d], P[kt], vt, O[d]);
            }
        }
    }

    // O / l, through threadgroup memory (the K/V block space) to fp16 rows
    if (lane % 4 == 0)
        for (int c = 0; c < 8; ++c) diag[sg][r * 8 + c] = c == r ? 1.0f / l : 0.0f;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    simdgroup_float8x8 dm;
    simdgroup_load(dm, diag[sg], 8);
    threadgroup float *o = (threadgroup float *)kv + sg * 8 * HD;
    for (int d = 0; d < DT; ++d) {
        simdgroup_multiply(O[d], dm, O[d]);
        simdgroup_store(O[d], o + d * 8, HD);
    }
    simdgroup_barrier(mem_flags::mem_threadgroup);
    for (int i = lane; i < 8 * HD; i += 32) {
        const int row = i / HD, col = i % HD, t = q0 + row;
        if (t < T) out[size_t(t) * D + h * HD + col] = half(o[i]);
    }
}

// Depthwise convolution over time (kernel 9, BatchNorm folded in), then SiLU. g, y: half [T, C].
kernel void dwconv_silu(device const half *g [[buffer(0)]],
                        device const float *w [[buffer(1)]],
                        device const float *b [[buffer(2)]],
                        device half *y [[buffer(3)]],
                        constant int &T [[buffer(4)]],
                        uint2 gid [[thread_position_in_grid]])
{
    constexpr int C = 768, KS = 9, PAD = 4;
    const int c = gid.x, t = gid.y;
    if (c >= C || t >= T) return;
    float acc = b[c];
    for (int k = 0; k < KS; ++k) {
        const int s = t + k - PAD;
        if (s >= 0 && s < T) acc += w[c * KS + k] * float(g[s * C + c]);
    }
    y[t * C + c] = half(silu(acc));
}

// ---------------------------------------------------------------------------------------------------------------------
// Subsampler: 3x3 stride-2 convolutions over (time, mel), channel-last [time][freq][256].
// ---------------------------------------------------------------------------------------------------------------------

// Log-mel features on the GPU, exactly as Cohere's feature extractor makes them (dither off): pre-emphasis, a centred
// STFT with a 400-sample Hann window inside a 512-point frame (zero padded), power spectrum, Slaney mel filters, log.
// The DFT is a direct sum over the window's 400 samples against a table of window * cos / sin (fp32 throughout); each
// threadgroup does MF consecutive frames so the table is read once for all of them. 256 threads; thread k computes
// frequency bin k (and thread 0 bin 256 too). mel: float [T][128].
constant int MF = 8;

kernel void mel_frames(device const float *audio [[buffer(0)]],
                       device const float *C [[buffer(1)]],   // [400][257] window * cos
                       device const float *Sn [[buffer(2)]],  // [400][257] window * sin
                       device const float *F [[buffer(3)]],   // [128][257] mel filters
                       device float *mel [[buffer(4)]],
                       constant int2 &nt [[buffer(5)]],       // (samples, frames)
                       constant float2 &pg [[buffer(6)]],     // (pre-emphasis, log guard)
                       uint tg [[threadgroup_position_in_grid]],
                       uint tid [[thread_index_in_threadgroup]])
{
    constexpr int HOP = 160, WIN = 400, NB = 257, SPAN = HOP * (MF - 1) + WIN;
    threadgroup float xs[SPAN];
    threadgroup float pw[MF][NB];
    const int f0 = tg * MF, n = nt.x, T = nt.y;
    const int s0 = f0 * HOP - 200;  // frame f's window starts at f * hop - n_fft / 2 + (n_fft - win) / 2
    for (int i = tid; i < SPAN; i += 256) {
        const int t = s0 + i;
        float v = 0;
        if (t == 0) v = audio[0];
        else if (t > 0 && t < n) v = audio[t] - pg.x * audio[t - 1];
        xs[i] = v;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (int k = tid; k < NB; k += 256) {
        float re[MF], im[MF];
        for (int j = 0; j < MF; ++j) { re[j] = 0; im[j] = 0; }
        for (int i = 0; i < WIN; ++i) {
            const float c = C[i * NB + k], sn = Sn[i * NB + k];
            _Pragma("unroll")
            for (int j = 0; j < MF; ++j) { const float x = xs[j * HOP + i]; re[j] += x * c; im[j] += x * sn; }
        }
        for (int j = 0; j < MF; ++j) pw[j][k] = re[j] * re[j] + im[j] * im[j];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (int o = tid; o < 128 * MF; o += 256) {
        const int j = o / 128, b = o % 128, f = f0 + j;
        if (f >= T) continue;
        float m = 0;
        for (int k = 0; k < NB; ++k) m += pw[j][k] * F[b * NB + k];
        mel[f * 128 + b] = log(m + pg.y);
    }
}

// Per-bin mean and 1 / (unbiased std + eps) over the clip's frames. One threadgroup of 256 per bin.
kernel void mel_stats(device const float *mel [[buffer(0)]],
                      device float2 *stats [[buffer(1)]],
                      constant int &T [[buffer(2)]],
                      constant float &eps [[buffer(3)]],
                      uint b [[threadgroup_position_in_grid]],
                      uint tid [[thread_index_in_threadgroup]],
                      uint lane [[thread_index_in_simdgroup]],
                      uint sg [[simdgroup_index_in_threadgroup]])
{
    threadgroup float part[8];
    float s = 0;
    for (int t = tid; t < T; t += 256) s += mel[t * 128 + b];
    s = simd_sum(s);
    if (lane == 0) part[sg] = s;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float total = 0;
    for (int g = 0; g < 8; ++g) total += part[g];
    const float mean = total / T;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float v = 0;
    for (int t = tid; t < T; t += 256) { const float d = mel[t * 128 + b] - mean; v += d * d; }
    v = simd_sum(v);
    if (lane == 0) part[sg] = v;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0) {
        float var = 0;
        for (int g = 0; g < 8; ++g) var += part[g];
        stats[b] = float2(mean, 1.0f / (sqrt(var / (T - 1)) + eps));
    }
}

// First conv: 1 -> 256 channels, then SiLU, over the normalised features ((mel - mean) * inv per bin).
// mel: float [T][128] -> y: half [T1][64][256].
kernel void sub_conv0(device const float *mel [[buffer(0)]],
                      device const float *w [[buffer(1)]],
                      device const float *b [[buffer(2)]],
                      device half *y [[buffer(3)]],
                      constant int2 &dims [[buffer(4)]],  // (T, T1)
                      device const float2 *stats [[buffer(5)]],
                      uint3 gid [[thread_position_in_grid]])
{
    const int c = gid.x, f = gid.y, t = gid.z;
    if (t >= dims.y) return;
    float acc = b[c];
    for (int dt = 0; dt < 3; ++dt) {
        const int ti = 2 * t + dt - 1;
        if (ti < 0 || ti >= dims.x) continue;
        for (int df = 0; df < 3; ++df) {
            const int fi = 2 * f + df - 1;
            if (fi < 0 || fi >= 128) continue;
            acc += w[c * 9 + dt * 3 + df] * (mel[ti * 128 + fi] - stats[fi].x) * stats[fi].y;
        }
    }
    y[(t * 64 + f) * 256 + c] = half(silu(acc));
}

// Depthwise 3x3 stride-2 conv, no activation (the pointwise conv after it applies SiLU).
// x: half [Ti][Fi][256] -> y: half [To][Fi/2][256]. dims = (Ti, To, Fi).
kernel void sub_dw(device const half *x [[buffer(0)]],
                   device const float *w [[buffer(1)]],
                   device const float *b [[buffer(2)]],
                   device half *y [[buffer(3)]],
                   constant int3 &dims [[buffer(4)]],
                   uint3 gid [[thread_position_in_grid]])
{
    const int c = gid.x, f = gid.y, t = gid.z;
    const int Ti = dims.x, To = dims.y, Fi = dims.z, Fo = Fi / 2;
    if (t >= To || f >= Fo) return;
    float acc = b[c];
    for (int dt = 0; dt < 3; ++dt) {
        const int ti = 2 * t + dt - 1;
        if (ti < 0 || ti >= Ti) continue;
        for (int df = 0; df < 3; ++df) {
            const int fi = 2 * f + df - 1;
            if (fi < 0 || fi >= Fi) continue;
            acc += w[c * 9 + dt * 3 + df] * float(x[(ti * Fi + fi) * 256 + c]);
        }
    }
    y[(t * Fo + f) * 256 + c] = half(acc);
}

// ---------------------------------------------------------------------------------------------------------------------
// Decoder per-token kernels.
// ---------------------------------------------------------------------------------------------------------------------

// x[row] (float [M][1024]) = embedding of the token at that row's position. M x 1024 threads.
kernel void dec_embed(device const half *E [[buffer(0)]],
                      device const int *tokens [[buffer(1)]],
                      device float *x [[buffer(2)]],
                      device const DecState *st [[buffer(3)]],
                      constant int &M [[buffer(4)]],
                      uint i [[thread_position_in_grid]])
{
    if (st->done) return;
    const int row = i / 1024, d = i % 1024;
    x[i] = float(E[tokens[st->pos - (M - 1) + row] * 1024 + d]);
}

// RMSNorm of one 128-wide head (weight w), then RoPE at `pos`, by one simdgroup: lane holds dimensions lane + 32 i.
// `t` is threadgroup scratch of 128 floats for the rotate-half partner.
inline void norm_rope128(device const half *v, device const float *w, device const float *cosT, device const float *sinT,
                         int pos, float eps, uint lane, threadgroup float *t, thread float *x)
{
    constexpr int HD = 128, PER = 4, HALF = 64;
    float ss = 0;
    for (int i = 0; i < PER; ++i) { x[i] = float(v[lane + 32 * i]); ss += x[i] * x[i]; }
    const float r = rsqrt(simd_sum(ss) / HD + eps);
    for (int i = 0; i < PER; ++i) { const int d = lane + 32 * i; x[i] *= r * w[d]; t[d] = x[i]; }
    simdgroup_barrier(mem_flags::mem_threadgroup);
    for (int i = 0; i < PER; ++i) {
        const int d = lane + 32 * i, f = d % HALF;
        const float c = cosT[pos * HALF + f], s = sinT[pos * HALF + f];
        x[i] = x[i] * c + (d < HALF ? -t[d + HALF] : t[d - HALF]) * s;
    }
}

// Q and K per-head norm + RoPE at each row's position; K and V written to the cache there (the prompt step; later steps
// do this inside dec_self_attn_one).
// qkv: half [M][2048] = q (8 x 128) | k (4 x 128) | v (4 x 128). cache: half [4][maxLen][128]. Grid (12, M) x 32.
kernel void dec_prep(device half *qkv [[buffer(0)]],
                     device const float *qw [[buffer(1)]],
                     device const float *kw [[buffer(2)]],
                     device const float *cosT [[buffer(3)]],
                     device const float *sinT [[buffer(4)]],
                     device half *cacheK [[buffer(5)]],
                     device half *cacheV [[buffer(6)]],
                     device const DecState *st [[buffer(7)]],
                     constant float &eps [[buffer(8)]],
                     constant int &M [[buffer(9)]],
                     uint2 tg [[threadgroup_position_in_grid]],
                     uint lane [[thread_index_in_simdgroup]])
{
    if (st->done) return;
    constexpr int HD = 128, PER = 4;
    threadgroup float t[HD];
    const int h = tg.x, row = tg.y, pos = st->pos - (M - 1) + row;
    const bool isQ = h < 8;
    device half *base = qkv + row * 2048;
    device half *v = base + (isQ ? h * HD : 1024 + (h - 8) * HD);
    float x[PER];
    norm_rope128(v, isQ ? qw : kw, cosT, sinT, pos, eps, lane, t, x);
    if (isQ) {
        for (int i = 0; i < PER; ++i) v[lane + 32 * i] = half(x[i]);
    } else {
        const int kvh = h - 8;
        device half *ck = cacheK + (kvh * st->maxLen + pos) * HD;
        device half *cv = cacheV + (kvh * st->maxLen + pos) * HD;
        device const half *vv = base + 1536 + kvh * HD;
        for (int i = 0; i < PER; ++i) { ck[lane + 32 * i] = half(x[i]); cv[lane + 32 * i] = vv[lane + 32 * i]; }
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// Decoder attention for one query and one head (head_dim 128), by a whole threadgroup of DA_SG simdgroups: each
// simdgroup takes every DA_SG-th block of 4 keys, its lanes split the 128 dimensions (4 each, so every key row is one
// coalesced 256-byte read), and keeps its own online softmax; the partial results are merged in threadgroup memory.
// `q` (threadgroup, 128 floats) is already scaled by 1/sqrt(128). Thread t < 128 returns output dimension t.
// ---------------------------------------------------------------------------------------------------------------------

constant int DA_SG = 32;

inline float attend_dec(threadgroup const float *q, device const half *K, device const half *V, int stride, int nkeys,
                        uint tid, uint lane, uint sg, threadgroup float *red)
{
    const float4 qv = *(threadgroup const float4 *)(q + lane * 4);
    float m = -1e30f, l = 0;
    float4 o = 0;
    for (int j0 = sg * 4; j0 < nkeys; j0 += DA_SG * 4) {
        float s[4];
        half4 v[4];
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) {
            const int j = min(j0 + u, nkeys - 1);
            s[u] = dot(float4(*(device const half4 *)(K + j * stride + lane * 4)), qv);
            v[u] = *(device const half4 *)(V + j * stride + lane * 4);
        }
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) s[u] = j0 + u < nkeys ? simd_sum(s[u]) : -1e30f;
        const float mn = max(m, max(max(s[0], s[1]), max(s[2], s[3])));
        const float corr = exp(m - mn);
        l *= corr;
        o *= corr;
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) {
            const float pk = exp(s[u] - mn);
            l += pk;
            o += pk * float4(v[u]);
        }
        m = mn;
    }
    // red: [DA_SG][128] partial outputs, then DA_SG maxima and DA_SG sums
    threadgroup float *rm = red + DA_SG * 128, *rl = rm + DA_SG;
    *(threadgroup float4 *)(red + sg * 128 + lane * 4) = o;
    if (lane == 0) { rm[sg] = m; rl[sg] = l; }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid >= 128) return 0;
    float M = -1e30f;
    for (int g = 0; g < DA_SG; ++g) M = max(M, rm[g]);
    float acc = 0, L = 0;
    for (int g = 0; g < DA_SG; ++g) {
        const float w = exp(rm[g] - M);
        acc += w * red[g * 128 + tid];
        L += w * rl[g];
    }
    return acc / L;
}

// Causal self-attention for each row over the cache up to its own position (grouped: head h reads KV head h / 2).
// Grid (8 heads, M rows) x DA_SG simdgroups.
kernel void dec_self_attn(device const half *qkv [[buffer(0)]],
                          device const half *cacheK [[buffer(1)]],
                          device const half *cacheV [[buffer(2)]],
                          device half *out [[buffer(3)]],
                          device const DecState *st [[buffer(4)]],
                          constant int &M [[buffer(5)]],
                          uint2 tg [[threadgroup_position_in_grid]],
                          uint tid [[thread_index_in_threadgroup]],
                          uint lane [[thread_index_in_simdgroup]],
                          uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    constexpr int HD = 128;
    threadgroup float q[HD];
    threadgroup float red[DA_SG * (HD + 2)];
    const int h = tg.x, row = tg.y, pos = st->pos - (M - 1) + row;
    if (tid < HD) q[tid] = float(qkv[row * 2048 + h * HD + tid]) * rsqrt(float(HD));
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const int kvh = h / 2;
    const float o = attend_dec(q, cacheK + kvh * st->maxLen * HD, cacheV + kvh * st->maxLen * HD, HD, pos + 1, tid, lane, sg, red);
    if (tid < HD) out[row * 1024 + h * HD + tid] = half(o);
}

// One-token step: dec_prep and dec_self_attn in one kernel. Head h's threadgroup norms and rotates its own query, and
// writes the key and value of KV head h / 2 at `pos` into the cache (heads 2k and 2k + 1 write the same values), then
// attends. Grid 8 x DA_SG simdgroups.
kernel void dec_self_attn_one(device const half *qkv [[buffer(0)]],
                              device const float *qw [[buffer(1)]],
                              device const float *kw [[buffer(2)]],
                              device const float *cosT [[buffer(3)]],
                              device const float *sinT [[buffer(4)]],
                              device half *cacheK [[buffer(5)]],
                              device half *cacheV [[buffer(6)]],
                              device const DecState *st [[buffer(7)]],
                              constant float &eps [[buffer(8)]],
                              device half *out [[buffer(9)]],
                              uint h [[threadgroup_position_in_grid]],
                              uint tid [[thread_index_in_threadgroup]],
                              uint lane [[thread_index_in_simdgroup]],
                              uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    constexpr int HD = 128, PER = 4;
    threadgroup float q[HD], tq[HD], tk[HD];
    threadgroup float red[DA_SG * (HD + 2)];
    const int pos = st->pos, kvh = h / 2;
    device half *ck = cacheK + kvh * st->maxLen * HD, *cv = cacheV + kvh * st->maxLen * HD;
    float x[PER];
    if (sg == 0) {
        norm_rope128(qkv + h * HD, qw, cosT, sinT, pos, eps, lane, tq, x);
        for (int i = 0; i < PER; ++i) q[lane + 32 * i] = x[i] * rsqrt(float(HD));
    } else if (sg == 1) {
        norm_rope128(qkv + 1024 + kvh * HD, kw, cosT, sinT, pos, eps, lane, tk, x);
        for (int i = 0; i < PER; ++i) ck[pos * HD + lane + 32 * i] = half(x[i]);
    } else if (sg == 2) {
        for (int i = 0; i < PER; ++i) cv[pos * HD + lane + 32 * i] = qkv[1536 + kvh * HD + lane + 32 * i];
    }
    threadgroup_barrier(mem_flags::mem_device | mem_flags::mem_threadgroup);
    const float o = attend_dec(q, ck, cv, HD, pos + 1, tid, lane, sg, red);
    if (tid < HD) out[h * HD + tid] = half(o);
}

// Cross-attention for each row: q-norm, then attention over the encoder's keys and values.
// kv: half [S][2048] = k (8 x 128, already normed) | v. Grid (8 heads, M rows) x DA_SG simdgroups.
kernel void dec_cross_attn(device const half *qin [[buffer(0)]],
                           device const float *qw [[buffer(1)]],
                           device const half *kv [[buffer(2)]],
                           device half *out [[buffer(3)]],
                           device const DecState *st [[buffer(4)]],
                           constant int &S [[buffer(5)]],
                           constant float &eps [[buffer(6)]],
                           uint2 tg [[threadgroup_position_in_grid]],
                           uint tid [[thread_index_in_threadgroup]],
                           uint lane [[thread_index_in_simdgroup]],
                           uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    constexpr int HD = 128, PER = 4;
    threadgroup float q[HD];
    threadgroup float red[DA_SG * (HD + 2)];
    const int h = tg.x, row = tg.y;
    if (sg == 0) {
        float x[PER];
        float ss = 0;
        for (int i = 0; i < PER; ++i) { x[i] = float(qin[row * 1024 + h * HD + lane + 32 * i]); ss += x[i] * x[i]; }
        const float r = rsqrt(simd_sum(ss) / HD + eps) * rsqrt(float(HD));
        for (int i = 0; i < PER; ++i) { const int d = lane + 32 * i; q[d] = x[i] * r * qw[d]; }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const float o = attend_dec(q, kv + h * HD, kv + 1024 + h * HD, 2048, S, tid, lane, sg, red);
    if (tid < HD) out[row * 1024 + h * HD + tid] = half(o);
}

// End of a step: the next token (greedy pick over the logits of the step's last row), written to tokens[pos + 1]; then
// either `done` (end token or length limit) or pos + 1 with that token's embedding loaded into x (row 0) for the next
// step. One threadgroup of 1024 threads (= decoder width). Ties go to the lowest id, as torch.argmax does.
kernel void dec_next(device const float *logits [[buffer(0)]],
                     device int *tokens [[buffer(1)]],
                     device DecState *st [[buffer(2)]],
                     constant int &V [[buffer(3)]],
                     device const half *E [[buffer(4)]],
                     device float *x [[buffer(5)]],
                     uint tid [[thread_position_in_threadgroup]],
                     uint lane [[thread_index_in_simdgroup]],
                     uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    threadgroup float bv[32];
    threadgroup int bi[32];
    threadgroup int next, finished;
    const int pos = st->pos;
    float best = -INFINITY;
    int idx = 0;
    for (int i = tid; i < V; i += 1024) {
        const float v = logits[i];
        if (v > best) { best = v; idx = i; }
    }
    for (int off = 16; off > 0; off >>= 1) {
        const float ov = simd_shuffle_down(best, off);
        const int oi = simd_shuffle_down(idx, off);
        if (ov > best || (ov == best && oi < idx)) { best = ov; idx = oi; }
    }
    if (lane == 0) { bv[sg] = best; bi[sg] = idx; }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0) {
        for (int s = 1; s < 32; ++s)
            if (bv[s] > best || (bv[s] == best && bi[s] < idx)) { best = bv[s]; idx = bi[s]; }
        tokens[pos + 1] = idx;
        next = idx;
        finished = idx == st->eos || pos + 2 >= st->maxLen;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (finished) {
        if (tid == 0) st->done = 1;
        return;
    }
    x[tid] = float(E[next * 1024 + tid]);
    if (tid == 0) st->pos = pos + 1;
}
