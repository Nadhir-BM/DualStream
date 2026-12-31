#define __STDC_WANT_LIB_EXT1__ 1
#include "DualStreamCrypto.h"

#include <Security/SecRandom.h>
#include <ifaddrs.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>
#include <net/if.h>
#include <netinet/in.h>
#include <netinet/ip.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>

#if defined(__aarch64__)
#include <arm_neon.h>
#elif defined(__SSSE3__)
/* Every Intel Mac: part of the x86_64 macOS baseline. */
#include <tmmintrin.h>
#endif

/* ============================================================================
 * 1. Zero-Allocation Hardware memchr Annex-B NALU Scanner
 * ============================================================================ */

size_t ds_scan_annexb_units(
    const uint8_t *buffer,
    size_t size,
    DSNALUnitSpan *out_spans,
    size_t max_spans
) {
    if (!buffer || size < 3) {
        return 0;
    }

    size_t count = 0;
    size_t cur_nalu_start = SIZE_MAX;
    size_t pos = 0;

    while (pos + 2 < size) {
        const uint8_t *hit = (const uint8_t *)memchr(buffer + pos + 2, 0x01, size - pos - 2);
        if (!hit) {
            break;
        }

        size_t one_idx = (size_t)(hit - buffer);
        if (buffer[one_idx - 1] == 0x00 && buffer[one_idx - 2] == 0x00) {
            size_t sc_start = (one_idx >= 3 && buffer[one_idx - 3] == 0x00)
                ? (one_idx - 3)
                : (one_idx - 2);

            if (cur_nalu_start != SIZE_MAX && sc_start > cur_nalu_start) {
                if (out_spans && count < max_spans) {
                    out_spans[count].offset = (uint32_t)cur_nalu_start;
                    out_spans[count].length = (uint32_t)(sc_start - cur_nalu_start);
                }
                count++;
            }
            cur_nalu_start = one_idx + 1;
            pos = one_idx + 1;
        } else {
            pos = one_idx - 1;
        }
    }

    if (cur_nalu_start != SIZE_MAX && size > cur_nalu_start) {
        size_t end = size;
        /* Trim trailing zero padding appended at end of transport frame buffer */
        while (end > cur_nalu_start && buffer[end - 1] == 0x00) {
            end--;
        }
        if (end > cur_nalu_start) {
            if (out_spans && count < max_spans) {
                out_spans[count].offset = (uint32_t)cur_nalu_start;
                out_spans[count].length = (uint32_t)(end - cur_nalu_start);
            }
            count++;
        }
    }

    return count;
}

bool ds_bytes_match(const uint8_t *a, const uint8_t *b, size_t count, uint8_t tolerance) {
    if (tolerance == 0) {
        return memcmp(a, b, count) == 0;
    }
    for (size_t done = 0; done < count;) {
        size_t block = count - done < 960 ? count - done : 960;
        /* No early exit inside a block: the compiler turns it into vector instructions. */
        uint8_t apart = 0;
        for (size_t i = done; i < done + block; i++) {
            uint8_t hi = a[i] > b[i] ? a[i] : b[i], lo = a[i] > b[i] ? b[i] : a[i];
            apart |= (uint8_t)(hi - lo) > tolerance;
        }
        if (apart) {
            return false;
        }
        done += block;
    }
    return true;
}

void ds_blend_bytes(uint8_t *dst, const uint8_t *src, size_t count, int32_t share) {
    if (share >= 256) {
        memcpy(dst, src, count);
        return;
    }
    const uint16_t own = (uint16_t)(share < 0 ? 0 : share), kept = (uint16_t)(256 - own);
    for (size_t i = 0; i < count; i++) {
        dst[i] = (uint8_t)((uint16_t)(dst[i] * kept + src[i] * own + 128) >> 8);
    }
}

/* ============================================================================
 * 2. GF(2^8) Cauchy Reed-Solomon Erasure Codec (Primitive Poly 0x11d + NEON)
 * ============================================================================ */

static pthread_once_t g_gf_once = PTHREAD_ONCE_INIT;
static uint8_t g_gf_exp[512];
static uint8_t g_gf_log[256];
static uint8_t g_gf_inv[256];
static uint8_t g_gf_mul_lo[256][16] __attribute__((aligned(16)));
static uint8_t g_gf_mul_hi[256][16] __attribute__((aligned(16)));

static void ds_gf256_init_tables(void) {
    uint32_t x = 1;
    for (int i = 0; i < 255; i++) {
        g_gf_exp[i] = (uint8_t)x;
        g_gf_exp[i + 255] = (uint8_t)x;
        g_gf_log[x] = (uint8_t)i;
        x <<= 1;
        if (x & 0x100u) {
            x ^= 0x11du;
        }
    }
    g_gf_log[0] = 0;
    g_gf_exp[510] = g_gf_exp[0];
    g_gf_exp[511] = g_gf_exp[1];

    g_gf_inv[0] = 0;
    for (int a = 1; a < 256; a++) {
        g_gf_inv[a] = g_gf_exp[255 - g_gf_log[a]];
    }

    for (int c = 0; c < 256; c++) {
        for (int nib = 0; nib < 16; nib++) {
            if (c == 0 || nib == 0) {
                g_gf_mul_lo[c][nib] = 0;
                g_gf_mul_hi[c][nib] = 0;
            } else {
                g_gf_mul_lo[c][nib] = g_gf_exp[g_gf_log[c] + g_gf_log[nib]];
                int hi_val = nib << 4;
                g_gf_mul_hi[c][nib] = g_gf_exp[g_gf_log[c] + g_gf_log[hi_val]];
            }
        }
    }
}

static inline uint8_t ds_gf256_mul(uint8_t a, uint8_t b) {
    if (a == 0 || b == 0) {
        return 0;
    }
    return g_gf_exp[(uint32_t)g_gf_log[a] + (uint32_t)g_gf_log[b]];
}

static void ds_gf256_muladd_region(
    uint8_t * restrict dst,
    const uint8_t * restrict src,
    uint8_t coeff,
    size_t len
) {
    if (coeff == 0 || len == 0) {
        return;
    }
    if (coeff == 1) {
        size_t i = 0;
#if defined(__aarch64__)
        for (; i + 64 <= len; i += 64) {
            uint8x16_t d0 = vld1q_u8(dst + i);
            uint8x16_t d1 = vld1q_u8(dst + i + 16);
            uint8x16_t d2 = vld1q_u8(dst + i + 32);
            uint8x16_t d3 = vld1q_u8(dst + i + 48);
            uint8x16_t s0 = vld1q_u8(src + i);
            uint8x16_t s1 = vld1q_u8(src + i + 16);
            uint8x16_t s2 = vld1q_u8(src + i + 32);
            uint8x16_t s3 = vld1q_u8(src + i + 48);
            vst1q_u8(dst + i, veorq_u8(d0, s0));
            vst1q_u8(dst + i + 16, veorq_u8(d1, s1));
            vst1q_u8(dst + i + 32, veorq_u8(d2, s2));
            vst1q_u8(dst + i + 48, veorq_u8(d3, s3));
        }
        for (; i + 16 <= len; i += 16) {
            vst1q_u8(dst + i, veorq_u8(vld1q_u8(dst + i), vld1q_u8(src + i)));
        }
#elif defined(__SSSE3__)
        for (; i + 16 <= len; i += 16) {
            __m128i d = _mm_loadu_si128((const __m128i *)(dst + i));
            __m128i s = _mm_loadu_si128((const __m128i *)(src + i));
            _mm_storeu_si128((__m128i *)(dst + i), _mm_xor_si128(d, s));
        }
#endif
        for (; i < len; i++) {
            dst[i] ^= src[i];
        }
        return;
    }

    size_t i = 0;
#if defined(__aarch64__)
    const uint8x16_t tbl_lo = vld1q_u8(g_gf_mul_lo[coeff]);
    const uint8x16_t tbl_hi = vld1q_u8(g_gf_mul_hi[coeff]);
    const uint8x16_t mask_0f = vdupq_n_u8(0x0f);

    for (; i + 64 <= len; i += 64) {
        uint8x16_t s0 = vld1q_u8(src + i);
        uint8x16_t s1 = vld1q_u8(src + i + 16);
        uint8x16_t s2 = vld1q_u8(src + i + 32);
        uint8x16_t s3 = vld1q_u8(src + i + 48);

        uint8x16_t p0 = veorq_u8(vqtbl1q_u8(tbl_lo, vandq_u8(s0, mask_0f)), vqtbl1q_u8(tbl_hi, vshrq_n_u8(s0, 4)));
        uint8x16_t p1 = veorq_u8(vqtbl1q_u8(tbl_lo, vandq_u8(s1, mask_0f)), vqtbl1q_u8(tbl_hi, vshrq_n_u8(s1, 4)));
        uint8x16_t p2 = veorq_u8(vqtbl1q_u8(tbl_lo, vandq_u8(s2, mask_0f)), vqtbl1q_u8(tbl_hi, vshrq_n_u8(s2, 4)));
        uint8x16_t p3 = veorq_u8(vqtbl1q_u8(tbl_lo, vandq_u8(s3, mask_0f)), vqtbl1q_u8(tbl_hi, vshrq_n_u8(s3, 4)));

        vst1q_u8(dst + i, veorq_u8(vld1q_u8(dst + i), p0));
        vst1q_u8(dst + i + 16, veorq_u8(vld1q_u8(dst + i + 16), p1));
        vst1q_u8(dst + i + 32, veorq_u8(vld1q_u8(dst + i + 32), p2));
        vst1q_u8(dst + i + 48, veorq_u8(vld1q_u8(dst + i + 48), p3));
    }
    for (; i + 16 <= len; i += 16) {
        uint8x16_t s = vld1q_u8(src + i);
        uint8x16_t p = veorq_u8(vqtbl1q_u8(tbl_lo, vandq_u8(s, mask_0f)), vqtbl1q_u8(tbl_hi, vshrq_n_u8(s, 4)));
        vst1q_u8(dst + i, veorq_u8(vld1q_u8(dst + i), p));
    }
#elif defined(__SSSE3__)
    const __m128i tbl_lo = _mm_load_si128((const __m128i *)g_gf_mul_lo[coeff]);
    const __m128i tbl_hi = _mm_load_si128((const __m128i *)g_gf_mul_hi[coeff]);
    const __m128i mask_0f = _mm_set1_epi8(0x0f);

    for (; i + 16 <= len; i += 16) {
        __m128i s = _mm_loadu_si128((const __m128i *)(src + i));
        __m128i d = _mm_loadu_si128((const __m128i *)(dst + i));
        __m128i p = _mm_xor_si128(
            _mm_shuffle_epi8(tbl_lo, _mm_and_si128(s, mask_0f)),
            _mm_shuffle_epi8(tbl_hi, _mm_and_si128(_mm_srli_epi16(s, 4), mask_0f)));
        _mm_storeu_si128((__m128i *)(dst + i), _mm_xor_si128(d, p));
    }
#endif
    const uint8_t *lo = g_gf_mul_lo[coeff];
    const uint8_t *hi = g_gf_mul_hi[coeff];
    for (; i < len; i++) {
        uint8_t v = src[i];
        dst[i] ^= lo[v & 0x0f] ^ hi[v >> 4];
    }
}

/* In-place Gauss-Jordan inversion of an (n x n) matrix over GF(2^8). */
static int ds_gf256_invert_matrix(uint8_t *mat, uint8_t *inv, uint32_t n) {
    memset(inv, 0, (size_t)n * (size_t)n);
    for (uint32_t i = 0; i < n; i++) {
        inv[i * n + i] = 1;
    }

    for (uint32_t col = 0; col < n; col++) {
        uint32_t pivot = col;
        while (pivot < n && mat[pivot * n + col] == 0) {
            pivot++;
        }
        if (pivot == n) {
            return -1;
        }
        if (pivot != col) {
            for (uint32_t j = 0; j < n; j++) {
                uint8_t tmp = mat[col * n + j];
                mat[col * n + j] = mat[pivot * n + j];
                mat[pivot * n + j] = tmp;

                tmp = inv[col * n + j];
                inv[col * n + j] = inv[pivot * n + j];
                inv[pivot * n + j] = tmp;
            }
        }

        uint8_t diag = mat[col * n + col];
        if (diag != 1) {
            uint8_t inv_diag = g_gf_inv[diag];
            for (uint32_t j = 0; j < n; j++) {
                mat[col * n + j] = ds_gf256_mul(mat[col * n + j], inv_diag);
                inv[col * n + j] = ds_gf256_mul(inv[col * n + j], inv_diag);
            }
        }

        for (uint32_t row = 0; row < n; row++) {
            if (row == col) {
                continue;
            }
            uint8_t factor = mat[row * n + col];
            if (factor != 0) {
                for (uint32_t j = 0; j < n; j++) {
                    mat[row * n + j] ^= ds_gf256_mul(factor, mat[col * n + j]);
                    inv[row * n + j] ^= ds_gf256_mul(factor, inv[col * n + j]);
                }
            }
        }
    }
    return 0;
}

int ds_reed_solomon_encode(
    uint8_t *shard_buffer,
    size_t shard_size,
    size_t stride,
    uint32_t data_shards,
    uint32_t parity_shards
) {
    if (!shard_buffer || shard_size == 0 || stride < shard_size || data_shards == 0 || parity_shards == 0) {
        return -1;
    }
    if ((uint64_t)data_shards + (uint64_t)parity_shards > 256ULL) {
        return -1;
    }

    pthread_once(&g_gf_once, ds_gf256_init_tables);

    for (uint32_t r = 0; r < parity_shards; r++) {
        uint8_t *parity_ptr = shard_buffer + (size_t)(data_shards + r) * stride;
        memset(parity_ptr, 0, shard_size);
        for (uint32_t c = 0; c < data_shards; c++) {
            uint8_t coeff = g_gf_inv[r ^ (parity_shards + c)];
            const uint8_t *data_ptr = shard_buffer + (size_t)c * stride;
            ds_gf256_muladd_region(parity_ptr, data_ptr, coeff, shard_size);
        }
    }
    return 0;
}

int ds_reed_solomon_reconstruct(
    uint8_t *shard_buffer,
    size_t shard_size,
    size_t stride,
    uint32_t data_shards,
    uint32_t parity_shards,
    const uint8_t *shard_present
) {
    if (!shard_buffer || !shard_present || shard_size == 0 || stride < shard_size || data_shards == 0) {
        return -1;
    }
    uint64_t total_shards64 = (uint64_t)data_shards + (uint64_t)parity_shards;
    if (total_shards64 > 256ULL) {
        return -1;
    }

    uint32_t missing_data_idx[256];
    uint32_t present_data_idx[256];
    uint32_t avail_parity_idx[256];
    uint32_t missing_count = 0;
    uint32_t present_data_count = 0;
    uint32_t avail_parity_count = 0;

    for (uint32_t i = 0; i < data_shards; i++) {
        if (shard_present[i]) {
            present_data_idx[present_data_count++] = i;
        } else {
            missing_data_idx[missing_count++] = i;
        }
    }

    if (missing_count == 0) {
        return 0;
    }

    for (uint32_t r = 0; r < parity_shards && avail_parity_count < missing_count; r++) {
        if (shard_present[data_shards + r]) {
            avail_parity_idx[avail_parity_count++] = r;
        }
    }

    if (avail_parity_count < missing_count) {
        return -2; /* Insufficient parity shards received */
    }

    pthread_once(&g_gf_once, ds_gf256_init_tables);

    /* Stack-allocate for common loss counts (<= 32 missing shards), fallback to heap only for extreme frames */
    uint8_t stack_sub[32 * 32];
    uint8_t stack_inv[32 * 32];
    uint8_t *sub_mat = (missing_count <= 32) ? stack_sub : (uint8_t *)malloc((size_t)missing_count * missing_count);
    uint8_t *inv_mat = (missing_count <= 32) ? stack_inv : (uint8_t *)malloc((size_t)missing_count * missing_count);
    if (!sub_mat || !inv_mat) {
        if (sub_mat != stack_sub) free(sub_mat);
        if (inv_mat != stack_inv) free(inv_mat);
        return -3;
    }

    for (uint32_t u = 0; u < missing_count; u++) {
        uint32_t r = avail_parity_idx[u];
        for (uint32_t v = 0; v < missing_count; v++) {
            uint32_t col = missing_data_idx[v];
            sub_mat[u * missing_count + v] = g_gf_inv[r ^ (parity_shards + col)];
        }
    }

    int inv_rc = ds_gf256_invert_matrix(sub_mat, inv_mat, missing_count);
    if (inv_rc != 0) {
        if (sub_mat != stack_sub) free(sub_mat);
        if (inv_mat != stack_inv) free(inv_mat);
        return -4;
    }

    /* Reconstruct each missing source shard:
     * D_{missing[w]} = sum_u inv[w, u] * P_{avail[u]}
     *                ^ sum_{j in present_data} (sum_u inv[w, u] * C[avail[u], j]) * D_j
     */
    for (uint32_t w = 0; w < missing_count; w++) {
        uint8_t *dst_ptr = shard_buffer + (size_t)missing_data_idx[w] * stride;
        memset(dst_ptr, 0, shard_size);

        for (uint32_t u = 0; u < missing_count; u++) {
            uint8_t coeff = inv_mat[w * missing_count + u];
            const uint8_t *parity_ptr = shard_buffer + (size_t)(data_shards + avail_parity_idx[u]) * stride;
            ds_gf256_muladd_region(dst_ptr, parity_ptr, coeff, shard_size);
        }

        for (uint32_t p = 0; p < present_data_count; p++) {
            uint32_t col = present_data_idx[p];
            uint8_t combined_coeff = 0;
            for (uint32_t u = 0; u < missing_count; u++) {
                uint32_t r = avail_parity_idx[u];
                combined_coeff ^= ds_gf256_mul(inv_mat[w * missing_count + u], g_gf_inv[r ^ (parity_shards + col)]);
            }
            const uint8_t *src_ptr = shard_buffer + (size_t)col * stride;
            ds_gf256_muladd_region(dst_ptr, src_ptr, combined_coeff, shard_size);
        }
    }

    if (sub_mat != stack_sub) free(sub_mat);
    if (inv_mat != stack_inv) free(inv_mat);
    return 0;
}

/* ============================================================================
 * 3. secp256k1 Elliptic Curve Diffie-Hellman (256-bit Prime Field p = 2^256 - 2^32 - 977)
 * ============================================================================ */

typedef struct {
    uint64_t d[4]; /* Little-endian 64-bit limbs */
} ds_fe256;

typedef struct {
    ds_fe256 x;
    ds_fe256 y;
    ds_fe256 z;
    int infinity;
} ds_secp_jac;

static const ds_fe256 DS_SECP_P = {{
    0xFFFFFFFEFFFFFC2FULL,
    0xFFFFFFFFFFFFFFFFULL,
    0xFFFFFFFFFFFFFFFFULL,
    0xFFFFFFFFFFFFFFFFULL
}};

static const ds_fe256 DS_SECP_N = {{
    0xBFD25E8CD0364141ULL,
    0xBAAEDCE6AF48A03BULL,
    0xFFFFFFFFFFFFFFFEULL,
    0xFFFFFFFFFFFFFFFFULL
}};

static const ds_fe256 DS_SECP_GX = {{
    0x59F2815B16F81798ULL,
    0x029BFCDB2DCE28D9ULL,
    0x55A06295CE870B07ULL,
    0x79BE667EF9DCBBACULL
}};

static const ds_fe256 DS_SECP_GY = {{
    0x9C47D08FFB10D4B8ULL,
    0xFD17B448A6855419ULL,
    0x5DA4FBFC0E1108A8ULL,
    0x483ADA7726A3C465ULL
}};

#define DS_SECP_K 0x1000003D1ULL

static int ds_fe_cmp(const ds_fe256 *a, const ds_fe256 *b) {
    for (int i = 3; i >= 0; i--) {
        if (a->d[i] > b->d[i]) return 1;
        if (a->d[i] < b->d[i]) return -1;
    }
    return 0;
}

static int ds_fe_is_zero(const ds_fe256 *a) {
    return (a->d[0] | a->d[1] | a->d[2] | a->d[3]) == 0;
}

static void ds_fe_from_be(ds_fe256 *r, const uint8_t be[32]) {
    for (int limb = 0; limb < 4; limb++) {
        int off = (3 - limb) * 8;
        r->d[limb] = ((uint64_t)be[off + 0] << 56) |
                     ((uint64_t)be[off + 1] << 48) |
                     ((uint64_t)be[off + 2] << 40) |
                     ((uint64_t)be[off + 3] << 32) |
                     ((uint64_t)be[off + 4] << 24) |
                     ((uint64_t)be[off + 5] << 16) |
                     ((uint64_t)be[off + 6] << 8)  |
                     ((uint64_t)be[off + 7]);
    }
}

static void ds_fe_to_be(const ds_fe256 *a, uint8_t be[32]) {
    for (int limb = 0; limb < 4; limb++) {
        int off = (3 - limb) * 8;
        uint64_t v = a->d[limb];
        be[off + 0] = (uint8_t)(v >> 56);
        be[off + 1] = (uint8_t)(v >> 48);
        be[off + 2] = (uint8_t)(v >> 40);
        be[off + 3] = (uint8_t)(v >> 32);
        be[off + 4] = (uint8_t)(v >> 24);
        be[off + 5] = (uint8_t)(v >> 16);
        be[off + 6] = (uint8_t)(v >> 8);
        be[off + 7] = (uint8_t)(v);
    }
}

static void ds_fe_sub_raw(ds_fe256 *r, const ds_fe256 *a, const ds_fe256 *b) {
    unsigned __int128 borrow = 0;
    for (int i = 0; i < 4; i++) {
        unsigned __int128 ai = a->d[i];
        unsigned __int128 bi = (unsigned __int128)b->d[i] + borrow;
        if (ai >= bi) {
            r->d[i] = (uint64_t)(ai - bi);
            borrow = 0;
        } else {
            r->d[i] = (uint64_t)((((unsigned __int128)1 << 64) + ai) - bi);
            borrow = 1;
        }
    }
}

static void ds_fe_add(ds_fe256 *r, const ds_fe256 *a, const ds_fe256 *b) {
    ds_fe256 tmp;
    unsigned __int128 carry = 0;
    for (int i = 0; i < 4; i++) {
        unsigned __int128 sum = (unsigned __int128)a->d[i] + b->d[i] + carry;
        tmp.d[i] = (uint64_t)sum;
        carry = sum >> 64;
    }
    if (carry) {
        unsigned __int128 c2 = DS_SECP_K;
        for (int i = 0; i < 4 && c2; i++) {
            unsigned __int128 sum = (unsigned __int128)tmp.d[i] + c2;
            tmp.d[i] = (uint64_t)sum;
            c2 = sum >> 64;
        }
    }
    if (ds_fe_cmp(&tmp, &DS_SECP_P) >= 0) {
        ds_fe_sub_raw(&tmp, &tmp, &DS_SECP_P);
    }
    *r = tmp;
}

static void ds_fe_sub(ds_fe256 *r, const ds_fe256 *a, const ds_fe256 *b) {
    if (ds_fe_cmp(a, b) >= 0) {
        ds_fe_sub_raw(r, a, b);
    } else {
        ds_fe256 diff;
        ds_fe_sub_raw(&diff, b, a);
        ds_fe_sub_raw(r, &DS_SECP_P, &diff);
    }
}

static void ds_fe_mul(ds_fe256 *r, const ds_fe256 *a, const ds_fe256 *b) {
    uint64_t t[8] = {0};

    for (int i = 0; i < 4; i++) {
        unsigned __int128 carry = 0;
        for (int j = 0; j < 4; j++) {
            unsigned __int128 prod = (unsigned __int128)a->d[i] * b->d[j] + t[i + j] + carry;
            t[i + j] = (uint64_t)prod;
            carry = prod >> 64;
        }
        t[i + 4] = (uint64_t)carry;
    }

    /* Reduce high 256 bits t[4..7] via 2^256 == DS_SECP_K (mod p) */
    uint64_t u[5] = {0};
    unsigned __int128 c = 0;
    for (int i = 0; i < 4; i++) {
        unsigned __int128 prod = (unsigned __int128)t[4 + i] * DS_SECP_K + c;
        u[i] = (uint64_t)prod;
        c = prod >> 64;
    }
    u[4] = (uint64_t)c;

    ds_fe256 acc;
    c = 0;
    for (int i = 0; i < 4; i++) {
        unsigned __int128 sum = (unsigned __int128)t[i] + u[i] + c;
        acc.d[i] = (uint64_t)sum;
        c = sum >> 64;
    }
    uint64_t top = u[4] + (uint64_t)c;

    /* Fold `top * DS_SECP_K` (at most 66 bits) */
    unsigned __int128 top_prod = (unsigned __int128)top * DS_SECP_K;
    uint64_t tp_lo = (uint64_t)top_prod;
    uint64_t tp_hi = (uint64_t)(top_prod >> 64);

    unsigned __int128 s0 = (unsigned __int128)acc.d[0] + tp_lo;
    acc.d[0] = (uint64_t)s0;
    unsigned __int128 s1 = (unsigned __int128)acc.d[1] + tp_hi + (s0 >> 64);
    acc.d[1] = (uint64_t)s1;
    unsigned __int128 s2 = (unsigned __int128)acc.d[2] + (s1 >> 64);
    acc.d[2] = (uint64_t)s2;
    unsigned __int128 s3 = (unsigned __int128)acc.d[3] + (s2 >> 64);
    acc.d[3] = (uint64_t)s3;

    if (s3 >> 64) {
        unsigned __int128 cf = DS_SECP_K;
        for (int i = 0; i < 4 && cf; i++) {
            unsigned __int128 sm = (unsigned __int128)acc.d[i] + cf;
            acc.d[i] = (uint64_t)sm;
            cf = sm >> 64;
        }
    }

    while (ds_fe_cmp(&acc, &DS_SECP_P) >= 0) {
        ds_fe_sub_raw(&acc, &acc, &DS_SECP_P);
    }

    *r = acc;
}

static void ds_fe_sqr(ds_fe256 *r, const ds_fe256 *a) {
    ds_fe_mul(r, a, a);
}

/* Fermat inversion a^(p - 2) mod p */
static void ds_fe_inv(ds_fe256 *r, const ds_fe256 *a) {
    static const ds_fe256 p_minus_2 = {{
        0xFFFFFFFEFFFFFC2DULL,
        0xFFFFFFFFFFFFFFFFULL,
        0xFFFFFFFFFFFFFFFFULL,
        0xFFFFFFFFFFFFFFFFULL
    }};

    ds_fe256 result = {{1, 0, 0, 0}};
    ds_fe256 base = *a;

    for (int limb = 0; limb < 4; limb++) {
        uint64_t word = p_minus_2.d[limb];
        for (int bit = 0; bit < 64; bit++) {
            if ((word >> bit) & 1ULL) {
                ds_fe_mul(&result, &result, &base);
            }
            ds_fe_sqr(&base, &base);
        }
    }
    *r = result;
}

static void ds_jac_double(ds_secp_jac *r, const ds_secp_jac *p) {
    if (p->infinity || ds_fe_is_zero(&p->z) || ds_fe_is_zero(&p->y)) {
        memset(r, 0, sizeof(*r));
        r->infinity = 1;
        return;
    }

    ds_fe256 y2, s, x2, m, x3, y4, eight_y4, y3, z3, tmp;

    /* y2 = Y^2 */
    ds_fe_sqr(&y2, &p->y);

    /* s = 4 * X * Y^2 */
    ds_fe_mul(&s, &p->x, &y2);
    ds_fe_add(&s, &s, &s);
    ds_fe_add(&s, &s, &s);

    /* m = 3 * X^2 (since curve parameter a = 0 on secp256k1) */
    ds_fe_sqr(&x2, &p->x);
    ds_fe_add(&m, &x2, &x2);
    ds_fe_add(&m, &m, &x2);

    /* x3 = m^2 - 2 * s */
    ds_fe_sqr(&x3, &m);
    ds_fe_sub(&x3, &x3, &s);
    ds_fe_sub(&x3, &x3, &s);

    /* eight_y4 = 8 * Y^4 */
    ds_fe_sqr(&y4, &y2);
    ds_fe_add(&eight_y4, &y4, &y4);
    ds_fe_add(&eight_y4, &eight_y4, &eight_y4);
    ds_fe_add(&eight_y4, &eight_y4, &eight_y4);

    /* y3 = m * (s - x3) - 8 * Y^4 */
    ds_fe_sub(&tmp, &s, &x3);
    ds_fe_mul(&y3, &m, &tmp);
    ds_fe_sub(&y3, &y3, &eight_y4);

    /* z3 = 2 * Y * Z */
    ds_fe_mul(&z3, &p->y, &p->z);
    ds_fe_add(&z3, &z3, &z3);

    r->x = x3;
    r->y = y3;
    r->z = z3;
    r->infinity = 0;
}

static void ds_jac_add_affine(ds_secp_jac *r, const ds_secp_jac *p, const ds_fe256 *qx, const ds_fe256 *qy) {
    if (p->infinity || ds_fe_is_zero(&p->z)) {
        r->x = *qx;
        r->y = *qy;
        r->z = (ds_fe256){{1, 0, 0, 0}};
        r->infinity = 0;
        return;
    }

    ds_fe256 z1z1, u2, s2, h, rr, hh, hhh, v, x3, y3, z3, tmp;

    ds_fe_sqr(&z1z1, &p->z);
    ds_fe_mul(&u2, qx, &z1z1);
    ds_fe_mul(&tmp, &p->z, &z1z1);
    ds_fe_mul(&s2, qy, &tmp);

    ds_fe_sub(&h, &u2, &p->x);
    ds_fe_sub(&rr, &s2, &p->y);

    if (ds_fe_is_zero(&h)) {
        if (ds_fe_is_zero(&rr)) {
            ds_secp_jac q_jac = { *qx, *qy, {{1, 0, 0, 0}}, 0 };
            ds_jac_double(r, &q_jac);
        } else {
            memset(r, 0, sizeof(*r));
            r->infinity = 1;
        }
        return;
    }

    ds_fe_sqr(&hh, &h);
    ds_fe_mul(&hhh, &h, &hh);
    ds_fe_mul(&v, &p->x, &hh);

    /* x3 = rr^2 - hhh - 2*v */
    ds_fe_sqr(&x3, &rr);
    ds_fe_sub(&x3, &x3, &hhh);
    ds_fe_sub(&x3, &x3, &v);
    ds_fe_sub(&x3, &x3, &v);

    /* y3 = rr * (v - x3) - Y1 * hhh */
    ds_fe_sub(&tmp, &v, &x3);
    ds_fe_mul(&y3, &rr, &tmp);
    ds_fe_mul(&tmp, &p->y, &hhh);
    ds_fe_sub(&y3, &y3, &tmp);

    /* z3 = Z1 * h */
    ds_fe_mul(&z3, &p->z, &h);

    r->x = x3;
    r->y = y3;
    r->z = z3;
    r->infinity = 0;
}

static int ds_secp_scalar_mult(
    ds_fe256 *out_x,
    ds_fe256 *out_y,
    const ds_fe256 *scalar,
    const ds_fe256 *base_x,
    const ds_fe256 *base_y
) {
    if (ds_fe_is_zero(scalar) || ds_fe_cmp(scalar, &DS_SECP_N) >= 0) {
        return -1;
    }

    ds_secp_jac acc;
    memset(&acc, 0, sizeof(acc));
    acc.infinity = 1;

    for (int limb = 3; limb >= 0; limb--) {
        uint64_t word = scalar->d[limb];
        for (int bit = 63; bit >= 0; bit--) {
            ds_jac_double(&acc, &acc);
            if ((word >> bit) & 1ULL) {
                ds_jac_add_affine(&acc, &acc, base_x, base_y);
            }
        }
    }

    if (acc.infinity || ds_fe_is_zero(&acc.z)) {
        return -2;
    }

    ds_fe256 z_inv, z_inv2, z_inv3;
    ds_fe_inv(&z_inv, &acc.z);
    ds_fe_sqr(&z_inv2, &z_inv);
    ds_fe_mul(out_x, &acc.x, &z_inv2);

    if (out_y) {
        ds_fe_mul(&z_inv3, &z_inv2, &z_inv);
        ds_fe_mul(out_y, &acc.y, &z_inv3);
    }
    return 0;
}

static int ds_secp_is_on_curve(const ds_fe256 *x, const ds_fe256 *y) {
    if (ds_fe_cmp(x, &DS_SECP_P) >= 0 || ds_fe_cmp(y, &DS_SECP_P) >= 0) {
        return 0;
    }
    ds_fe256 lhs, x2, rhs;
    static const ds_fe256 seven = {{7, 0, 0, 0}};
    ds_fe_sqr(&lhs, y);
    ds_fe_sqr(&x2, x);
    ds_fe_mul(&rhs, &x2, x);
    ds_fe_add(&rhs, &rhs, &seven);
    return ds_fe_cmp(&lhs, &rhs) == 0;
}

static int ds_secp256k1_public_from_private(
    const uint8_t private_key[32],
    uint8_t public_key_out[65]
) {
    if (!private_key || !public_key_out) {
        return -1;
    }
    ds_fe256 k, px, py;
    ds_fe_from_be(&k, private_key);
    int rc = ds_secp_scalar_mult(&px, &py, &k, &DS_SECP_GX, &DS_SECP_GY);
    memset_s(&k, sizeof(k), 0, sizeof(k));
    if (rc != 0) {
        return -2;
    }
    public_key_out[0] = 0x04;
    ds_fe_to_be(&px, public_key_out + 1);
    ds_fe_to_be(&py, public_key_out + 33);
    return 0;
}

int ds_secp256k1_generate_keypair(
    uint8_t private_key_out[32],
    uint8_t public_key_out[65]
) {
    if (!private_key_out || !public_key_out) {
        return -1;
    }
    for (int attempt = 0; attempt < 16; attempt++) {
        if (SecRandomCopyBytes(kSecRandomDefault, 32, private_key_out) != errSecSuccess) {
            return -2;
        }
        if (ds_secp256k1_public_from_private(private_key_out, public_key_out) == 0) {
            return 0;
        }
    }
    return -3;
}

int ds_secp256k1_compute_shared_secret(
    const uint8_t private_key[32],
    const uint8_t *peer_public_key,
    size_t peer_public_key_len,
    uint8_t shared_secret_out[32]
) {
    if (!private_key || !peer_public_key || !shared_secret_out || peer_public_key_len != 65) {
        return -1;
    }
    if (peer_public_key[0] != 0x04) {
        return -2;
    }

    ds_fe256 k, qx, qy, sx;
    ds_fe_from_be(&k, private_key);
    ds_fe_from_be(&qx, peer_public_key + 1);
    ds_fe_from_be(&qy, peer_public_key + 33);

    if (!ds_secp_is_on_curve(&qx, &qy)) {
        memset_s(&k, sizeof(k), 0, sizeof(k));
        return -3;
    }

    int rc = ds_secp_scalar_mult(&sx, NULL, &k, &qx, &qy);
    memset_s(&k, sizeof(k), 0, sizeof(k));
    if (rc != 0) {
        memset_s(&sx, sizeof(sx), 0, sizeof(sx));
        return -4;
    }

    ds_fe_to_be(&sx, shared_secret_out);
    memset_s(&sx, sizeof(sx), 0, sizeof(sx));
    return 0;
}

/* ============================================================================
 * 4. Darwin Socket, QoS & Wireless Interface Optimization
 * ============================================================================ */

int ds_tune_realtime_udp_socket(int sockfd, bool dont_fragment) {
    if (sockfd < 0) {
        return -1;
    }

    /* Request largest receive buffer permitted by XNU (kern.ipc.maxsockbuf = 8 MB default -> 6 MB safe ceiling) */
    const int rcv_candidates[] = { 6 * 1024 * 1024, 4 * 1024 * 1024, 2 * 1024 * 1024, 1024 * 1024 };
    for (size_t i = 0; i < sizeof(rcv_candidates) / sizeof(rcv_candidates[0]); i++) {
        int rcv = rcv_candidates[i];
        if (setsockopt(sockfd, SOL_SOCKET, SO_RCVBUF, &rcv, sizeof(rcv)) == 0) {
            break;
        }
    }

    int snd = 1024 * 1024;
    (void)setsockopt(sockfd, SOL_SOCKET, SO_SNDBUF, &snd, sizeof(snd));

    int nosigpipe = 1;
    (void)setsockopt(sockfd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, sizeof(nosigpipe));

#ifdef SO_NET_SERVICE_TYPE
    int svc = NET_SERVICE_TYPE_VO; /* WMM Voice/Interactive queue on macOS Wi-Fi */
    (void)setsockopt(sockfd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &svc, sizeof(svc));
#endif

    int tos = IPTOS_LOWDELAY;
    (void)setsockopt(sockfd, IPPROTO_IP, IP_TOS, &tos, sizeof(tos));
#ifdef IPV6_TCLASS
    (void)setsockopt(sockfd, IPPROTO_IPV6, IPV6_TCLASS, &tos, sizeof(tos));
#endif

    int df = dont_fragment ? 1 : 0;
#ifdef IP_DONTFRAG
    (void)setsockopt(sockfd, IPPROTO_IP, IP_DONTFRAG, &df, sizeof(df));
#endif
#ifdef IPV6_DONTFRAG
    (void)setsockopt(sockfd, IPPROTO_IPV6, IPV6_DONTFRAG, &df, sizeof(df));
#endif

    return 0;
}

int ds_tune_control_tcp_socket(int sockfd) {
    if (sockfd < 0) {
        return -1;
    }
    int one = 1;
    (void)setsockopt(sockfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    (void)setsockopt(sockfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    (void)setsockopt(sockfd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
#ifdef SO_NET_SERVICE_TYPE
    int svc = NET_SERVICE_TYPE_VO;
    (void)setsockopt(sockfd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &svc, sizeof(svc));
#endif
    return 0;
}

void ds_elevate_realtime_thread(const char *thread_label) {
    if (thread_label) {
        pthread_setname_np(thread_label);
    }
    (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

    /* Best-effort Mach time-constraint promotion for 60/120 Hz packet pacing */
    mach_timebase_info_data_t tb = {0};
    if (mach_timebase_info(&tb) == KERN_SUCCESS && tb.numer > 0 && tb.denom > 0) {
        thread_time_constraint_policy_data_t policy;
        policy.period      = (uint32_t)(2000000ULL * tb.denom / tb.numer); /* 2.0 ms period */
        policy.computation = (uint32_t)(500000ULL  * tb.denom / tb.numer); /* 0.5 ms budget */
        policy.constraint  = (uint32_t)(1500000ULL * tb.denom / tb.numer); /* 1.5 ms deadline */
        policy.preemptible = TRUE;
        mach_port_t self_thread = mach_thread_self();
        (void)thread_policy_set(
            self_thread,
            THREAD_TIME_CONSTRAINT_POLICY,
            (thread_policy_t)&policy,
            THREAD_TIME_CONSTRAINT_POLICY_COUNT
        );
        (void)mach_port_deallocate(mach_task_self(), self_thread);
    }
}

bool ds_is_awdl_interface_running(void) {
    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) != 0 || !ifap) {
        return false;
    }
    bool running = false;
    for (struct ifaddrs *cur = ifap; cur != NULL; cur = cur->ifa_next) {
        if (cur->ifa_name && strcmp(cur->ifa_name, "awdl0") == 0) {
            if ((cur->ifa_flags & IFF_UP) && (cur->ifa_flags & IFF_RUNNING)) {
                running = true;
                break;
            }
        }
    }
    freeifaddrs(ifap);
    return running;
}
