#include "minilzo.h"
#include <stddef.h>

int btrfs_lzo_compress(const unsigned char *in, size_t in_len,
                       unsigned char *out, size_t *out_len) {
    lzo_align_t work[(LZO1X_1_MEM_COMPRESS + sizeof(lzo_align_t) - 1) /
                     sizeof(lzo_align_t)];
    lzo_uint len = *out_len;
    int rc = lzo1x_1_compress(in, in_len, out, &len, work);
    *out_len = len;
    return rc;
}

int btrfs_lzo_decompress(const unsigned char *in, size_t in_len,
                         unsigned char *out, size_t *out_len) {
    lzo_uint len = *out_len;
    int rc = lzo1x_decompress_safe(in, in_len, out, &len, NULL);
    *out_len = len;
    return rc;
}
