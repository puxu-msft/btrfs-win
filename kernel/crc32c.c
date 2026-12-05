#include "btrfskm.h"
#include <intrin.h>

static ULONG   g_Crc32cTable[256];
static BOOLEAN g_UseHwCrc32c = FALSE;

VOID
BtrfsCrc32cInit(VOID)
{
    int cpuInfo[4] = { 0 };
    ULONG i, j, crc;

    /* Build Castagnoli (0x82F63B78) software fallback table */
    for (i = 0; i < 256; i++) {
        crc = i;
        for (j = 0; j < 8; j++) {
            if (crc & 1U) {
                crc = (crc >> 1) ^ 0x82F63B78UL;
            } else {
                crc >>= 1;
            }
        }
        g_Crc32cTable[i] = crc;
    }

    /* CPUID leaf 1, ECX bit 20 indicates SSE4.2 (scalar CRC32 instructions, no XMM state) */
    __cpuid(cpuInfo, 1);
    if ((cpuInfo[2] & (1 << 20)) != 0) {
        g_UseHwCrc32c = TRUE;
    } else {
        g_UseHwCrc32c = FALSE;
    }
}

ULONG
BtrfsCrc32c(
    ULONG InitialCrc,
    const UCHAR* Data,
    SIZE_T Length
    )
{
    ULONG crc = InitialCrc;
    SIZE_T i = 0;

    if (Data == NULL || Length == 0) {
        return crc;
    }

    if (g_UseHwCrc32c) {
        ULONGLONG crc64 = (ULONGLONG)crc;
        /* Process 8 bytes at a time using hardware CRC32Q */
        while (i + 8 <= Length) {
            ULONGLONG val;
            RtlCopyMemory(&val, Data + i, sizeof(val));
            crc64 = _mm_crc32_u64(crc64, val);
            i += 8;
        }
        crc = (ULONG)crc64;
        while (i + 4 <= Length) {
            ULONG val32;
            RtlCopyMemory(&val32, Data + i, sizeof(val32));
            crc = _mm_crc32_u32(crc, val32);
            i += 4;
        }
        while (i < Length) {
            crc = _mm_crc32_u8(crc, Data[i]);
            i++;
        }
        return crc;
    }

    for (i = 0; i < Length; i++) {
        crc = g_Crc32cTable[(crc ^ Data[i]) & 0xFFU] ^ (crc >> 8);
    }
    return crc;
}

/*
 * Standard Btrfs CRC32C checksum: start from ~0U, feed data, final-invert (~crc).
 * Matches Linux btrfs_crc32c(~0, buf, len) ^ ~0 (IEEE/iSCSI Castagnoli CRC32C).
 */
ULONG
BtrfsCrc32cBtrfs(
    const UCHAR* Data,
    SIZE_T Length
    )
{
    return ~BtrfsCrc32c(~0UL, Data, Length);
}

/*
 * Btrfs DIR_ITEM name hash: raw crc32c(~1U, name) without final invert.
 */
ULONGLONG
BtrfsNameHash(
    const CHAR* Name,
    SIZE_T Length
    )
{
    return (ULONGLONG)BtrfsCrc32c(~1UL, (const UCHAR*)Name, Length);
}
