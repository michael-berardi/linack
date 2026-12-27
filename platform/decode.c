// SPDX-License-Identifier: Apache-2.0
// Streaming adapter to the BSD-licensed upstream decoder (see zstd/LICENSE).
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
