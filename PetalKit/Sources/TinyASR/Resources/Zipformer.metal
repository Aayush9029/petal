#include <metal_stdlib>
#include <metal_tensor>
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

using namespace metal;
using namespace mpp::tensor_ops;

constant int EPI_SWOOSHL         = 1; // Y[m, n] = half(swoosh_l(acc + b))
constant int EPI_SWOOSHR         = 2; // Y[m, n] = half(swoosh_r(acc + b))
constant int EPI_RESIDUAL        = 3; // Y[m, n] = half(float(Y[m, n]) + acc + b)
constant int EPI_GLU             = 4; // interleaved [A4, B4]: Y[m, n/2] = half4(a * sigmoid(b))
constant int EPI_RESIDUAL_BYPASS = 5; // X[m, n] = half(o + ((float(X[m, n]) + acc + b) - o) * bscale[n])
constant int EPI_STORE_VH        = 6; // Vh[(h*M + m)*12 + c] = half(acc + b) where h = n/12, c = n%12
constant int EPI_STORE_PH        = 7; // Ph[(h*M + m)*4 + c] = half(acc) where h = n/4, c = n%4
constant int EPI_STORE_F32       = 8; // outF32[m, n] = float(acc + b)
constant int EPI_NONLIN_AB       = 9; // interleaved [A4, B4]: Y[m, n/2] = half4(b * tanh(a))
constant int EPI_RESIDUAL_COPY   = 10; // out[m, n] = half(float(orig[m, n]) + acc + b)

struct GemmParams {
    int M, N, K, epilogue;
};

constant float LOG2E_C = 1.4426950408889634f;
constant float LN2_C   = 0.6931471805599453f;

inline float softplus_f(float x) {
    return max(x, 0.0f) + log2(1.0f + exp2(-abs(x) * LOG2E_C)) * LN2_C;
}

inline float swoosh_l_f(float x) {
    return softplus_f(x - 4.0f) - 0.08f * x - 0.035f;
}

inline float swoosh_r_f(float x) {
    return softplus_f(x - 1.0f) - 0.08f * x - 0.3132617f;
}

inline float4 softplus_f4(float4 x) {
    return max(x, 0.0f) + log2(1.0f + exp2(-abs(x) * LOG2E_C)) * LN2_C;
}

inline float4 swoosh_l_f4(float4 x) {
    return softplus_f4(x - 4.0f) - 0.08f * x - 0.035f;
}

inline float4 swoosh_r_f4(float4 x) {
    return softplus_f4(x - 1.0f) - 0.08f * x - 0.3132617f;
}

template <int TM, int TN, int NSG>
kernel void gemm(device const half *X [[buffer(0)]],
                 device const half *W [[buffer(1)]],
                 device const float *bias [[buffer(2)]],
                 device half *out [[buffer(3)]],
                 constant GemmParams &p [[buffer(4)]],
                 device const half *orig [[buffer(5)]],
                 device const float *bscale [[buffer(6)]],
                 uint2 tg [[threadgroup_position_in_grid]])
{
    const int epilogue = p.epilogue;
    const bool hasBias = epilogue != EPI_STORE_PH;
    const int m0 = int(tg.y) * TM;
    const int n0 = int(tg.x) * TN;
    if (m0 >= p.M || n0 >= p.N) return;

    auto tX = tensor<device half, dextents<int32_t, 2>, tensor_inline>(
        (device half *)X, dextents<int32_t, 2>(p.K, p.M));
    auto tW = tensor<device half, dextents<int32_t, 2>, tensor_inline>(
        (device half *)W, dextents<int32_t, 2>(p.K, p.N));

    constexpr auto desc = matmul2d_descriptor(TM, TN, static_cast<int>(dynamic_extent), false, true, false);
    matmul2d<desc, execution_simdgroups<NSG>> op;

    auto mX = tX.slice(0, m0);
    auto mW = tW.slice(0, n0);
    auto acc = op.template get_destination_cooperative_tensor<decltype(mX), decltype(mW), float>();
    op.run(mX, mW, acc);

    const bool inside = (m0 + TM <= p.M) && (n0 + TN <= p.N);

    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (!acc.is_valid_element(i)) continue;
        auto idx = acc.get_multidimensional_index(i);
        int n = n0 + idx[0], m = m0 + idx[1];
        if (!inside && (n >= p.N || m >= p.M)) continue;
        float y = acc[i];
        if (hasBias) y += bias[n];
        if (epilogue == EPI_RESIDUAL) {
            int off = m * p.N + n;
            out[off] = half(float(out[off]) + y);
        } else if (epilogue == EPI_RESIDUAL_COPY) {
            int off = m * p.N + n;
            out[off] = half(float(orig[off]) + y);
        } else if (epilogue == EPI_RESIDUAL_BYPASS) {
            int off = m * p.N + n;
            float xnew = float(out[off]) + y;
            float o = float(orig[off]);
            out[off] = half(fma(xnew - o, bscale[n], o));
        } else if (epilogue == EPI_SWOOSHL) {
            out[m * p.N + n] = half(swoosh_l_f(y));
        } else if (epilogue == EPI_SWOOSHR) {
            out[m * p.N + n] = half(swoosh_r_f(y));
        } else if (epilogue == EPI_STORE_VH) {
            int h = n / 12;
            int c = n - h * 12;
            out[(h * p.M + m) * 12 + c] = half(y);
        } else if (epilogue == EPI_STORE_PH) {
            int h = n >> 2;
            int c = n & 3;
            out[(h * p.M + m) * 4 + c] = half(y);
        } else if (epilogue == EPI_STORE_F32) {
            ((device float *)out)[m * p.N + n] = y;
        } else {
            out[m * p.N + n] = half(y);
        }
    }
}

#define INST_GEMM(TM, TN, NSG) \
template [[host_name("gemm_" #TM "x" #TN "_" #NSG)]] \
kernel void gemm<TM, TN, NSG>(device const half *, device const half *, device const float *, device half *, constant GemmParams &, device const half *, device const float *, uint2);

INST_GEMM(8, 32, 1)
INST_GEMM(16, 32, 2)
INST_GEMM(32, 32, 4)
INST_GEMM(32, 64, 4)

// Threadgroup K-split Metal 4 matmul2d GEMM with dynamic fused epilogues and vectorized half4/float4 stores.
//     Requires p.N % 4 == 0 (and p.N % 8 == 0 for EPI_GLU / EPI_NONLIN_AB).
template <int TM, int TN, int TK, int KSLICES>
kernel void gemm_tgk(device const half *X [[buffer(0)]],
                     device const half *W [[buffer(1)]],
                     device const float *bias [[buffer(2)]],
                     device half *out [[buffer(3)]],
                     constant GemmParams &p [[buffer(4)]],
                     device const half *orig [[buffer(5)]],
                     device const float *bscale [[buffer(6)]],
                     uint2 tg [[threadgroup_position_in_grid]],
                     uint simd_id [[simdgroup_index_in_threadgroup]],
                     uint tid [[thread_index_in_threadgroup]])
{
    const int epilogue = p.epilogue;
    const bool hasBias = epilogue != EPI_STORE_PH;
    const int m0 = int(tg.y) * TM;
    const int n0 = int(tg.x) * TN;
    if (m0 >= p.M || n0 >= p.N) return;

    const int kBlocks = (p.K + TK - 1) / TK;
    const int b0 = (int(simd_id) * kBlocks) / KSLICES;
    const int b1 = ((int(simd_id) + 1) * kBlocks) / KSLICES;
    const int k0 = b0 * TK;
    const int kEnd = min(b1 * TK, p.K);

    auto fullX = tensor<device half, dextents<int32_t, 2>, tensor_inline>(
        (device half *)X, dextents<int32_t, 2>(p.K, p.M));
    auto fullW = tensor<device half, dextents<int32_t, 2>, tensor_inline>(
        (device half *)W, dextents<int32_t, 2>(p.K, p.N));

    constexpr auto desc = matmul2d_descriptor(TM, TN, TK, false, true, false, matmul2d_descriptor::mode::multiply_accumulate);
    matmul2d<desc, execution_simdgroups<1>> op;

    auto sX0 = fullX.slice(0, m0);
    auto sW0 = fullW.slice(0, n0);
    auto acc = op.template get_destination_cooperative_tensor<decltype(sX0), decltype(sW0), float>();
    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (acc.is_valid_element(i)) acc[i] = 0.0f;
    }

    for (int k = k0; k < kEnd; k += TK) {
        auto sx = fullX.slice(k, m0);
        auto sw = fullW.slice(k, n0);
        op.run(sx, sw, acc);
    }

    threadgroup float sBuf[KSLICES][TM * TN];
    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (!acc.is_valid_element(i)) continue;
        auto idx = acc.get_multidimensional_index(i);
        sBuf[simd_id][idx[1] * TN + idx[0]] = acc[i];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    constexpr int TN4 = TN >> 2;
    const int nThreads = KSLICES * 32;

    if (epilogue == EPI_GLU || epilogue == EPI_NONLIN_AB) {
        // Interleaved 4-row blocks: [A0..3, B0..3, A4..7, B4..7, ...], p.N = 2 * outN.
        constexpr int TN8 = TN >> 3;
        const int totPairs = TM * TN8;
        const int outN = p.N >> 1;
        for (int idx = int(tid); idx < totPairs; idx += nThreads) {
            int lm = idx / TN8;
            int lp = idx % TN8;
            int gm = m0 + lm;
            int gnFull = n0 + (lp << 3);
            if (gm < p.M && gnFull < p.N) {
                int aIdx4 = lm * TN4 + (lp << 1);
                int bIdx4 = aIdx4 + 1;
                float4 a = *(device const float4 *)(bias + gnFull);
                float4 b = *(device const float4 *)(bias + gnFull + 4);
                _Pragma("unroll")
                for (int s = 0; s < KSLICES; ++s) {
                    a += ((threadgroup float4 *)sBuf[s])[aIdx4];
                    b += ((threadgroup float4 *)sBuf[s])[bIdx4];
                }
                float4 res = (epilogue == EPI_GLU)
                    ? (a / (1.0f + exp2(-b * LOG2E_C)))
                    : (b * tanh(a));
                int gnOut = gnFull >> 1;
                ((device half4 *)out)[(gm * outN + gnOut) >> 2] = half4(res);
            }
        }
        return;
    }

    const int tot4 = TM * TN4;
    for (int idx4 = int(tid); idx4 < tot4; idx4 += nThreads) {
        int lm = idx4 / TN4;
        int ln4 = idx4 % TN4;
        int gm = m0 + lm;
        int gn = n0 + (ln4 << 2);
        if (gm < p.M && gn < p.N) {
            float4 y = hasBias ? *(device const float4 *)(bias + gn) : float4(0.0f);
            _Pragma("unroll")
            for (int s = 0; s < KSLICES; ++s) {
                y += ((threadgroup float4 *)sBuf[s])[idx4];
            }
            if (epilogue == EPI_RESIDUAL) {
                int off4 = (gm * p.N + gn) >> 2;
                device half4 *out4 = (device half4 *)out;
                out4[off4] = half4(float4(out4[off4]) + y);
            } else if (epilogue == EPI_RESIDUAL_COPY) {
                int off4 = (gm * p.N + gn) >> 2;
                float4 o = float4(((device const half4 *)orig)[off4]);
                ((device half4 *)out)[off4] = half4(o + y);
            } else if (epilogue == EPI_RESIDUAL_BYPASS) {
                int off4 = (gm * p.N + gn) >> 2;
                device half4 *out4 = (device half4 *)out;
                float4 xnew = float4(out4[off4]) + y;
                float4 o = float4(((device const half4 *)orig)[off4]);
                float4 bs = *(device const float4 *)(bscale + gn);
                out4[off4] = half4(fma(xnew - o, bs, o));
            } else if (epilogue == EPI_SWOOSHL) {
                ((device half4 *)out)[(gm * p.N + gn) >> 2] = half4(swoosh_l_f4(y));
            } else if (epilogue == EPI_SWOOSHR) {
                ((device half4 *)out)[(gm * p.N + gn) >> 2] = half4(swoosh_r_f4(y));
            } else if (epilogue == EPI_STORE_VH) {
                int h = gn / 12;
                int c = gn - h * 12;
                *(device half4 *)(out + (h * p.M + gm) * 12 + c) = half4(y);
            } else if (epilogue == EPI_STORE_PH) {
                int h = gn >> 2;
                *(device half4 *)(out + (h * p.M + gm) * 4) = half4(y);
            } else if (epilogue == EPI_STORE_F32) {
                *(device float4 *)(((device float *)out) + gm * p.N + gn) = y;
            } else {
                ((device half4 *)out)[(gm * p.N + gn) >> 2] = half4(y);
            }
        }
    }
}

#define INST_TGK(TM, TN, TK, KS) \
template [[host_name("tgk_" #TM "x" #TN "_k" #TK "_s" #KS)]] \
kernel void gemm_tgk<TM, TN, TK, KS>(device const half *, device const half *, device const float *, device half *, constant GemmParams &, device const half *, device const float *, uint2, uint, uint);

INST_TGK(8, 32, 32, 4)
INST_TGK(8, 32, 64, 4)
INST_TGK(8, 32, 32, 8)
INST_TGK(8, 32, 64, 8)
INST_TGK(16, 32, 32, 4)
INST_TGK(16, 32, 64, 4)
INST_TGK(16, 32, 32, 8)
INST_TGK(16, 32, 64, 8)

// Fused K-split attn_in GEMM writing directly to Q[H, T, 32], K[H, T, 32], Pq[H, T, 4] with half4 stores.
struct AttnInParams {
    int M, N, K, qdim;
};

template <int TM, int TN, int TK, int KSLICES>
kernel void gemm_tgk_attn_in(device const half *X [[buffer(0)]],
                             device const half *W [[buffer(1)]],
                             device const float *bias [[buffer(2)]],
                             device half *Q [[buffer(3)]],
                             device half *Kbuf [[buffer(4)]],
                             device half *Pq [[buffer(5)]],
                             constant AttnInParams &p [[buffer(6)]],
                             uint2 tg [[threadgroup_position_in_grid]],
                             uint simd_id [[simdgroup_index_in_threadgroup]],
                             uint tid [[thread_index_in_threadgroup]])
{
    const int m0 = int(tg.y) * TM;
    const int n0 = int(tg.x) * TN;
    if (m0 >= p.M || n0 >= p.N) return;

    const int kBlocks = (p.K + TK - 1) / TK;
    const int b0 = (int(simd_id) * kBlocks) / KSLICES;
    const int b1 = ((int(simd_id) + 1) * kBlocks) / KSLICES;
    const int k0 = b0 * TK;
    const int kEnd = min(b1 * TK, p.K);

    auto fullX = tensor<device half, dextents<int32_t, 2>, tensor_inline>(
        (device half *)X, dextents<int32_t, 2>(p.K, p.M));
    auto fullW = tensor<device half, dextents<int32_t, 2>, tensor_inline>(
        (device half *)W, dextents<int32_t, 2>(p.K, p.N));

    constexpr auto desc = matmul2d_descriptor(TM, TN, TK, false, true, false, matmul2d_descriptor::mode::multiply_accumulate);
    matmul2d<desc, execution_simdgroups<1>> op;

    auto sX0 = fullX.slice(0, m0);
    auto sW0 = fullW.slice(0, n0);
    auto acc = op.template get_destination_cooperative_tensor<decltype(sX0), decltype(sW0), float>();
    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (acc.is_valid_element(i)) acc[i] = 0.0f;
    }

    for (int k = k0; k < kEnd; k += TK) {
        auto sx = fullX.slice(k, m0);
        auto sw = fullW.slice(k, n0);
        op.run(sx, sw, acc);
    }

    threadgroup float sBuf[KSLICES][TM * TN];
    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (!acc.is_valid_element(i)) continue;
        auto idx = acc.get_multidimensional_index(i);
        sBuf[simd_id][idx[1] * TN + idx[0]] = acc[i];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    constexpr int TN4 = TN >> 2;
    const int nThreads = KSLICES * 32;
    const int tot4 = TM * TN4;
    const int qdim2 = 2 * p.qdim;
    for (int idx4 = int(tid); idx4 < tot4; idx4 += nThreads) {
        int lm = idx4 / TN4;
        int ln4 = idx4 % TN4;
        int gm = m0 + lm;
        int gn = n0 + (ln4 << 2);
        if (gm < p.M && gn < p.N) {
            float4 y = *(device const float4 *)(bias + gn);
            _Pragma("unroll")
            for (int s = 0; s < KSLICES; ++s) {
                y += ((threadgroup float4 *)sBuf[s])[idx4];
            }
            half4 v = half4(y);
            if (gn < p.qdim) {
                int h = gn >> 5;
                int c = gn & 31;
                *(device half4 *)(Q + (h * p.M + gm) * 32 + c) = v;
            } else if (gn < qdim2) {
                int nn = gn - p.qdim;
                int h = nn >> 5;
                int c = nn & 31;
                *(device half4 *)(Kbuf + (h * p.M + gm) * 32 + c) = v;
            } else {
                int nn = gn - qdim2;
                int h = nn >> 2;
                *(device half4 *)(Pq + (h * p.M + gm) * 4) = v;
            }
        }
    }
}

#define INST_TGK_ATTN_IN(TM, TN, TK, KS) \
template [[host_name("tgk_attn_in_" #TM "x" #TN "_k" #TK "_s" #KS)]] \
kernel void gemm_tgk_attn_in<TM, TN, TK, KS>(device const half *, device const half *, device const float *, device half *, device half *, device half *, constant AttnInParams &, uint2, uint, uint);

INST_TGK_ATTN_IN(8, 32, 32, 4)
INST_TGK_ATTN_IN(16, 32, 32, 4)

// NonlinAttn: O[M, N] = (W[M, K] * XS[K, N]) * C[M, N]
template <int TM, int TN, int NSG>
kernel void nonlin_wv_mul_c(device const half *W [[buffer(0)]],
                            device const half *XS [[buffer(1)]],
                            device const half *C [[buffer(2)]],
                            device half *O [[buffer(3)]],
                            constant GemmParams &p [[buffer(4)]],
                            uint2 tg [[threadgroup_position_in_grid]])
{
    const int m0 = int(tg.y) * TM;
    const int n0 = int(tg.x) * TN;
    if (m0 >= p.M || n0 >= p.N) return;

    auto tW = tensor<device half, dextents<int32_t, 2>, tensor_inline>(
        (device half *)W, dextents<int32_t, 2>(p.K, p.M));
    auto tX = tensor<device half, dextents<int32_t, 2>, tensor_inline>(
        (device half *)XS, dextents<int32_t, 2>(p.N, p.K));

    constexpr auto desc = matmul2d_descriptor(TM, TN, static_cast<int>(dynamic_extent), false, false, false);
    matmul2d<desc, execution_simdgroups<NSG>> op;

    auto mW = tW.slice(0, m0);
    auto mX = tX.slice(n0, 0);
    auto acc = op.template get_destination_cooperative_tensor<decltype(mW), decltype(mX), float>();
    op.run(mW, mX, acc);

    const bool inside = (m0 + TM <= p.M) && (n0 + TN <= p.N);
    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (!acc.is_valid_element(i)) continue;
        auto idx = acc.get_multidimensional_index(i);
        int n = n0 + idx[0], m = m0 + idx[1];
        if (!inside && (n >= p.N || m >= p.M)) continue;
        float cVal = float(C[m * p.N + n]);
        O[m * p.N + n] = half(acc[i] * cVal);
    }
}

template [[host_name("nonlin_wv_16x32_2")]] kernel void nonlin_wv_mul_c<16, 32, 2>(
    device const half *, device const half *, device const half *, device half *, constant GemmParams &, uint2);

template <int TM, int TN, int TK, int KSLICES>
kernel void nonlin_wv_tgk(device const half *W [[buffer(0)]],
                          device const half *XS [[buffer(1)]],
                          device const half *C [[buffer(2)]],
                          device half *O [[buffer(3)]],
                          constant GemmParams &p [[buffer(4)]],
                          uint2 tg [[threadgroup_position_in_grid]],
                          uint simd_id [[simdgroup_index_in_threadgroup]],
                          uint tid [[thread_index_in_threadgroup]])
{
    const int m0 = int(tg.y) * TM;
    const int n0 = int(tg.x) * TN;
    if (m0 >= p.M || n0 >= p.N) return;

    const int kBlocks = (p.K + TK - 1) / TK;
    const int b0 = (int(simd_id) * kBlocks) / KSLICES;
    const int b1 = ((int(simd_id) + 1) * kBlocks) / KSLICES;
    const int k0 = b0 * TK;
    const int kEnd = min(b1 * TK, p.K);

    auto fullW = tensor<device half, dextents<int32_t, 2>, tensor_inline>(
        (device half *)W, dextents<int32_t, 2>(p.K, p.M));
    auto fullX = tensor<device half, dextents<int32_t, 2>, tensor_inline>(
        (device half *)XS, dextents<int32_t, 2>(p.N, p.K));
    constexpr auto desc = matmul2d_descriptor(TM, TN, TK, false, false, false, matmul2d_descriptor::mode::multiply_accumulate);
    matmul2d<desc, execution_simdgroups<1>> op;

    auto sW0 = fullW.slice(0, m0);
    auto sX0 = fullX.slice(n0, 0);
    auto acc = op.template get_destination_cooperative_tensor<decltype(sW0), decltype(sX0), float>();
    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (acc.is_valid_element(i)) acc[i] = 0.0f;
    }

    for (int k = k0; k < kEnd; k += TK) {
        auto sw = fullW.slice(k, m0);
        auto sx = fullX.slice(n0, k);
        op.run(sw, sx, acc);
    }

    threadgroup float sBuf[KSLICES][TM * TN];
    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (!acc.is_valid_element(i)) continue;
        auto idx = acc.get_multidimensional_index(i);
        sBuf[simd_id][idx[1] * TN + idx[0]] = acc[i];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    constexpr int TN4 = TN >> 2;
    const int nThreads = KSLICES * 32;
    for (int idx4 = int(tid); idx4 < TM * TN4; idx4 += nThreads) {
        int lm = idx4 / TN4;
        int ln4 = idx4 % TN4;
        int gm = m0 + lm;
        int gn = n0 + (ln4 << 2);
        if (gm < p.M && gn < p.N) {
            float4 y = float4(0.0f);
            _Pragma("unroll")
            for (int s = 0; s < KSLICES; ++s) {
                y += ((threadgroup float4 *)sBuf[s])[idx4];
            }
            int off4 = (gm * p.N + gn) >> 2;
            float4 cv = float4(((device const half4 *)C)[off4]);
            ((device half4 *)O)[off4] = half4(y * cv);
        }
    }
}

template [[host_name("nlwv_tgk_8x32_k32_s4")]] kernel void nonlin_wv_tgk<8, 32, 32, 4>(
    device const half *, device const half *, device const half *, device half *, constant GemmParams &, uint2, uint, uint);
template [[host_name("nlwv_tgk_16x32_k64_s4")]] kernel void nonlin_wv_tgk<16, 32, 64, 4>(
    device const half *, device const half *, device const half *, device half *, constant GemmParams &, uint2, uint, uint);
template [[host_name("nlwv_tgk_16x32_k64_s8")]] kernel void nonlin_wv_tgk<16, 32, 64, 8>(
    device const half *, device const half *, device const half *, device half *, constant GemmParams &, uint2, uint, uint);

struct Conv2dParams {
    int tin, fin, tout, fout;
};

kernel void conv2d_c0(device const float *X [[buffer(0)]],
                      device const half *W [[buffer(1)]],
                      device const float *bias [[buffer(2)]],
                      device half *Y [[buffer(3)]],
                      constant Conv2dParams &p [[buffer(4)]],
                      uint2 gid [[thread_position_in_grid]])
{
    int f = int(gid.x);
    int t = int(gid.y);
    if (f >= p.fout || t >= p.tout) return;
    float patch[9];
    for (int a = 0; a < 3; ++a) {
        int tt = t + a;
        for (int b = 0; b < 3; ++b) {
            int ff = f + b - 1;
            patch[a * 3 + b] = (ff >= 0 && ff < p.fin) ? X[tt * p.fin + ff] : 0.0f;
        }
    }
    int base = (t * p.fout + f) * 8;
    for (int oc = 0; oc < 8; ++oc) {
        float acc = bias[oc];
        device const half *w = W + oc * 9;
        for (int k = 0; k < 9; ++k) acc += patch[k] * float(w[k]);
        Y[base + oc] = half(swoosh_r_f(acc));
    }
}

kernel void conv2d_c1(device const half *X [[buffer(0)]],
                      device const half *Wt [[buffer(1)]],
                      device const float *bias [[buffer(2)]],
                      device half *Y [[buffer(3)]],
                      constant Conv2dParams &p [[buffer(4)]],
                      uint2 tg [[threadgroup_position_in_grid]],
                      uint simd_id [[simdgroup_index_in_threadgroup]],
                      uint simd_lane [[thread_index_in_simdgroup]])
{
    int oc = int(simd_lane);
    int f0 = int(tg.x) * 4;
    int t = int(tg.y) * 4 + int(simd_id);
    if (t >= p.tout || f0 >= p.fout) return;

    float b = bias[oc];
    float acc0 = b, acc1 = b, acc2 = b, acc3 = b;
    bool v1 = (f0 + 1 < p.fout);
    bool v2 = (f0 + 2 < p.fout);
    bool v3 = (f0 + 3 < p.fout);

    threadgroup half sX[4][3 * 9 * 8];
    threadgroup half *myX = sX[simd_id];
    int ff0 = f0 * 2;
    int ffMax = min(9, p.fin - ff0);
    for (int idx = oc; idx < 3 * 9 * 8; idx += 32) {
        int ic = idx & 7;
        int rem = idx >> 3;
        int df = rem % 9;
        int a = rem / 9;
        myX[idx] = (df < ffMax) ? X[((t * 2 + a) * p.fin + (ff0 + df)) * 8 + ic] : half(0.0h);
    }
    simdgroup_barrier(mem_flags::mem_threadgroup);

    for (int a = 0; a < 3; ++a) {
        for (int bb = 0; bb < 3; ++bb) {
            int tapBase = (a * 3 + bb) * 8;
            int xBase = (a * 9 + bb) * 8;
            _Pragma("unroll")
            for (int ic = 0; ic < 8; ++ic) {
                float w = float(Wt[(tapBase + ic) * 32 + oc]);
                acc0 = fma(float(myX[xBase + ic]), w, acc0);
                acc1 = fma(float(myX[xBase + 16 + ic]), w, acc1);
                acc2 = fma(float(myX[xBase + 32 + ic]), w, acc2);
                acc3 = fma(float(myX[xBase + 48 + ic]), w, acc3);
            }
        }
    }

    Y[(t * p.fout + f0) * 32 + oc] = half(swoosh_r_f(acc0));
    if (v1) Y[(t * p.fout + f0 + 1) * 32 + oc] = half(swoosh_r_f(acc1));
    if (v2) Y[(t * p.fout + f0 + 2) * 32 + oc] = half(swoosh_r_f(acc2));
    if (v3) Y[(t * p.fout + f0 + 3) * 32 + oc] = half(swoosh_r_f(acc3));
}

kernel void im2col_c2(device const half *X [[buffer(0)]],
                      device half *col [[buffer(1)]],
                      constant Conv2dParams &p [[buffer(2)]],
                      uint3 gid [[thread_position_in_grid]])
{
    int c4 = int(gid.x);
    int f = int(gid.y);
    int t = int(gid.z);
    if (c4 >= 8 || f >= p.fout || t >= p.tout) return;
    int row = t * p.fout + f;
    device half4 *dst = (device half4 *)(col + row * 288);
    for (int a = 0; a < 3; ++a) {
        int tt = t + a;
        for (int b = 0; b < 3; ++b) {
            int ff = f * 2 + b;
            device const half4 *src = (device const half4 *)(X + (tt * p.fin + ff) * 32);
            dst[(a * 3 + b) * 8 + c4] = src[c4];
        }
    }
}

kernel void convnext_dw_7x7_tiled(device const half4 *X [[buffer(0)]],
                                  device const float4 *W [[buffer(1)]],
                                  device const float4 *bias [[buffer(2)]],
                                  device half4 *Y [[buffer(3)]],
                                  constant int &T [[buffer(4)]],
                                  uint2 tg [[threadgroup_position_in_grid]],
                                  uint tid [[thread_index_in_threadgroup]])
{
    const int c4_base = int(tg.x) * 4;
    const int t0 = int(tg.y) * 8;

    // Zero-padded freq (3+19+3=25) and time (3+8+3=14) tile reuses each weight for eight frames.
    threadgroup half4 sTile[14 * 25 * 4];
    for (int idx = int(tid); idx < 14 * 25 * 4; idx += 96) {
        int lc = idx & 3;
        int rem = idx >> 2;
        int fp = rem % 25;
        int dt = rem / 25;
        int f = fp - 3;
        int gt = t0 - 3 + dt;
        sTile[idx] = (f >= 0 && f < 19 && gt >= 0 && gt < T) ? X[(gt * 19 + f) * 32 + c4_base + lc] : half4(0.0h);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid >= 76) return;
    const int lc = int(tid) & 3;
    const int f = int(tid) >> 2;
    const int c4 = c4_base + lc;

    float4 b = bias[c4];
    float4 acc0 = b, acc1 = b, acc2 = b, acc3 = b;
    float4 acc4 = b, acc5 = b, acc6 = b, acc7 = b;

    _Pragma("unroll")
    for (int kf = 0; kf < 7; ++kf) {
        int col = (f + kf) * 4 + lc;
        float4 x0  = float4(sTile[0  * 100 + col]);
        float4 x1  = float4(sTile[1  * 100 + col]);
        float4 x2  = float4(sTile[2  * 100 + col]);
        float4 x3  = float4(sTile[3  * 100 + col]);
        float4 x4  = float4(sTile[4  * 100 + col]);
        float4 x5  = float4(sTile[5  * 100 + col]);
        float4 x6  = float4(sTile[6  * 100 + col]);
        float4 x7  = float4(sTile[7  * 100 + col]);
        float4 x8  = float4(sTile[8  * 100 + col]);
        float4 x9  = float4(sTile[9  * 100 + col]);
        float4 x10 = float4(sTile[10 * 100 + col]);
        float4 x11 = float4(sTile[11 * 100 + col]);
        float4 x12 = float4(sTile[12 * 100 + col]);
        float4 x13 = float4(sTile[13 * 100 + col]);

        float4 w0 = W[(0 * 7 + kf) * 32 + c4];
        acc0 = fma(x0, w0, acc0); acc1 = fma(x1, w0, acc1); acc2 = fma(x2, w0, acc2); acc3 = fma(x3, w0, acc3);
        acc4 = fma(x4, w0, acc4); acc5 = fma(x5, w0, acc5); acc6 = fma(x6, w0, acc6); acc7 = fma(x7, w0, acc7);

        float4 w1 = W[(1 * 7 + kf) * 32 + c4];
        acc0 = fma(x1, w1, acc0); acc1 = fma(x2, w1, acc1); acc2 = fma(x3, w1, acc2); acc3 = fma(x4, w1, acc3);
        acc4 = fma(x5, w1, acc4); acc5 = fma(x6, w1, acc5); acc6 = fma(x7, w1, acc6); acc7 = fma(x8, w1, acc7);

        float4 w2 = W[(2 * 7 + kf) * 32 + c4];
        acc0 = fma(x2, w2, acc0); acc1 = fma(x3, w2, acc1); acc2 = fma(x4, w2, acc2); acc3 = fma(x5, w2, acc3);
        acc4 = fma(x6, w2, acc4); acc5 = fma(x7, w2, acc5); acc6 = fma(x8, w2, acc6); acc7 = fma(x9, w2, acc7);

        float4 w3 = W[(3 * 7 + kf) * 32 + c4];
        acc0 = fma(x3, w3, acc0); acc1 = fma(x4, w3, acc1); acc2 = fma(x5, w3, acc2); acc3 = fma(x6, w3, acc3);
        acc4 = fma(x7, w3, acc4); acc5 = fma(x8, w3, acc5); acc6 = fma(x9, w3, acc6); acc7 = fma(x10, w3, acc7);

        float4 w4 = W[(4 * 7 + kf) * 32 + c4];
        acc0 = fma(x4, w4, acc0); acc1 = fma(x5, w4, acc1); acc2 = fma(x6, w4, acc2); acc3 = fma(x7, w4, acc3);
        acc4 = fma(x8, w4, acc4); acc5 = fma(x9, w4, acc5); acc6 = fma(x10, w4, acc6); acc7 = fma(x11, w4, acc7);

        float4 w5 = W[(5 * 7 + kf) * 32 + c4];
        acc0 = fma(x5, w5, acc0); acc1 = fma(x6, w5, acc1); acc2 = fma(x7, w5, acc2); acc3 = fma(x8, w5, acc3);
        acc4 = fma(x9, w5, acc4); acc5 = fma(x10, w5, acc5); acc6 = fma(x11, w5, acc6); acc7 = fma(x12, w5, acc7);

        float4 w6 = W[(6 * 7 + kf) * 32 + c4];
        acc0 = fma(x6, w6, acc0); acc1 = fma(x7, w6, acc1); acc2 = fma(x8, w6, acc2); acc3 = fma(x9, w6, acc3);
        acc4 = fma(x10, w6, acc4); acc5 = fma(x11, w6, acc5); acc6 = fma(x12, w6, acc6); acc7 = fma(x13, w6, acc7);
    }

    if (t0 + 0 < T) Y[((t0 + 0) * 19 + f) * 32 + c4] = half4(acc0);
    if (t0 + 1 < T) Y[((t0 + 1) * 19 + f) * 32 + c4] = half4(acc1);
    if (t0 + 2 < T) Y[((t0 + 2) * 19 + f) * 32 + c4] = half4(acc2);
    if (t0 + 3 < T) Y[((t0 + 3) * 19 + f) * 32 + c4] = half4(acc3);
    if (t0 + 4 < T) Y[((t0 + 4) * 19 + f) * 32 + c4] = half4(acc4);
    if (t0 + 5 < T) Y[((t0 + 5) * 19 + f) * 32 + c4] = half4(acc5);
    if (t0 + 6 < T) Y[((t0 + 6) * 19 + f) * 32 + c4] = half4(acc6);
    if (t0 + 7 < T) Y[((t0 + 7) * 19 + f) * 32 + c4] = half4(acc7);
}

// Fused ConvNeXt PW1 (128->384 + swoosh_l) -> PW2 (384->128 + residual into C2) in one threadgroup.
kernel void convnext_pw_fused(device const half *X [[buffer(0)]],
                              device const half *W1 [[buffer(1)]],
                              device const float *b1 [[buffer(2)]],
                              device const half *W2 [[buffer(3)]],
                              device const float *b2 [[buffer(4)]],
                              device half *Y [[buffer(5)]],
                              constant int &M [[buffer(6)]],
                              uint2 tg [[threadgroup_position_in_grid]],
                              uint tid [[thread_index_in_threadgroup]])
{
    constexpr int TM = 16;
    constexpr int TH = 128;
    const int m0 = int(tg.y) * TM;
    if (m0 >= M) return;

    threadgroup half sX[TM * 128];
    threadgroup half sH[TM * TH];

    for (int idx4 = int(tid); idx4 < TM * 32; idx4 += 64) {
        int lm = idx4 >> 5, lk4 = idx4 & 31;
        int gm = m0 + lm;
        ((threadgroup half4 *)sX)[idx4] = (gm < M) ? ((device const half4 *)(X + gm * 128))[lk4] : half4(0.0h);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    auto tSX = tensor<threadgroup half, extents<int32_t, 128, TM>, tensor_inline>(sX, extents<int32_t, 128, TM>());
    auto tSH = tensor<threadgroup half, extents<int32_t, TH, TM>, tensor_inline>(sH, extents<int32_t, TH, TM>());
    auto tW1 = tensor<device half, dextents<int32_t, 2>, tensor_inline>((device half *)W1, dextents<int32_t, 2>(128, 384));
    auto tW2 = tensor<device half, dextents<int32_t, 2>, tensor_inline>((device half *)W2, dextents<int32_t, 2>(384, 128));

    constexpr auto desc1 = matmul2d_descriptor(TM, TH, 128, false, true, false);
    constexpr auto desc2 = matmul2d_descriptor(TM, 128, TH, false, true, false, matmul2d_descriptor::mode::multiply_accumulate);
    matmul2d<desc1, execution_simdgroups<2>> op1;
    matmul2d<desc2, execution_simdgroups<2>> op2;

    auto mW2_0 = tW2.slice(0, 0);
    auto acc2 = op2.template get_destination_cooperative_tensor<decltype(tSH), decltype(mW2_0), float>();
    _Pragma("unroll")
    for (uint16_t i = 0; i < acc2.get_capacity(); ++i) {
        if (acc2.is_valid_element(i)) acc2[i] = 0.0f;
    }

    for (int h = 0; h < 384; h += TH) {
        auto mW1 = tW1.slice(0, h);
        auto acc1 = op1.template get_destination_cooperative_tensor<decltype(tSX), decltype(mW1), float>();
        op1.run(tSX, mW1, acc1);
        _Pragma("unroll")
        for (uint16_t i = 0; i < acc1.get_capacity(); ++i) {
            if (!acc1.is_valid_element(i)) continue;
            auto idx = acc1.get_multidimensional_index(i);
            sH[idx[1] * TH + idx[0]] = half(swoosh_l_f(acc1[i] + b1[h + idx[0]]));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        auto mW2 = tW2.slice(h, 0);
        op2.run(tSH, mW2, acc2);
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    const bool inside = (m0 + TM <= M);
    _Pragma("unroll")
    for (uint16_t i = 0; i < acc2.get_capacity(); ++i) {
        if (!acc2.is_valid_element(i)) continue;
        auto idx = acc2.get_multidimensional_index(i);
        int n = idx[0], m = m0 + idx[1];
        if (!inside && m >= M) continue;
        int off = m * 128 + n;
        Y[off] = half(float(Y[off]) + acc2[i] + b2[n]);
    }
}

kernel void rel_pe_kernel(device half *pe [[buffer(0)]],
                          constant int &T [[buffer(1)]],
                          constant int &pos_dim [[buffer(2)]],
                          uint gid [[thread_position_in_grid]])
{
    int np = 2 * T - 1;
    int i = int(gid);
    if (i >= np) return;
    float v = float(i - (T - 1));
    float cl = sqrt(float(pos_dim));
    float sgn = (v > 0.0f) ? 1.0f : ((v < 0.0f) ? -1.0f : 0.0f);
    float xc = cl * sgn * (log(abs(v) + cl) - log(cl));
    float ls = float(pos_dim) / (2.0f * 3.14159265358979323846f);
    float a = atan(xc / ls);
    device half *row = pe + i * pos_dim;
    int half_d = pos_dim / 2;
    for (int f = 0; f < half_d; ++f) {
        float ang = a * float(f + 1);
        row[2 * f] = half(cos(ang));
        row[2 * f + 1] = half(sin(ang));
    }
    row[pos_dim - 1] = half(1.0f);
}

struct AttnParams {
    int T, H, qd, pd, W_in;
};

template <int TM, int TN, int NSG>
kernel void attn_qk_pos_matmul(device const half *Q [[buffer(0)]],
                               device const half *K [[buffer(1)]],
                               device const half *Pq [[buffer(2)]],
                               device const half *Ph [[buffer(3)]],
                               device half *W [[buffer(4)]],
                               constant AttnParams &p [[buffer(5)]],
                               uint3 tg [[threadgroup_position_in_grid]])
{
    int m0 = int(tg.y) * TM;
    int n0 = int(tg.x) * TN;
    int h  = int(tg.z);
    if (m0 >= p.T || n0 >= p.T || h >= p.H) return;

    int np = 2 * p.T - 1;
    device half *Qh = (device half *)(Q + h * p.T * 32);
    device half *Kh = (device half *)(K + h * p.T * 32);
    device const half4 *Pqh = (device const half4 *)(Pq + h * p.T * 4);
    device const half4 *Phh = (device const half4 *)(Ph + h * np * 4);
    device half *Wh = W + h * p.T * p.T;

    auto tQ = tensor<device half, dextents<int32_t, 2>, tensor_inline>(Qh, dextents<int32_t, 2>(32, p.T));
    auto tK = tensor<device half, dextents<int32_t, 2>, tensor_inline>(Kh, dextents<int32_t, 2>(32, p.T));

    constexpr auto desc = matmul2d_descriptor(TM, TN, 32, false, true, false);
    matmul2d<desc, execution_simdgroups<NSG>> op;

    auto mQ = tQ.slice(0, m0);
    auto mK = tK.slice(0, n0);
    auto acc = op.template get_destination_cooperative_tensor<decltype(mQ), decltype(mK), float>();
    op.run(mQ, mK, acc);

    const bool inside = (m0 + TM <= p.T) && (n0 + TN <= p.T);
    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (!acc.is_valid_element(i)) continue;
        auto idx = acc.get_multidimensional_index(i);
        int n = n0 + idx[0], m = m0 + idx[1];
        if (!inside && (n >= p.T || m >= p.T)) continue;
        float pos = dot(float4(Pqh[m]), float4(Phh[(p.T - 1 - m) + n]));
        Wh[m * p.T + n] = half(acc[i] + pos);
    }
}

template [[host_name("attn_qk_32x32_2")]] kernel void attn_qk_pos_matmul<32, 32, 2>(
    device const half *, device const half *, device const half *, device const half *, device half *, constant AttnParams &, uint3);

// 64x64 Q*K^T with threadgroup-cached Pq and Ph for large T.
kernel void attn_qk_64x64_4(device const half *Q [[buffer(0)]],
                            device const half *K [[buffer(1)]],
                            device const half *Pq [[buffer(2)]],
                            device const half *Ph [[buffer(3)]],
                            device half *W [[buffer(4)]],
                            constant AttnParams &p [[buffer(5)]],
                            uint3 tg [[threadgroup_position_in_grid]],
                            uint tid [[thread_index_in_threadgroup]])
{
    constexpr int TM = 64;
    constexpr int TN = 64;
    int m0 = int(tg.y) * TM;
    int n0 = int(tg.x) * TN;
    int h  = int(tg.z);
    if (m0 >= p.T || n0 >= p.T || h >= p.H) return;

    int np = 2 * p.T - 1;
    device half *Qh = (device half *)(Q + h * p.T * 32);
    device half *Kh = (device half *)(K + h * p.T * 32);
    device const half4 *Pqh = (device const half4 *)(Pq + h * p.T * 4);
    device const half4 *Phh = (device const half4 *)(Ph + h * np * 4);
    device half *Wh = W + h * p.T * p.T;

    threadgroup float4 sPq[TM];
    threadgroup float4 sPh[TM + TN];
    int phBase = p.T - m0 - TM + n0;
    if (int(tid) < TM) {
        int gm = m0 + int(tid);
        sPq[tid] = (gm < p.T) ? float4(Pqh[gm]) : float4(0.0f);
    }
    if (int(tid) < TM + TN - 1) {
        int gp = phBase + int(tid);
        sPh[tid] = (gp >= 0 && gp < np) ? float4(Phh[gp]) : float4(0.0f);
    }

    auto tQ = tensor<device half, dextents<int32_t, 2>, tensor_inline>(Qh, dextents<int32_t, 2>(32, p.T));
    auto tK = tensor<device half, dextents<int32_t, 2>, tensor_inline>(Kh, dextents<int32_t, 2>(32, p.T));
    constexpr auto desc = matmul2d_descriptor(TM, TN, 32, false, true, false);
    matmul2d<desc, execution_simdgroups<4>> op;

    auto mQ = tQ.slice(0, m0);
    auto mK = tK.slice(0, n0);
    auto acc = op.template get_destination_cooperative_tensor<decltype(mQ), decltype(mK), float>();
    op.run(mQ, mK, acc);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const bool inside = (m0 + TM <= p.T) && (n0 + TN <= p.T);
    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (!acc.is_valid_element(i)) continue;
        auto idx = acc.get_multidimensional_index(i);
        int ln = idx[0], lm = idx[1];
        int n = n0 + ln, m = m0 + lm;
        if (!inside && (n >= p.T || m >= p.T)) continue;
        float pos = dot(sPq[lm], sPh[(TM - 1 - lm) + ln]);
        Wh[m * p.T + n] = half(acc[i] + pos);
    }
}

// Every SIMD group reads the partials after one barrier. The max and sum use separate scratch.
inline float reduce_sum(float value, threadgroup float *partials, uint nsg, uint lane, uint group) {
    float local = simd_sum(value);
    if (lane == 0) partials[group] = local;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    return simd_sum(lane < nsg ? partials[lane] : 0.0f);
}

inline float reduce_max(float value, threadgroup float *partials, uint nsg, uint lane, uint group) {
    float local = simd_max(value);
    if (lane == 0) partials[group] = local;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    return simd_max(lane < nsg ? partials[lane] : -1e30f);
}

kernel void attn_row_softmax(device half *W [[buffer(0)]],
                             constant AttnParams &p [[buffer(1)]],
                             uint2 tg [[threadgroup_position_in_grid]],
                             uint tid [[thread_index_in_threadgroup]],
                             uint2 tpg2 [[threads_per_threadgroup]],
                             uint simd_lane [[thread_index_in_simdgroup]],
                             uint simd_id [[simdgroup_index_in_threadgroup]])
{
    uint tpg = tpg2.x;
    int i = int(tg.x);
    int h = int(tg.y);
    if (i >= p.T || h >= p.H) return;

    threadgroup float maxima[8];
    threadgroup float sums[8];

    device half *w_row = W + (h * p.T + i) * p.T;
    const int T4 = p.T >> 2;
    const int remStart = T4 << 2;

    float4 vals[4];
    int cnt = 0;
    float local_max = -1e30f;
    for (int j4 = int(tid); j4 < T4; j4 += int(tpg)) {
        int j = j4 << 2;
        float4 v = float4(float(w_row[j]), float(w_row[j + 1]), float(w_row[j + 2]), float(w_row[j + 3]));
        vals[cnt++] = v;
        local_max = max(local_max, max(max(v.x, v.y), max(v.z, v.w)));
    }
    float tailVal = -1e30f;
    bool hasTail = (remStart + int(tid) < p.T);
    if (hasTail) {
        tailVal = float(w_row[remStart + int(tid)]);
        local_max = max(local_max, tailVal);
    }

    uint nsg = tpg / 32;
    float row_max = reduce_max(local_max, maxima, nsg, simd_lane, simd_id);

    float local_sum = 0.0f;
    for (int k = 0; k < cnt; ++k) {
        float4 e = exp2((vals[k] - row_max) * LOG2E_C);
        vals[k] = e;
        local_sum += (e.x + e.y) + (e.z + e.w);
    }
    if (hasTail) {
        tailVal = exp2((tailVal - row_max) * LOG2E_C);
        local_sum += tailVal;
    }
    float inv_sum = 1.0f / reduce_sum(local_sum, sums, nsg, simd_lane, simd_id);

    int idx = 0;
    for (int j4 = int(tid); j4 < T4; j4 += int(tpg)) {
        int j = j4 << 2;
        half4 hv = half4(vals[idx++] * inv_sum);
        w_row[j] = hv.x; w_row[j + 1] = hv.y; w_row[j + 2] = hv.z; w_row[j + 3] = hv.w;
    }
    if (hasTail) {
        w_row[remStart + int(tid)] = half(tailVal * inv_sum);
    }
}

kernel void attn_weights_softmax_qkp(device const half *Q [[buffer(0)]],
                                     device const half *K [[buffer(1)]],
                                     device const half *Pq [[buffer(2)]],
                                     device const half *Ph [[buffer(3)]],
                                     device half *W [[buffer(4)]],
                                     constant AttnParams &p [[buffer(5)]],
                                     uint2 tg [[threadgroup_position_in_grid]],
                                     uint tid [[thread_index_in_threadgroup]],
                                     uint2 tpg2 [[threads_per_threadgroup]],
                                     uint simd_lane [[thread_index_in_simdgroup]],
                                     uint simd_id [[simdgroup_index_in_threadgroup]])
{
    uint tpg = tpg2.x;
    int i = int(tg.x);
    int h = int(tg.y);
    if (i >= p.T || h >= p.H) return;

    int np = 2 * p.T - 1;
    threadgroup float sQ[32];
    threadgroup float sPq[4];
    threadgroup float maxima[8];
    threadgroup float sums[8];

    device const half *q_row = Q + (h * p.T + i) * 32;
    device const half *pq_row = Pq + (h * p.T + i) * 4;
    if (tid < 32) sQ[tid] = float(q_row[tid]);
    if (tid < 4)  sPq[tid] = float(pq_row[tid]);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float4 q0 = float4(sQ[0],  sQ[1],  sQ[2],  sQ[3]);
    float4 q1 = float4(sQ[4],  sQ[5],  sQ[6],  sQ[7]);
    float4 q2 = float4(sQ[8],  sQ[9],  sQ[10], sQ[11]);
    float4 q3 = float4(sQ[12], sQ[13], sQ[14], sQ[15]);
    float4 q4 = float4(sQ[16], sQ[17], sQ[18], sQ[19]);
    float4 q5 = float4(sQ[20], sQ[21], sQ[22], sQ[23]);
    float4 q6 = float4(sQ[24], sQ[25], sQ[26], sQ[27]);
    float4 q7 = float4(sQ[28], sQ[29], sQ[30], sQ[31]);
    float4 pq = float4(sPq[0], sPq[1], sPq[2], sPq[3]);

    device const half4 *Kh = (device const half4 *)(K + h * p.T * 32);
    device const half4 *Phh = (device const half4 *)(Ph + h * np * 4);
    int n0 = p.T - 1 - i;

    float scores[4];
    int cnt = 0;
    float local_max = -1e30f;
    for (int j = int(tid); j < p.T; j += int(tpg)) {
        device const half4 *kp = Kh + j * 8;
        float s = dot(q0, float4(kp[0])) + dot(q1, float4(kp[1]))
                + dot(q2, float4(kp[2])) + dot(q3, float4(kp[3]))
                + dot(q4, float4(kp[4])) + dot(q5, float4(kp[5]))
                + dot(q6, float4(kp[6])) + dot(q7, float4(kp[7]))
                + dot(pq, float4(Phh[n0 + j]));
        scores[cnt++] = s;
        local_max = max(local_max, s);
    }

    uint nsg = tpg / 32;
    float row_max = reduce_max(local_max, maxima, nsg, simd_lane, simd_id);

    float local_sum = 0.0f;
    for (int k = 0; k < cnt; ++k) {
        float e = exp2((scores[k] - row_max) * LOG2E_C);
        scores[k] = e;
        local_sum += e;
    }
    float inv_sum = 1.0f / reduce_sum(local_sum, sums, nsg, simd_lane, simd_id);

    device half *w_row = W + (h * p.T + i) * p.T;
    int idx = 0;
    for (int j = int(tid); j < p.T; j += int(tpg)) {
        w_row[j] = half(scores[idx++] * inv_sum);
    }
}

struct SAApplyParams {
    int T, H, vd;
};

template <int TM, int NSG>
kernel void sa_wv_mpp(device const half *W [[buffer(0)]],
                      device const half *Vh [[buffer(1)]],
                      device half *O [[buffer(2)]],
                      constant SAApplyParams &p [[buffer(3)]],
                      uint2 tg [[threadgroup_position_in_grid]])
{
    int m0 = int(tg.x) * TM;
    int h  = int(tg.y);
    if (m0 >= p.T || h >= p.H) return;

    device half *Wh = (device half *)(W + h * p.T * p.T);
    device half *Vhh = (device half *)(Vh + h * p.T * 12);

    auto tW = tensor<device half, dextents<int32_t, 2>, tensor_inline>(Wh, dextents<int32_t, 2>(p.T, p.T));
    auto tV = tensor<device half, dextents<int32_t, 2>, tensor_inline>(Vhh, dextents<int32_t, 2>(12, p.T));

    constexpr auto desc = matmul2d_descriptor(TM, 16, static_cast<int>(dynamic_extent), false, false, false);
    matmul2d<desc, execution_simdgroups<NSG>> op;

    auto mW = tW.slice(0, m0);
    auto mV = tV.slice(0, 0);
    auto acc = op.template get_destination_cooperative_tensor<decltype(mW), decltype(mV), float>();
    op.run(mW, mV, acc);

    const int vdim = p.H * 12;
    const int hOff = h * 12;
    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (!acc.is_valid_element(i)) continue;
        auto idx = acc.get_multidimensional_index(i);
        int n = idx[0], m = m0 + idx[1];
        if (n < 12 && m < p.T) {
            O[m * vdim + hOff + n] = half(acc[i]);
        }
    }
}

template [[host_name("sa_wv_mpp_16_1")]] kernel void sa_wv_mpp<16, 1>(
    device const half *, device const half *, device half *, constant SAApplyParams &, uint2);

// K-split SelfAttn W*Vh for larger T with vectorized half4 stores.
kernel void sa_wv_tgk_16_k64_s4(device const half *W [[buffer(0)]],
                                device const half *Vh [[buffer(1)]],
                                device half *O [[buffer(2)]],
                                constant SAApplyParams &p [[buffer(3)]],
                                uint2 tg [[threadgroup_position_in_grid]],
                                uint simd_id [[simdgroup_index_in_threadgroup]],
                                uint tid [[thread_index_in_threadgroup]])
{
    constexpr int TM = 16;
    constexpr int TK = 64;
    constexpr int KSLICES = 4;
    int m0 = int(tg.x) * TM;
    int h  = int(tg.y);
    if (m0 >= p.T || h >= p.H) return;

    const int kBlocks = (p.T + TK - 1) / TK;
    const int b0 = (int(simd_id) * kBlocks) / KSLICES;
    const int b1 = ((int(simd_id) + 1) * kBlocks) / KSLICES;
    const int k0 = b0 * TK;
    const int kEnd = min(b1 * TK, p.T);

    auto tW = tensor<device half, dextents<int32_t, 2>, tensor_inline>(
        (device half *)(W + h * p.T * p.T), dextents<int32_t, 2>(p.T, p.T));
    auto tV = tensor<device half, dextents<int32_t, 2>, tensor_inline>(
        (device half *)(Vh + h * p.T * 12), dextents<int32_t, 2>(12, p.T));
    constexpr auto desc = matmul2d_descriptor(TM, 16, TK, false, false, false, matmul2d_descriptor::mode::multiply_accumulate);
    matmul2d<desc, execution_simdgroups<1>> op;

    auto mW0 = tW.slice(0, m0);
    auto mV0 = tV.slice(0, 0);
    auto acc = op.template get_destination_cooperative_tensor<decltype(mW0), decltype(mV0), float>();
    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (acc.is_valid_element(i)) acc[i] = 0.0f;
    }

    for (int k = k0; k < kEnd; k += TK) {
        auto sw = tW.slice(k, m0);
        auto sv = tV.slice(0, k);
        op.run(sw, sv, acc);
    }

    threadgroup float sBuf[KSLICES][TM * 16];
    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (!acc.is_valid_element(i)) continue;
        auto idx = acc.get_multidimensional_index(i);
        sBuf[simd_id][idx[1] * 16 + idx[0]] = acc[i];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const int vdim = p.H * 12;
    const int hOff = h * 12;
    for (int idx4 = int(tid); idx4 < TM * 3; idx4 += KSLICES * 32) {
        int lm = idx4 / 3;
        int ln4 = idx4 % 3;
        int gm = m0 + lm;
        if (gm < p.T) {
            float4 y = float4(0.0f);
            int sOff4 = lm * 4 + ln4;
            _Pragma("unroll")
            for (int s = 0; s < KSLICES; ++s) {
                y += ((threadgroup float4 *)sBuf[s])[sOff4];
            }
            *(device half4 *)(O + gm * vdim + hOff + (ln4 << 2)) = half4(y);
        }
    }
}

struct DWConvParams {
    int T, D, K;
};

kernel void zipformer_conv_dw(device const half4 *G [[buffer(0)]],
                              device const float4 *causal_w [[buffer(1)]],
                              device const float4 *causal_b [[buffer(2)]],
                              device const float4 *chunk_w [[buffer(3)]],
                              device const float4 *chunk_b [[buffer(4)]],
                              device const float4 *scale [[buffer(5)]],
                              device const float4 *comb_w [[buffer(6)]],
                              device const float4 *comb_b [[buffer(7)]],
                              device half4 *YO [[buffer(8)]],
                              constant DWConvParams &p [[buffer(9)]],
                              uint2 gid [[thread_position_in_grid]])
{
    int D4 = p.D >> 2;
    int c4 = int(gid.x);
    int i = int(gid.y);
    if (c4 >= D4 || i >= p.T) return;

    int K = p.K;
    int lp = K >> 1;
    int half_k = lp + 1;

    if (i >= K && i < p.T - K) {
        float4 y = comb_b[c4];
        int base = i - lp;
        for (int u = 0; u < half_k; ++u) {
            y = fma(comb_w[u * D4 + c4], float4(G[(base + u) * D4 + c4]), y);
        }
        for (int u = half_k; u < K; ++u) {
            y = fma(chunk_w[u * D4 + c4], float4(G[(base + u) * D4 + c4]), y);
        }
        YO[i * D4 + c4] = half4(swoosh_r_f4(y));
        return;
    }

    float4 a = causal_b[c4];
    float4 b = chunk_b[c4];
    int u0 = max(0, lp - i);
    int u1 = min(K, p.T + lp - i);
    int uMid = min(half_k, u1);
    int base = i - lp;
    for (int u = u0; u < uMid; ++u) {
        float4 gv = float4(G[(base + u) * D4 + c4]);
        a = fma(causal_w[u * D4 + c4], gv, a);
        b = fma(chunk_w[u * D4 + c4], gv, b);
    }
    for (int u = max(u0, half_k); u < u1; ++u) {
        float4 gv = float4(G[(base + u) * D4 + c4]);
        b = fma(chunk_w[u * D4 + c4], gv, b);
    }

    float4 es = float4(1.0f);
    if (p.T < K) {
        es += scale[i * D4 + c4] + scale[(K + (K - p.T + i)) * D4 + c4];
    } else {
        if (i < K) es += scale[i * D4 + c4];
        if (i >= p.T - K) es += scale[(K + (i - (p.T - K))) * D4 + c4];
    }

    YO[i * D4 + c4] = half4(swoosh_r_f4(fma(b, es, a)));
}

struct NormParams {
    int T, D;
    float scale;
    int mode;
};

// Single-simdgroup (32 threads), zero-barrier, register-cached BiasNorm (D <= 512 -> D4 <= 128 -> <= 4 float4/lane).
kernel void bias_norm_fused(device half4 *X [[buffer(0)]],
                            device const float4 *bias [[buffer(1)]],
                            device const half4 *orig [[buffer(2)]],
                            device const float4 *extra [[buffer(3)]],
                            constant NormParams &p [[buffer(4)]],
                            uint tg [[threadgroup_position_in_grid]],
                            uint simd_lane [[thread_index_in_simdgroup]])
{
    int i = int(tg);
    if (i >= p.T) return;

    int D4 = p.D >> 2;
    device half4 *row = X + i * D4;
    float4 vals[4];
    float sum_sq = 0.0f;
    int cnt = 0;
    for (int c4 = int(simd_lane); c4 < D4; c4 += 32) {
        float4 x = float4(row[c4]);
        vals[cnt++] = x;
        float4 d = x - bias[c4];
        sum_sq += dot(d, d);
    }
    float sTot = simd_sum(sum_sq);
    float inv_rms = p.scale * rsqrt(sTot / float(p.D));

    int idx = 0;
    if (p.mode == 1) {
        for (int c4 = int(simd_lane); c4 < D4; c4 += 32) {
            row[c4] = half4(fma(vals[idx++], float4(inv_rms), extra[c4]));
        }
    } else if (p.mode == 2) {
        device const half4 *orow = orig + i * D4;
        for (int c4 = int(simd_lane); c4 < D4; c4 += 32) {
            float4 xn = vals[idx++] * inv_rms;
            float4 o = float4(orow[c4]);
            row[c4] = half4(fma(xn - o, extra[c4], o));
        }
    } else {
        for (int c4 = int(simd_lane); c4 < D4; c4 += 32) {
            row[c4] = half4(vals[idx++] * inv_rms);
        }
    }
}

struct DownParams {
    int T, DT, D, ds, D_in;
};

kernel void downsample_1d(device const half4 *X [[buffer(0)]],
                          device const float *w [[buffer(1)]],
                          device half4 *Y [[buffer(2)]],
                          constant DownParams &p [[buffer(3)]],
                          uint2 gid [[thread_position_in_grid]])
{
    int Do4 = p.D >> 2;
    int Di4 = p.D_in >> 2;
    int c4 = int(gid.x);
    int i = int(gid.y);
    if (c4 >= Do4 || i >= p.DT) return;
    if (c4 >= Di4) {
        Y[i * Do4 + c4] = half4(0.0h);
        return;
    }
    float4 acc = float4(0.0f);
    for (int k = 0; k < p.ds; ++k) {
        int s = min(i * p.ds + k, p.T - 1);
        acc = fma(float4(w[k]), float4(X[s * Di4 + c4]), acc);
    }
    Y[i * Do4 + c4] = half4(acc);
}

kernel void upsample_combine(device const half4 *orig [[buffer(0)]],
                             device const half4 *Y [[buffer(1)]],
                             device const float4 *combine [[buffer(2)]],
                             device half4 *out [[buffer(3)]],
                             constant DownParams &p [[buffer(4)]],
                             uint2 gid [[thread_position_in_grid]])
{
    int D4 = p.D >> 2;
    int c4 = int(gid.x);
    int i = int(gid.y);
    if (c4 >= D4 || i >= p.T) return;
    int idx = i * D4 + c4;
    float4 o = float4(orig[idx]);
    float4 u = float4(Y[(i / p.ds) * D4 + c4]);
    out[idx] = half4(fma(u - o, combine[c4], o));
}

struct ConvertChParams {
    int T, D_in, D_out;
};

kernel void convert_channels(device const half4 *X [[buffer(0)]],
                             device half4 *Y [[buffer(1)]],
                             constant ConvertChParams &p [[buffer(2)]],
                             uint2 gid [[thread_position_in_grid]])
{
    int Di4 = p.D_in >> 2;
    int Do4 = p.D_out >> 2;
    int c4 = int(gid.x);
    int i = int(gid.y);
    if (c4 >= Do4 || i >= p.T) return;
    Y[i * Do4 + c4] = (c4 < Di4) ? X[i * Di4 + c4] : half4(0.0h);
}

kernel void concat_out_down(device const half4 *outs5 [[buffer(0)]],
                            device const half4 *outs4 [[buffer(1)]],
                            device const half4 *outs3 [[buffer(2)]],
                            device const float *w [[buffer(3)]],
                            device half4 *outHalf [[buffer(5)]],
                            constant int &T [[buffer(6)]],
                            constant int &DT [[buffer(7)]],
                            uint2 gid [[thread_position_in_grid]])
{
    int c4 = int(gid.x);
    int i = int(gid.y);
    if (c4 >= 128 || i >= DT) return;
    int s0 = min(i * 2, T - 1);
    int s1 = min(i * 2 + 1, T - 1);
    float4 v0, v1;
    if (c4 < 64) {
        v0 = float4(outs5[s0 * 64 + c4]);
        v1 = float4(outs5[s1 * 64 + c4]);
    } else if (c4 < 96) {
        v0 = float4(outs4[s0 * 96 + c4]);
        v1 = float4(outs4[s1 * 96 + c4]);
    } else {
        v0 = float4(outs3[s0 * 128 + c4]);
        v1 = float4(outs3[s1 * 128 + c4]);
    }
    float4 res = w[0] * v0 + w[1] * v1;
    outHalf[i * 128 + c4] = half4(res);
}

kernel void unpack4(device const uchar4 *codes [[buffer(0)]],
                    device const half *scales [[buffer(1)]],
                    device half4 *out [[buffer(2)]],
                    uint i [[thread_position_in_grid]])
{
    half f = scales[i >> 2];
    half m8f = -8.0h * f;
    for (uint j = 0; j < 2; j++) {
        uchar4 v = codes[i * 2 + j];
        half4 a = fma(half4(v & 15), f, m8f);
        half4 b = fma(half4(v >> 4), f, m8f);
        out[i * 4 + j * 2] = half4(a.x, b.x, a.y, b.y);
        out[i * 4 + j * 2 + 1] = half4(a.z, b.z, a.w, b.w);
    }
}
