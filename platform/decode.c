// SPDX-License-Identifier: Apache-2.0
// Streaming adapter to the BSD-licensed upstream decoder (see zstd/LICENSE),
// plus a fast raw LZ4 block codec for SquashFS data blocks.
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include "zstd/zstddeclib.c"

int64_t lk_unzstd(int64_t input, int64_t output) {
    unsigned char in[65536], out[65536];
    ZSTD_DStream *d = ZSTD_createDStream();
    if (!d) return -1;
    size_t more = 1;
    int result = -1;
    for (;;) {
        ssize_t n = read(input, in, sizeof in);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { if (!n && !more) result = 0; break; }
        ZSTD_inBuffer src = { in, (size_t)n, 0 };
        while (src.pos < src.size) {
            ZSTD_outBuffer dst = { out, sizeof out, 0 };
            more = ZSTD_decompressStream(d, &dst, &src);
            if (ZSTD_isError(more)) goto end;
            for (size_t pos = 0; pos < dst.pos;) {
                ssize_t k = write(output, out + pos, dst.pos - pos);
                if (k < 0 && errno == EINTR) continue;
                if (k <= 0) goto end;
                pos += k;
            }
        }
    }
end:
    ZSTD_freeDStream(d);
    return result;
}

static inline uint32_t lz4_rd32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static inline uint64_t lz4_rd64(const uint8_t *p) { uint64_t v; memcpy(&v, p, 8); return v; }

// Raw LZ4 block compression (compatible with Linux kernel LZ4_decompress_safe).
// Returns compressed byte count (>0) if strictly <= dst_cap, else 0.
int64_t lk_lz4_compress_raw(const uint8_t *src, int64_t src_len, uint8_t *dst, int64_t dst_cap) {
    if (src_len < 256 || dst_cap <= 0 || src_len > 1048576) return 0;
    // 2048-entry 16-bit hash table (4 KiB): fits in L1 cache and is cheap to clear.
    // Valid for blocks <= 128 KiB using 32-bit positions? Store (pos+1) in uint32_t[1024] (4 KiB).
    uint32_t table[1024];
    memset(table, 0, sizeof table);
    const uint8_t *ip = src + 1;
    const uint8_t *anchor = src;
    const uint8_t *const iend = src + src_len;
    const uint8_t *const mflimit = iend - 12;
    const uint8_t *const matchlimit = iend - 5;
    uint8_t *op = dst;
    uint8_t *const oend = dst + dst_cap;

    for (;;) {
        const uint8_t *ref = NULL;
        uint32_t step = 1, search = 1 << 6;
        while (ip < mflimit) {
            uint32_t v = lz4_rd32(ip);
            uint32_t h = (v * 2654435761u) >> 22;
            uint32_t pos = (uint32_t)(ip - src);
            uint32_t prev = table[h];
            table[h] = pos + 1;
            if (prev > 0) {
                const uint8_t *cand = src + (prev - 1);
                if ((size_t)(ip - cand) <= 65535 && lz4_rd32(cand) == v) {
                    ref = cand;
                    break;
                }
            }
            ip += step;
            step = (search++ >> 6);
        }
        if (!ref) break;

        while (ip > anchor && ref > src && ip[-1] == ref[-1]) { ip--; ref--; }

        size_t lit_len = (size_t)(ip - anchor);
        uint8_t *token = op++;
        if (op + lit_len + (lit_len / 255) + 8 >= oend) return 0;
        if (lit_len >= 15) {
            *token = 15 << 4;
            size_t rem = lit_len - 15;
            while (rem >= 255) { *op++ = 255; rem -= 255; }
            *op++ = (uint8_t)rem;
        } else {
            *token = (uint8_t)(lit_len << 4);
        }
        if (lit_len > 0) { memcpy(op, anchor, lit_len); op += lit_len; }

        uint16_t off = (uint16_t)(ip - ref);
        *op++ = (uint8_t)(off & 0xff);
        *op++ = (uint8_t)(off >> 8);

        ip += 4; ref += 4;
        const uint8_t *mstart = ip;
        while (ip + 8 <= matchlimit) {
            uint64_t diff = lz4_rd64(ip) ^ lz4_rd64(ref);
            if (diff) { ip += (size_t)(__builtin_ctzll(diff) >> 3); goto matched; }
            ip += 8; ref += 8;
        }
        while (ip < matchlimit && *ip == *ref) { ip++; ref++; }
    matched:;
        size_t mlen = (size_t)(ip - mstart);
        if (op + (mlen / 255) + 6 >= oend) return 0;
        if (mlen >= 15) {
            *token |= 15;
            size_t rem = mlen - 15;
            while (rem >= 255) { *op++ = 255; rem -= 255; }
            *op++ = (uint8_t)rem;
        } else {
            *token |= (uint8_t)mlen;
        }
        anchor = ip;
        if (ip >= mflimit) break;
        table[(lz4_rd32(ip - 2) * 2654435761u) >> 22] = (uint32_t)(ip - 2 - src) + 1;
    }

    size_t last_lit = (size_t)(iend - anchor);
    if (op + 1 + (last_lit >= 15 ? (last_lit - 15) / 255 + 1 : 0) + last_lit > oend) return 0;
    if (last_lit >= 15) {
        *op++ = 15 << 4;
        size_t rem = last_lit - 15;
        while (rem >= 255) { *op++ = 255; rem -= 255; }
        *op++ = (uint8_t)rem;
    } else {
        *op++ = (uint8_t)(last_lit << 4);
    }
    if (last_lit > 0) { memcpy(op, anchor, last_lit); op += last_lit; }
    return (int64_t)(op - dst);
}

// Raw LZ4 block decompression. Returns decompressed bytes, or -1 on error.
int64_t lk_lz4_decompress_raw(const uint8_t *src, int64_t src_len, uint8_t *dst, int64_t dst_cap) {
    if (src_len < 0 || dst_cap < 0) return -1;
    const uint8_t *ip = src;
    const uint8_t *const iend = src + src_len;
    uint8_t *op = dst;
    uint8_t *const oend = dst + dst_cap;

    while (ip < iend) {
        uint8_t token = *ip++;
        size_t lit_len = (size_t)(token >> 4);
        if (lit_len == 15) {
            for (;;) {
                if (ip >= iend) return -1;
                uint8_t s = *ip++;
                lit_len += s;
                if (s != 255) break;
            }
        }
        if ((size_t)(iend - ip) < lit_len || (size_t)(oend - op) < lit_len) return -1;
        if (lit_len > 0) { memcpy(op, ip, lit_len); ip += lit_len; op += lit_len; }
        if (ip >= iend) break;

        if ((size_t)(iend - ip) < 2) return -1;
        uint16_t off = (uint16_t)ip[0] | ((uint16_t)ip[1] << 8);
        ip += 2;
        if (off == 0 || (size_t)(op - dst) < off) return -1;

        size_t mlen = (size_t)(token & 15) + 4;
        if ((token & 15) == 15) {
            for (;;) {
                if (ip >= iend) return -1;
                uint8_t s = *ip++;
                mlen += s;
                if (s != 255) break;
            }
        }
        if ((size_t)(oend - op) < mlen) return -1;
        const uint8_t *ref = op - off;
        for (size_t i = 0; i < mlen; i++) op[i] = ref[i];
        op += mlen;
    }
    return (int64_t)(op - dst);
}
