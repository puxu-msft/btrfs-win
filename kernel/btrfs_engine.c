#include "btrfskm.h"

#define BTRFS_ACQUIRE_SHARED(res) \
    do { KeEnterCriticalRegion(); ExAcquireResourceSharedLite((res), TRUE); } while (0)

#define BTRFS_ACQUIRE_EXCLUSIVE(res) \
    do { KeEnterCriticalRegion(); ExAcquireResourceExclusiveLite((res), TRUE); } while (0)

#define BTRFS_RELEASE(res) \
    do { ExReleaseResourceLite((res)); KeLeaveCriticalRegion(); } while (0)

static __inline BOOLEAN
IsPowerOfTwoUlong(ULONG v)
{
    return (v != 0) && ((v & (v - 1)) == 0);
}

static __inline int
CompareDiskKey(const BTRFS_DISK_KEY* a, const BTRFS_DISK_KEY* b)
{
    if (a->ObjectId < b->ObjectId) return -1;
    if (a->ObjectId > b->ObjectId) return 1;
    if (a->Type < b->Type) return -1;
    if (a->Type > b->Type) return 1;
    if (a->Offset < b->Offset) return -1;
    if (a->Offset > b->Offset) return 1;
    return 0;
}

/* ===================== Lower Block Device I/O ===================== */

NTSTATUS
BtrfsQueryDiskGeometry(
    _In_  PDEVICE_OBJECT TargetDevice,
    _Out_ PULONGLONG     DiskSize,
    _Out_ PULONG         BytesPerSector
    )
{
    NTSTATUS status;
    KEVENT event;
    IO_STATUS_BLOCK iosb;
    PIRP irp;
    GET_LENGTH_INFORMATION lenInfo;
    DISK_GEOMETRY geom;

    *DiskSize = 0;
    *BytesPerSector = 512;

    RtlZeroMemory(&lenInfo, sizeof(lenInfo));
    KeInitializeEvent(&event, NotificationEvent, FALSE);
    irp = IoBuildDeviceIoControlRequest(
        IOCTL_DISK_GET_LENGTH_INFO,
        TargetDevice,
        NULL, 0,
        &lenInfo, sizeof(lenInfo),
        FALSE,
        &event,
        &iosb);
    if (irp == NULL) {
        return STATUS_INSUFFICIENT_RESOURCES;
    }

    status = IoCallDriver(TargetDevice, irp);
    if (status == STATUS_PENDING) {
        KeWaitForSingleObject(&event, Executive, KernelMode, FALSE, NULL);
        status = iosb.Status;
    }
    if (!NT_SUCCESS(status) || lenInfo.Length.QuadPart <= 0) {
        return NT_SUCCESS(status) ? STATUS_UNRECOGNIZED_VOLUME : status;
    }
    *DiskSize = (ULONGLONG)lenInfo.Length.QuadPart;

    RtlZeroMemory(&geom, sizeof(geom));
    KeInitializeEvent(&event, NotificationEvent, FALSE);
    irp = IoBuildDeviceIoControlRequest(
        IOCTL_DISK_GET_DRIVE_GEOMETRY,
        TargetDevice,
        NULL, 0,
        &geom, sizeof(geom),
        FALSE,
        &event,
        &iosb);
    if (irp != NULL) {
        status = IoCallDriver(TargetDevice, irp);
        if (status == STATUS_PENDING) {
            KeWaitForSingleObject(&event, Executive, KernelMode, FALSE, NULL);
            status = iosb.Status;
        }
        if (NT_SUCCESS(status) && IsPowerOfTwoUlong(geom.BytesPerSector) &&
            geom.BytesPerSector >= 512 && geom.BytesPerSector <= 65536) {
            *BytesPerSector = geom.BytesPerSector;
        }
    }

    return STATUS_SUCCESS;
}

static NTSTATUS
BtrfsLowerIoCompletion(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP           Irp,
    _In_ PVOID          Context
    )
{
    PKEVENT evt = (PKEVENT)Context;
    UNREFERENCED_PARAMETER(DeviceObject);
    UNREFERENCED_PARAMETER(Irp);
    KeSetEvent(evt, IO_NO_INCREMENT, FALSE);
    return STATUS_MORE_PROCESSING_REQUIRED;
}

/*
 * APC-independent synchronous lower block read using IoAllocateIrp + completion event.
 * Safe at both PASSIVE_LEVEL and APC_LEVEL (required for IRP_PAGING_IO).
 */
static NTSTATUS
BtrfsReadDeviceAlignedChunk(
    _In_ PDEVICE_OBJECT TargetDevice,
    _In_ ULONGLONG      AlignedOffset,
    _Out_writes_bytes_(AlignedLength) PVOID NonPagedBuf,
    _In_ ULONG          AlignedLength
    )
{
    KEVENT event;
    PIRP irp;
    PMDL mdl = NULL;
    PIO_STACK_LOCATION nextSp;
    NTSTATUS status;
    ULONG_PTR info = 0;

    irp = IoAllocateIrp(TargetDevice->StackSize, FALSE);
    if (irp == NULL) {
        return STATUS_INSUFFICIENT_RESOURCES;
    }

    if (BooleanFlagOn(TargetDevice->Flags, DO_DIRECT_IO)) {
        mdl = IoAllocateMdl(NonPagedBuf, AlignedLength, FALSE, FALSE, irp);
        if (mdl == NULL) {
            IoFreeIrp(irp);
            return STATUS_INSUFFICIENT_RESOURCES;
        }
        MmBuildMdlForNonPagedPool(mdl);
    } else if (BooleanFlagOn(TargetDevice->Flags, DO_BUFFERED_IO)) {
        irp->AssociatedIrp.SystemBuffer = NonPagedBuf;
    } else {
        irp->UserBuffer = NonPagedBuf;
    }

    nextSp = IoGetNextIrpStackLocation(irp);
    nextSp->MajorFunction = IRP_MJ_READ;
    nextSp->Flags |= SL_OVERRIDE_VERIFY_VOLUME;
    nextSp->Parameters.Read.Length = AlignedLength;
    nextSp->Parameters.Read.ByteOffset.QuadPart = (LONGLONG)AlignedOffset;

    KeInitializeEvent(&event, NotificationEvent, FALSE);
    IoSetCompletionRoutine(irp, BtrfsLowerIoCompletion, &event, TRUE, TRUE, TRUE);

    status = IoCallDriver(TargetDevice, irp);
    if (status == STATUS_PENDING) {
        KeWaitForSingleObject(&event, Executive, KernelMode, FALSE, NULL);
    }

    status = irp->IoStatus.Status;
    info = irp->IoStatus.Information;

    if (mdl != NULL) {
        IoFreeMdl(mdl);
        irp->MdlAddress = NULL;
    }
    IoFreeIrp(irp);

    if (!NT_SUCCESS(status)) {
        return status;
    }
    if (info < AlignedLength) {
        return STATUS_END_OF_FILE;
    }
    return STATUS_SUCCESS;
}

/*
 * Safe synchronous block read using driver-owned NonPagedPool bounce buffer,
 * chunked at 1 MiB max transfer size, with zero-overhead uninitialized pool
 * allocations and optional 4 KiB lookaside fast path.
 */
static NTSTATUS
BtrfsReadDeviceEx(
    _In_ PDEVICE_OBJECT TargetDevice,
    _In_ ULONG          DeviceSectorSize,
    _In_opt_ PNPAGED_LOOKASIDE_LIST Lookaside4K,
    _In_ ULONGLONG      Offset,
    _Out_writes_bytes_(Length) PVOID Buffer,
    _In_ ULONG          Length
    )
{
    const ULONG maxChunk = 1024U * 1024U;
    ULONG secSize;
    PUCHAR dst = (PUCHAR)Buffer;
    ULONG remaining = Length;
    ULONGLONG curOff = Offset;
    PUCHAR bounce = NULL;
    ULONG bounceSize = 0;
    BOOLEAN bounceFromLookaside = FALSE;
    NTSTATUS status = STATUS_SUCCESS;

    if (Length == 0) {
        return STATUS_SUCCESS;
    }

    secSize = IsPowerOfTwoUlong(DeviceSectorSize) ? DeviceSectorSize : 512U;
    if (secSize < 512U) {
        secSize = 512U;
    }

    while (remaining > 0) {
        ULONGLONG alignedStart = curOff & ~((ULONGLONG)secSize - 1ULL);
        ULONG lead = (ULONG)(curOff - alignedStart);
        ULONG step = remaining;
        ULONG alignedLen;

        if (step > maxChunk) {
            step = maxChunk;
        }
        alignedLen = (ULONG)(((ULONGLONG)lead + step + secSize - 1ULL) & ~((ULONGLONG)secSize - 1ULL));
        if (alignedLen > maxChunk + secSize) {
            step = maxChunk - secSize;
            alignedLen = (ULONG)(((ULONGLONG)lead + step + secSize - 1ULL) & ~((ULONGLONG)secSize - 1ULL));
        }

        if (bounce == NULL || bounceSize < alignedLen) {
            if (bounce != NULL) {
                if (bounceFromLookaside) {
                    ExFreeToNPagedLookasideList(Lookaside4K, bounce);
                } else {
                    ExFreePoolWithTag(bounce, BTRFS_TAG_BUF);
                }
                bounce = NULL;
                bounceFromLookaside = FALSE;
            }
            if (Lookaside4K != NULL && alignedLen <= 4096U) {
                bounce = (PUCHAR)ExAllocateFromNPagedLookasideList(Lookaside4K);
                if (bounce == NULL) {
                    return STATUS_INSUFFICIENT_RESOURCES;
                }
                bounceSize = 4096U;
                bounceFromLookaside = TRUE;
            } else {
                bounce = (PUCHAR)ExAllocatePool2(
                    POOL_FLAG_NON_PAGED | POOL_FLAG_UNINITIALIZED,
                    alignedLen,
                    BTRFS_TAG_BUF);
                if (bounce == NULL) {
                    return STATUS_INSUFFICIENT_RESOURCES;
                }
                bounceSize = alignedLen;
            }
        }

        status = BtrfsReadDeviceAlignedChunk(TargetDevice, alignedStart, bounce, alignedLen);
        if (!NT_SUCCESS(status)) {
            break;
        }

        RtlCopyMemory(dst, bounce + lead, step);
        dst += step;
        curOff += step;
        remaining -= step;
    }

    if (bounce != NULL) {
        if (bounceFromLookaside) {
            ExFreeToNPagedLookasideList(Lookaside4K, bounce);
        } else {
            ExFreePoolWithTag(bounce, BTRFS_TAG_BUF);
        }
    }
    return status;
}

NTSTATUS
BtrfsReadDevice(
    _In_ PDEVICE_OBJECT TargetDevice,
    _In_ ULONG          DeviceSectorSize,
    _In_ ULONGLONG      Offset,
    _Out_writes_bytes_(Length) PVOID Buffer,
    _In_ ULONG          Length
    )
{
    return BtrfsReadDeviceEx(TargetDevice, DeviceSectorSize, NULL, Offset, Buffer, Length);
}

/* ===================== Superblock Parsing ===================== */

static NTSTATUS
BtrfsParseSuperblockBuffer(
    _In_reads_bytes_(BTRFS_SUPER_SIZE) const UCHAR* Raw,
    _In_  ULONGLONG ExpectedBytenr,
    _Out_ BTRFS_SUPER_BLOCK* OutSb
    )
{
    const BTRFS_SUPER_BLOCK* sb = (const BTRFS_SUPER_BLOCK*)Raw;
    ULONG calcCsum;
    ULONG storedCsum;

    if (sb->Magic != BTRFS_SUPER_MAGIC_U64) {
        return STATUS_UNRECOGNIZED_VOLUME;
    }
    if (sb->Bytenr != ExpectedBytenr) {
        return STATUS_UNRECOGNIZED_VOLUME;
    }
    if (sb->CsumType != BTRFS_CSUM_TYPE_CRC32C) {
        return STATUS_UNRECOGNIZED_VOLUME;
    }

    calcCsum = BtrfsCrc32cBtrfs(Raw + 0x20, BTRFS_SUPER_SIZE - 0x20);
    RtlCopyMemory(&storedCsum, sb->Csum, sizeof(ULONG));
    if (calcCsum != storedCsum) {
        return STATUS_UNRECOGNIZED_VOLUME;
    }

    if (sb->NumDevices != 1ULL) {
        return STATUS_NOT_SUPPORTED;
    }
    if ((sb->IncompatFlags & BTRFS_UNSUPPORTED_INCOMPAT) != 0) {
        return STATUS_NOT_SUPPORTED;
    }
    if (!IsPowerOfTwoUlong(sb->SectorSize) || sb->SectorSize < 512U || sb->SectorSize > 65536U) {
        return STATUS_UNRECOGNIZED_VOLUME;
    }
    if (!IsPowerOfTwoUlong(sb->NodeSize) || sb->NodeSize < sizeof(BTRFS_HEADER) || sb->NodeSize > 65536U) {
        return STATUS_UNRECOGNIZED_VOLUME;
    }
    if (sb->SysChunkArraySize > sizeof(sb->SysChunkArray)) {
        return STATUS_UNRECOGNIZED_VOLUME;
    }

    RtlCopyMemory(OutSb, sb, sizeof(BTRFS_SUPER_BLOCK));
    return STATUS_SUCCESS;
}

static NTSTATUS
BtrfsReadBestSuperblock(
    _In_  PDEVICE_OBJECT     TargetDevice,
    _In_  ULONG              DeviceSectorSize,
    _In_  ULONGLONG          DiskSize,
    _Out_ BTRFS_SUPER_BLOCK* OutSb
    )
{
    static const ULONGLONG offsets[2] = { BTRFS_SUPER_OFFSET_0, BTRFS_SUPER_OFFSET_1 };
    PUCHAR buf;
    BOOLEAN found = FALSE;
    BTRFS_SUPER_BLOCK best;
    NTSTATUS lastErr = STATUS_UNRECOGNIZED_VOLUME;
    ULONG i;

    if (DiskSize < BTRFS_SUPER_OFFSET_0 + BTRFS_SUPER_SIZE) {
        return STATUS_UNRECOGNIZED_VOLUME;
    }

    buf = (PUCHAR)ExAllocatePool2(POOL_FLAG_NON_PAGED, BTRFS_SUPER_SIZE, BTRFS_TAG_BUF);
    if (buf == NULL) {
        return STATUS_INSUFFICIENT_RESOURCES;
    }

    RtlZeroMemory(&best, sizeof(best));
    for (i = 0; i < ARRAYSIZE(offsets); i++) {
        BTRFS_SUPER_BLOCK cand;
        NTSTATUS st;

        if (offsets[i] + BTRFS_SUPER_SIZE > DiskSize) {
            continue;
        }
        st = BtrfsReadDevice(TargetDevice, DeviceSectorSize, offsets[i], buf, BTRFS_SUPER_SIZE);
        if (!NT_SUCCESS(st)) {
            lastErr = st;
            continue;
        }
        st = BtrfsParseSuperblockBuffer(buf, offsets[i], &cand);
        if (!NT_SUCCESS(st)) {
            if (st != STATUS_UNRECOGNIZED_VOLUME) {
                lastErr = st;
            }
            continue;
        }
        if (!found || cand.Generation > best.Generation) {
            best = cand;
            found = TRUE;
        }
    }

    ExFreePoolWithTag(buf, BTRFS_TAG_BUF);

    if (!found) {
        return lastErr;
    }

    *OutSb = best;
    return STATUS_SUCCESS;
}

/* ===================== Chunk Mapping ===================== */

static NTSTATUS
BtrfsAddChunkEntry(
    _Inout_ PBTRFS_VCB Vcb,
    _In_    const BTRFS_CHUNK_ENTRY* Entry
    )
{
    ULONG lo = 0, hi = Vcb->ChunkCount;

    while (lo < hi) {
        ULONG mid = lo + (hi - lo) / 2;
        if (Vcb->Chunks[mid].Logical < Entry->Logical) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }

    if (lo < Vcb->ChunkCount && Vcb->Chunks[lo].Logical == Entry->Logical) {
        Vcb->Chunks[lo] = *Entry;
        return STATUS_SUCCESS;
    }

    if (Vcb->ChunkCount == Vcb->ChunkCapacity) {
        ULONG newCap = (Vcb->ChunkCapacity == 0) ? 32U : (Vcb->ChunkCapacity * 2U);
        PBTRFS_CHUNK_ENTRY newArr = (PBTRFS_CHUNK_ENTRY)ExAllocatePool2(
            POOL_FLAG_NON_PAGED,
            (SIZE_T)newCap * sizeof(BTRFS_CHUNK_ENTRY),
            BTRFS_TAG_CHUNK);
        if (newArr == NULL) {
            return STATUS_INSUFFICIENT_RESOURCES;
        }
        if (Vcb->Chunks != NULL) {
            RtlCopyMemory(newArr, Vcb->Chunks, (SIZE_T)Vcb->ChunkCount * sizeof(BTRFS_CHUNK_ENTRY));
            ExFreePoolWithTag(Vcb->Chunks, BTRFS_TAG_CHUNK);
        }
        Vcb->Chunks = newArr;
        Vcb->ChunkCapacity = newCap;
    }

    if (lo < Vcb->ChunkCount) {
        RtlMoveMemory(
            &Vcb->Chunks[lo + 1],
            &Vcb->Chunks[lo],
            (SIZE_T)(Vcb->ChunkCount - lo) * sizeof(BTRFS_CHUNK_ENTRY));
    }
    Vcb->Chunks[lo] = *Entry;
    Vcb->ChunkCount++;
    return STATUS_SUCCESS;
}

static NTSTATUS
BtrfsParseAndAddChunkItem(
    _Inout_ PBTRFS_VCB Vcb,
    _In_    ULONGLONG  Logical,
    _In_reads_bytes_(DataLen) const UCHAR* Data,
    _In_    ULONG      DataLen,
    _Out_opt_ PULONG   ConsumedBytes
    )
{
    const BTRFS_CHUNK_RAW* raw;
    ULONGLONG profile;
    ULONG needed;
    BTRFS_CHUNK_ENTRY entry;
    ULONG i;

    if (DataLen < sizeof(BTRFS_CHUNK_RAW)) {
        return STATUS_DISK_CORRUPT_ERROR;
    }

    raw = (const BTRFS_CHUNK_RAW*)Data;
    if (raw->NumStripes == 0 || raw->NumStripes > 2) {
        return STATUS_NOT_SUPPORTED;
    }
    profile = raw->Type & BTRFS_BLOCK_GROUP_PROFILE_MASK;
    if (profile != 0 && profile != BTRFS_BLOCK_GROUP_DUP) {
        return STATUS_NOT_SUPPORTED;
    }

    needed = sizeof(BTRFS_CHUNK_RAW) + (ULONG)raw->NumStripes * sizeof(BTRFS_STRIPE);
    if (DataLen < needed) {
        return STATUS_DISK_CORRUPT_ERROR;
    }

    RtlZeroMemory(&entry, sizeof(entry));
    entry.Logical = Logical;
    entry.Length = raw->Length;
    entry.Type = raw->Type;
    entry.NumStripes = raw->NumStripes;

    for (i = 0; i < raw->NumStripes; i++) {
        const BTRFS_STRIPE* st = (const BTRFS_STRIPE*)(Data + sizeof(BTRFS_CHUNK_RAW) + i * sizeof(BTRFS_STRIPE));
        if (Vcb->DevId != 0 && st->DevId != Vcb->DevId) {
            return STATUS_NOT_SUPPORTED;
        }
        entry.PhysicalOffsets[i] = st->Offset;
    }

    if (ConsumedBytes != NULL) {
        *ConsumedBytes = needed;
    }
    return BtrfsAddChunkEntry(Vcb, &entry);
}

static NTSTATUS
BtrfsLoadSysChunkArray(
    _Inout_ PBTRFS_VCB Vcb,
    _In_reads_bytes_(ArraySize) const UCHAR* Array,
    _In_    ULONG      ArraySize
    )
{
    ULONG pos = 0;
    while (pos < ArraySize) {
        BTRFS_DISK_KEY key;
        ULONG consumed = 0;
        NTSTATUS st;

        if (pos + sizeof(BTRFS_DISK_KEY) > ArraySize) {
            return STATUS_DISK_CORRUPT_ERROR;
        }
        RtlCopyMemory(&key, Array + pos, sizeof(BTRFS_DISK_KEY));
        pos += sizeof(BTRFS_DISK_KEY);
        if (key.Type != BTRFS_CHUNK_ITEM_KEY) {
            return STATUS_DISK_CORRUPT_ERROR;
        }
        st = BtrfsParseAndAddChunkItem(Vcb, key.Offset, Array + pos, ArraySize - pos, &consumed);
        if (!NT_SUCCESS(st)) {
            return st;
        }
        pos += consumed;
    }
    return STATUS_SUCCESS;
}

static NTSTATUS
BtrfsMapLogical(
    _In_  PBTRFS_VCB Vcb,
    _In_  ULONGLONG  Logical,
    _In_  ULONGLONG  Length,
    _Out_writes_(2) PULONGLONG PhysOffsets,
    _Out_ PULONG     StripeCount
    )
{
    ULONG lo = 0, hi = Vcb->ChunkCount;
    const BTRFS_CHUNK_ENTRY* c;
    ULONGLONG rel;
    ULONG i;

    if (Vcb->ChunkCount == 0 || Length == 0 || Logical + Length < Logical) {
        return STATUS_DISK_CORRUPT_ERROR;
    }

    /* Upper bound search: first entry with Logical > target */
    while (lo < hi) {
        ULONG mid = lo + (hi - lo) / 2;
        if (Vcb->Chunks[mid].Logical <= Logical) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    if (lo == 0) {
        return STATUS_DISK_CORRUPT_ERROR;
    }
    c = &Vcb->Chunks[lo - 1];
    if (Logical < c->Logical || (Logical - c->Logical) + Length > c->Length) {
        return STATUS_DISK_CORRUPT_ERROR;
    }

    rel = Logical - c->Logical;
    for (i = 0; i < c->NumStripes && i < 2; i++) {
        PhysOffsets[i] = c->PhysicalOffsets[i] + rel;
        if (PhysOffsets[i] + Length > Vcb->DiskSize) {
            return STATUS_DISK_CORRUPT_ERROR;
        }
    }
    *StripeCount = c->NumStripes;
    return STATUS_SUCCESS;
}

/* ===================== B-Tree Node LRU Cache ===================== */

static __inline ULONG
NodeHashBucket(ULONGLONG Logical)
{
    ULONGLONG h = Logical >> 12;
    h ^= h >> 17;
    h *= 0xBF58476D1CE4E5B9ULL;
    h ^= h >> 31;
    return (ULONG)(h & (BTRFS_NODE_CACHE_BUCKETS - 1));
}

static NTSTATUS
BtrfsValidateTreeNode(
    _In_ PBTRFS_VCB Vcb,
    _In_ ULONGLONG  ExpectedLogical,
    _In_reads_bytes_(NodeSize) const UCHAR* Raw,
    _In_ ULONG      NodeSize
    )
{
    const BTRFS_HEADER* hdr;
    ULONG calcCsum;
    ULONG storedCsum;

    if (NodeSize < sizeof(BTRFS_HEADER)) {
        return STATUS_DISK_CORRUPT_ERROR;
    }

    calcCsum = BtrfsCrc32cBtrfs(Raw + 0x20, NodeSize - 0x20);
    RtlCopyMemory(&storedCsum, Raw, sizeof(ULONG));
    if (calcCsum != storedCsum) {
        return STATUS_CRC_ERROR;
    }

    hdr = (const BTRFS_HEADER*)Raw;
    if (hdr->Bytenr != ExpectedLogical) {
        return STATUS_DISK_CORRUPT_ERROR;
    }
    if (RtlCompareMemory(hdr->Fsid, Vcb->EffectiveMetadataUuid, 16) != 16) {
        return STATUS_DISK_CORRUPT_ERROR;
    }
    if (hdr->Level > BTRFS_MAX_TREE_DEPTH) {
        return STATUS_DISK_CORRUPT_ERROR;
    }

    if (hdr->Level == 0) {
        ULONGLONG headersEnd = (ULONGLONG)sizeof(BTRFS_HEADER) + (ULONGLONG)hdr->NrItems * sizeof(BTRFS_ITEM);
        if (headersEnd > NodeSize) {
            return STATUS_DISK_CORRUPT_ERROR;
        }
    } else {
        ULONGLONG ptrsEnd = (ULONGLONG)sizeof(BTRFS_HEADER) + (ULONGLONG)hdr->NrItems * sizeof(BTRFS_KEY_PTR);
        if (ptrsEnd > NodeSize) {
            return STATUS_DISK_CORRUPT_ERROR;
        }
    }

    return STATUS_SUCCESS;
}

static VOID
BtrfsUnpinNode(
    _In_ PBTRFS_NODE_CACHE_ENTRY Entry
    )
{
    if (Entry != NULL) {
        InterlockedDecrement(&Entry->RefCount);
    }
}

/*
 * Pin a validated B-tree node into memory.
 * Hot path acquires only a shared lock + InterlockedIncrement -> zero lock contention across readers.
 */
static NTSTATUS
BtrfsPinNode(
    _In_  PBTRFS_VCB               Vcb,
    _In_  ULONGLONG                Logical,
    _Out_ PBTRFS_NODE_CACHE_ENTRY* OutEntry
    )
{
    ULONG bucket = NodeHashBucket(Logical);
    PLIST_ENTRY link;
    PBTRFS_NODE_CACHE_ENTRY found = NULL;
    ULONGLONG phys[2] = { 0, 0 };
    ULONG stripes = 0;
    PUCHAR rawBuf = NULL;
    NTSTATUS status;
    ULONG i;

    *OutEntry = NULL;

    /* Fast path: shared lock lookup */
    BTRFS_ACQUIRE_SHARED(&Vcb->NodeCacheResource);
    for (link = Vcb->NodeHashBuckets[bucket].Flink;
         link != &Vcb->NodeHashBuckets[bucket];
         link = link->Flink) {
        PBTRFS_NODE_CACHE_ENTRY e = CONTAINING_RECORD(link, BTRFS_NODE_CACHE_ENTRY, HashLink);
        if (e->Logical == Logical) {
            InterlockedIncrement(&e->RefCount);
            found = e;
            break;
        }
    }
    BTRFS_RELEASE(&Vcb->NodeCacheResource);

    if (found != NULL) {
        *OutEntry = found;
        return STATUS_SUCCESS;
    }

    /* Cache miss: perform disk I/O without holding NodeCacheResource */
    status = BtrfsMapLogical(Vcb, Logical, Vcb->NodeSize, phys, &stripes);
    if (!NT_SUCCESS(status)) {
        return status;
    }

    rawBuf = (PUCHAR)ExAllocatePool2(POOL_FLAG_NON_PAGED, Vcb->NodeSize, BTRFS_TAG_NODE);
    if (rawBuf == NULL) {
        return STATUS_INSUFFICIENT_RESOURCES;
    }

    status = STATUS_CRC_ERROR;
    for (i = 0; i < stripes; i++) {
        NTSTATUS readSt = BtrfsReadDevice(Vcb->TargetDeviceObject, Vcb->DeviceSectorSize, phys[i], rawBuf, Vcb->NodeSize);
        if (!NT_SUCCESS(readSt)) {
            status = readSt;
            continue;
        }
        status = BtrfsValidateTreeNode(Vcb, Logical, rawBuf, Vcb->NodeSize);
        if (NT_SUCCESS(status)) {
            break;
        }
    }

    if (!NT_SUCCESS(status)) {
        ExFreePoolWithTag(rawBuf, BTRFS_TAG_NODE);
        return status;
    }

    /* Insert under exclusive lock; double-check if another thread raced and inserted it */
    BTRFS_ACQUIRE_EXCLUSIVE(&Vcb->NodeCacheResource);
    for (link = Vcb->NodeHashBuckets[bucket].Flink;
         link != &Vcb->NodeHashBuckets[bucket];
         link = link->Flink) {
        PBTRFS_NODE_CACHE_ENTRY e = CONTAINING_RECORD(link, BTRFS_NODE_CACHE_ENTRY, HashLink);
        if (e->Logical == Logical) {
            InterlockedIncrement(&e->RefCount);
            found = e;
            break;
        }
    }

    if (found != NULL) {
        BTRFS_RELEASE(&Vcb->NodeCacheResource);
        ExFreePoolWithTag(rawBuf, BTRFS_TAG_NODE);
        *OutEntry = found;
        return STATUS_SUCCESS;
    }

    /* Evict oldest unpinned entries if at capacity */
    while (Vcb->NodeCacheCount >= BTRFS_NODE_CACHE_CAPACITY) {
        PBTRFS_NODE_CACHE_ENTRY victim = NULL;
        for (link = Vcb->NodeLruList.Blink; link != &Vcb->NodeLruList; link = link->Blink) {
            PBTRFS_NODE_CACHE_ENTRY cand = CONTAINING_RECORD(link, BTRFS_NODE_CACHE_ENTRY, LruLink);
            if (InterlockedCompareExchange(&cand->RefCount, 0, 0) == 0) {
                victim = cand;
                break;
            }
        }
        if (victim == NULL) {
            break; /* All nodes currently pinned; allow temporary overshoot */
        }
        RemoveEntryList(&victim->HashLink);
        RemoveEntryList(&victim->LruLink);
        Vcb->NodeCacheCount--;
        if (victim->Data != NULL) {
            ExFreePoolWithTag(victim->Data, BTRFS_TAG_NODE);
        }
        ExFreePoolWithTag(victim, BTRFS_TAG_NODE);
    }

    found = (PBTRFS_NODE_CACHE_ENTRY)ExAllocatePool2(
        POOL_FLAG_NON_PAGED,
        sizeof(BTRFS_NODE_CACHE_ENTRY),
        BTRFS_TAG_NODE);
    if (found == NULL) {
        BTRFS_RELEASE(&Vcb->NodeCacheResource);
        ExFreePoolWithTag(rawBuf, BTRFS_TAG_NODE);
        return STATUS_INSUFFICIENT_RESOURCES;
    }

    found->Logical = Logical;
    found->RefCount = 1;
    found->NodeSize = Vcb->NodeSize;
    found->Data = rawBuf;
    InsertHeadList(&Vcb->NodeHashBuckets[bucket], &found->HashLink);
    InsertHeadList(&Vcb->NodeLruList, &found->LruLink);
    Vcb->NodeCacheCount++;

    BTRFS_RELEASE(&Vcb->NodeCacheResource);

    *OutEntry = found;
    return STATUS_SUCCESS;
}

static NTSTATUS
BtrfsExtractLeafItem(
    _In_  const UCHAR*    NodeRaw,
    _In_  ULONG           NodeSize,
    _In_  ULONG           ItemIdx,
    _Out_ BTRFS_DISK_KEY* OutKey,
    _Out_ const UCHAR**   OutPtr,
    _Out_ PULONG          OutLen
    )
{
    const BTRFS_HEADER* hdr = (const BTRFS_HEADER*)NodeRaw;
    const BTRFS_ITEM* items = (const BTRFS_ITEM*)(NodeRaw + sizeof(BTRFS_HEADER));
    ULONGLONG headersEnd;
    ULONGLONG dataStart;
    ULONGLONG dataEnd;

    if (ItemIdx >= hdr->NrItems) {
        return STATUS_DISK_CORRUPT_ERROR;
    }
    headersEnd = (ULONGLONG)sizeof(BTRFS_HEADER) + (ULONGLONG)hdr->NrItems * sizeof(BTRFS_ITEM);
    dataStart = (ULONGLONG)sizeof(BTRFS_HEADER) + (ULONGLONG)items[ItemIdx].Offset;
    dataEnd = dataStart + (ULONGLONG)items[ItemIdx].Size;
    if (dataStart < headersEnd || dataEnd > NodeSize || dataEnd < dataStart) {
        return STATUS_DISK_CORRUPT_ERROR;
    }

    *OutKey = items[ItemIdx].Key;
    *OutPtr = NodeRaw + (ULONG)dataStart;
    *OutLen = items[ItemIdx].Size;
    return STATUS_SUCCESS;
}

/* ===================== B-Tree Operations ===================== */

NTSTATUS
BtrfsTreeSearchExact(
    _In_  PBTRFS_VCB            Vcb,
    _In_  ULONGLONG             RootBytenr,
    _In_  const BTRFS_DISK_KEY* Target,
    _Out_ PUCHAR*               OutData,
    _Out_ PULONG                OutLen
    )
{
    ULONGLONG cur = RootBytenr;
    ULONG depth;

    *OutData = NULL;
    *OutLen = 0;

    for (depth = 0; depth <= BTRFS_MAX_TREE_DEPTH; depth++) {
        PBTRFS_NODE_CACHE_ENTRY node = NULL;
        const BTRFS_HEADER* hdr;
        NTSTATUS st = BtrfsPinNode(Vcb, cur, &node);
        if (!NT_SUCCESS(st)) {
            return st;
        }
        hdr = (const BTRFS_HEADER*)node->Data;

        if (hdr->Level == 0) {
            const BTRFS_ITEM* items = (const BTRFS_ITEM*)(node->Data + sizeof(BTRFS_HEADER));
            ULONG lo = 0, hi = hdr->NrItems;
            while (lo < hi) {
                ULONG mid = lo + (hi - lo) / 2;
                int cmp = CompareDiskKey(&items[mid].Key, Target);
                if (cmp < 0) {
                    lo = mid + 1;
                } else {
                    hi = mid;
                }
            }
            if (lo < hdr->NrItems && CompareDiskKey(&items[lo].Key, Target) == 0) {
                BTRFS_DISK_KEY k;
                const UCHAR* ptr = NULL;
                ULONG len = 0;
                st = BtrfsExtractLeafItem(node->Data, node->NodeSize, lo, &k, &ptr, &len);
                if (NT_SUCCESS(st)) {
                    if (len > 0) {
                        PUCHAR copy = (PUCHAR)ExAllocatePool2(POOL_FLAG_NON_PAGED, len, BTRFS_TAG_BUF);
                        if (copy == NULL) {
                            st = STATUS_INSUFFICIENT_RESOURCES;
                        } else {
                            RtlCopyMemory(copy, ptr, len);
                            *OutData = copy;
                            *OutLen = len;
                        }
                    } else {
                        *OutData = NULL;
                        *OutLen = 0;
                    }
                }
                BtrfsUnpinNode(node);
                return st;
            }
            BtrfsUnpinNode(node);
            return STATUS_NOT_FOUND;
        } else {
            const BTRFS_KEY_PTR* ptrs = (const BTRFS_KEY_PTR*)(node->Data + sizeof(BTRFS_HEADER));
            ULONG lo = 0, hi = hdr->NrItems;
            ULONGLONG nextPtr;
            if (hdr->NrItems == 0) {
                BtrfsUnpinNode(node);
                return STATUS_NOT_FOUND;
            }
            while (lo < hi) {
                ULONG mid = lo + (hi - lo) / 2;
                if (CompareDiskKey(&ptrs[mid].Key, Target) <= 0) {
                    lo = mid + 1;
                } else {
                    hi = mid;
                }
            }
            if (lo == 0) {
                BtrfsUnpinNode(node);
                return STATUS_NOT_FOUND;
            }
            nextPtr = ptrs[lo - 1].BlockPtr;
            BtrfsUnpinNode(node);
            cur = nextPtr;
        }
    }

    return STATUS_DISK_CORRUPT_ERROR;
}

static NTSTATUS
BtrfsTreeSearchLowerRec(
    _In_  PBTRFS_VCB            Vcb,
    _In_  ULONGLONG             Bytenr,
    _In_  const BTRFS_DISK_KEY* Target,
    _In_  ULONG                 Depth,
    _Out_ BTRFS_DISK_KEY*       OutKey,
    _Out_ PUCHAR*               OutData,
    _Out_ PULONG                OutLen
    )
{
    PBTRFS_NODE_CACHE_ENTRY node = NULL;
    const BTRFS_HEADER* hdr;
    NTSTATUS st;

    if (Depth > BTRFS_MAX_TREE_DEPTH) {
        return STATUS_DISK_CORRUPT_ERROR;
    }

    st = BtrfsPinNode(Vcb, Bytenr, &node);
    if (!NT_SUCCESS(st)) {
        return st;
    }
    hdr = (const BTRFS_HEADER*)node->Data;

    if (hdr->Level == 0) {
        const BTRFS_ITEM* items = (const BTRFS_ITEM*)(node->Data + sizeof(BTRFS_HEADER));
        ULONG lo = 0, hi = hdr->NrItems;
        while (lo < hi) {
            ULONG mid = lo + (hi - lo) / 2;
            if (CompareDiskKey(&items[mid].Key, Target) <= 0) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo == 0) {
            BtrfsUnpinNode(node);
            return STATUS_NOT_FOUND;
        }
        {
            const UCHAR* ptr = NULL;
            ULONG len = 0;
            st = BtrfsExtractLeafItem(node->Data, node->NodeSize, lo - 1, OutKey, &ptr, &len);
            if (NT_SUCCESS(st)) {
                if (len > 0) {
                    PUCHAR copy = (PUCHAR)ExAllocatePool2(POOL_FLAG_NON_PAGED, len, BTRFS_TAG_BUF);
                    if (copy == NULL) {
                        st = STATUS_INSUFFICIENT_RESOURCES;
                    } else {
                        RtlCopyMemory(copy, ptr, len);
                        *OutData = copy;
                        *OutLen = len;
                    }
                } else {
                    *OutData = NULL;
                    *OutLen = 0;
                }
            }
        }
        BtrfsUnpinNode(node);
        return st;
    } else {
        const BTRFS_KEY_PTR* ptrs = (const BTRFS_KEY_PTR*)(node->Data + sizeof(BTRFS_HEADER));
        ULONG lo = 0, hi = hdr->NrItems;
        LONG idx;
        if (hdr->NrItems == 0) {
            BtrfsUnpinNode(node);
            return STATUS_NOT_FOUND;
        }
        while (lo < hi) {
            ULONG mid = lo + (hi - lo) / 2;
            if (CompareDiskKey(&ptrs[mid].Key, Target) <= 0) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo == 0) {
            BtrfsUnpinNode(node);
            return STATUS_NOT_FOUND;
        }
        for (idx = (LONG)lo - 1; idx >= 0; idx--) {
            ULONGLONG childPtr = ptrs[idx].BlockPtr;
            st = BtrfsTreeSearchLowerRec(Vcb, childPtr, Target, Depth + 1, OutKey, OutData, OutLen);
            if (st != STATUS_NOT_FOUND) {
                BtrfsUnpinNode(node);
                return st;
            }
        }
        BtrfsUnpinNode(node);
        return STATUS_NOT_FOUND;
    }
}

NTSTATUS
BtrfsTreeSearchLower(
    _In_  PBTRFS_VCB            Vcb,
    _In_  ULONGLONG             RootBytenr,
    _In_  const BTRFS_DISK_KEY* Target,
    _Out_ BTRFS_DISK_KEY*       OutKey,
    _Out_ PUCHAR*               OutData,
    _Out_ PULONG                OutLen
    )
{
    *OutData = NULL;
    *OutLen = 0;
    RtlZeroMemory(OutKey, sizeof(*OutKey));
    return BtrfsTreeSearchLowerRec(Vcb, RootBytenr, Target, 0, OutKey, OutData, OutLen);
}

static NTSTATUS
BtrfsTreeScanRangeRec(
    _In_     PBTRFS_VCB            Vcb,
    _In_     ULONGLONG             Bytenr,
    _In_     const BTRFS_DISK_KEY* MinKey,
    _In_     const BTRFS_DISK_KEY* MaxKey,
    _In_     ULONG                 Depth,
    _In_     BTRFS_SCAN_CALLBACK   Callback,
    _In_opt_ PVOID                 Context,
    _Inout_  PBOOLEAN              StopScan
    )
{
    PBTRFS_NODE_CACHE_ENTRY node = NULL;
    const BTRFS_HEADER* hdr;
    NTSTATUS st;

    if (*StopScan) {
        return STATUS_SUCCESS;
    }
    if (Depth > BTRFS_MAX_TREE_DEPTH) {
        return STATUS_DISK_CORRUPT_ERROR;
    }

    st = BtrfsPinNode(Vcb, Bytenr, &node);
    if (!NT_SUCCESS(st)) {
        return st;
    }
    hdr = (const BTRFS_HEADER*)node->Data;

    if (hdr->Level == 0) {
        const BTRFS_ITEM* items = (const BTRFS_ITEM*)(node->Data + sizeof(BTRFS_HEADER));
        ULONG lo = 0, hi = hdr->NrItems;
        ULONG i;

        /* Binary search first item >= MinKey */
        while (lo < hi) {
            ULONG mid = lo + (hi - lo) / 2;
            if (CompareDiskKey(&items[mid].Key, MinKey) < 0) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }

        for (i = lo; i < hdr->NrItems; i++) {
            BTRFS_DISK_KEY k;
            const UCHAR* ptr = NULL;
            ULONG len = 0;

            if (CompareDiskKey(&items[i].Key, MaxKey) > 0) {
                break;
            }
            st = BtrfsExtractLeafItem(node->Data, node->NodeSize, i, &k, &ptr, &len);
            if (!NT_SUCCESS(st)) {
                BtrfsUnpinNode(node);
                return st;
            }
            st = Callback(&k, ptr, len, Context, StopScan);
            if (!NT_SUCCESS(st) || *StopScan) {
                BtrfsUnpinNode(node);
                return st;
            }
        }
        BtrfsUnpinNode(node);
        return STATUS_SUCCESS;
    } else {
        const BTRFS_KEY_PTR* ptrs = (const BTRFS_KEY_PTR*)(node->Data + sizeof(BTRFS_HEADER));
        ULONG lo = 0, hi = hdr->NrItems;
        ULONG startIdx;
        ULONG i;

        if (hdr->NrItems == 0) {
            BtrfsUnpinNode(node);
            return STATUS_SUCCESS;
        }

        /* First child that may contain MinKey */
        while (lo < hi) {
            ULONG mid = lo + (hi - lo) / 2;
            if (CompareDiskKey(&ptrs[mid].Key, MinKey) <= 0) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        startIdx = (lo > 0) ? (lo - 1) : 0;

        for (i = startIdx; i < hdr->NrItems; i++) {
            if (CompareDiskKey(&ptrs[i].Key, MaxKey) > 0) {
                break;
            }
            st = BtrfsTreeScanRangeRec(
                Vcb, ptrs[i].BlockPtr, MinKey, MaxKey,
                Depth + 1, Callback, Context, StopScan);
            if (!NT_SUCCESS(st) || *StopScan) {
                BtrfsUnpinNode(node);
                return st;
            }
        }
        BtrfsUnpinNode(node);
        return STATUS_SUCCESS;
    }
}

NTSTATUS
BtrfsTreeScanRange(
    _In_     PBTRFS_VCB            Vcb,
    _In_     ULONGLONG             RootBytenr,
    _In_     const BTRFS_DISK_KEY* MinKey,
    _In_     const BTRFS_DISK_KEY* MaxKey,
    _In_     BTRFS_SCAN_CALLBACK   Callback,
    _In_opt_ PVOID                 Context
    )
{
    BOOLEAN stop = FALSE;
    return BtrfsTreeScanRangeRec(Vcb, RootBytenr, MinKey, MaxKey, 0, Callback, Context, &stop);
}

/* ===================== Mount Tree Loading ===================== */

static NTSTATUS
BtrfsChunkTreeScanCb(
    _In_ const BTRFS_DISK_KEY* Key,
    _In_reads_bytes_(DataLen) const UCHAR* Data,
    _In_ ULONG DataLen,
    _In_opt_ PVOID Context,
    _Out_ PBOOLEAN StopScan
    )
{
    PBTRFS_VCB vcb = (PBTRFS_VCB)Context;
    *StopScan = FALSE;
    if (Key->Type != BTRFS_CHUNK_ITEM_KEY) {
        return STATUS_SUCCESS;
    }
    return BtrfsParseAndAddChunkItem(vcb, Key->Offset, Data, DataLen, NULL);
}

static NTSTATUS
BtrfsAddSubvol(
    _Inout_ PBTRFS_VCB Vcb,
    _In_    ULONGLONG  SubvolId,
    _In_    ULONGLONG  RootBytenr,
    _In_    ULONGLONG  RootDirId,
    _In_    UCHAR      RootLevel
    )
{
    ULONG i;
    for (i = 0; i < Vcb->SubvolCount; i++) {
        if (Vcb->Subvols[i].SubvolId == SubvolId) {
            Vcb->Subvols[i].RootBytenr = RootBytenr;
            Vcb->Subvols[i].RootDirId = RootDirId;
            Vcb->Subvols[i].RootLevel = RootLevel;
            return STATUS_SUCCESS;
        }
    }

    if (Vcb->SubvolCount == Vcb->SubvolCapacity) {
        ULONG newCap = (Vcb->SubvolCapacity == 0) ? 8U : (Vcb->SubvolCapacity * 2U);
        PBTRFS_SUBVOL_ENTRY newArr = (PBTRFS_SUBVOL_ENTRY)ExAllocatePool2(
            POOL_FLAG_NON_PAGED,
            (SIZE_T)newCap * sizeof(BTRFS_SUBVOL_ENTRY),
            BTRFS_TAG_VCB);
        if (newArr == NULL) {
            return STATUS_INSUFFICIENT_RESOURCES;
        }
        if (Vcb->Subvols != NULL) {
            RtlCopyMemory(newArr, Vcb->Subvols, (SIZE_T)Vcb->SubvolCount * sizeof(BTRFS_SUBVOL_ENTRY));
            ExFreePoolWithTag(Vcb->Subvols, BTRFS_TAG_VCB);
        }
        Vcb->Subvols = newArr;
        Vcb->SubvolCapacity = newCap;
    }

    Vcb->Subvols[Vcb->SubvolCount].SubvolId = SubvolId;
    Vcb->Subvols[Vcb->SubvolCount].RootBytenr = RootBytenr;
    Vcb->Subvols[Vcb->SubvolCount].RootDirId = RootDirId;
    Vcb->Subvols[Vcb->SubvolCount].RootLevel = RootLevel;
    Vcb->SubvolCount++;
    return STATUS_SUCCESS;
}

static NTSTATUS
BtrfsRootTreeScanCb(
    _In_ const BTRFS_DISK_KEY* Key,
    _In_reads_bytes_(DataLen) const UCHAR* Data,
    _In_ ULONG DataLen,
    _In_opt_ PVOID Context,
    _Out_ PBOOLEAN StopScan
    )
{
    PBTRFS_VCB vcb = (PBTRFS_VCB)Context;
    const BTRFS_ROOT_ITEM_V1* ri;

    *StopScan = FALSE;
    if (Key->Type != BTRFS_ROOT_ITEM_KEY) {
        return STATUS_SUCCESS;
    }
    if (DataLen < sizeof(BTRFS_ROOT_ITEM_V1)) {
        return STATUS_DISK_CORRUPT_ERROR;
    }
    ri = (const BTRFS_ROOT_ITEM_V1*)Data;

    if (Key->ObjectId == BTRFS_CSUM_TREE_OBJECTID) {
        vcb->CsumTreeBytenr = ri->Bytenr;
    } else if (Key->ObjectId == BTRFS_FS_TREE_OBJECTID || Key->ObjectId >= 256ULL) {
        return BtrfsAddSubvol(vcb, Key->ObjectId, ri->Bytenr, ri->RootDirId, ri->Level);
    }
    return STATUS_SUCCESS;
}

NTSTATUS
BtrfsGetSubvolRoot(
    _In_  PBTRFS_VCB Vcb,
    _In_  ULONGLONG  SubvolId,
    _Out_ PULONGLONG RootBytenr,
    _Out_ PULONGLONG RootDirId
    )
{
    ULONG i;
    for (i = 0; i < Vcb->SubvolCount; i++) {
        if (Vcb->Subvols[i].SubvolId == SubvolId) {
            *RootBytenr = Vcb->Subvols[i].RootBytenr;
            *RootDirId = Vcb->Subvols[i].RootDirId;
            return STATUS_SUCCESS;
        }
    }
    return STATUS_OBJECT_NAME_NOT_FOUND;
}

NTSTATUS
BtrfsMountParseVolume(
    _Inout_ PBTRFS_VCB Vcb
    )
{
    BTRFS_SUPER_BLOCK sb;
    NTSTATUS st;
    ULONG i;
    BTRFS_DISK_KEY minKey, maxKey;
    ULONG labelLen;

    /* Initialize Node LRU cache and 4 KiB lookaside list before any tree reads */
    ExInitializeResourceLite(&Vcb->NodeCacheResource);
    InitializeListHead(&Vcb->NodeLruList);
    for (i = 0; i < BTRFS_NODE_CACHE_BUCKETS; i++) {
        InitializeListHead(&Vcb->NodeHashBuckets[i]);
    }
    Vcb->NodeCacheCount = 0;

    ExInitializeNPagedLookasideList(&Vcb->SectorBufLookaside, NULL, NULL, 0, 4096U, BTRFS_TAG_BUF, 0);
    Vcb->LookasideInitialized = TRUE;

    st = BtrfsReadBestSuperblock(Vcb->TargetDeviceObject, Vcb->DeviceSectorSize, Vcb->DiskSize, &sb);
    if (!NT_SUCCESS(st)) {
        return st;
    }

    Vcb->SectorSize = sb.SectorSize;
    Vcb->NodeSize = sb.NodeSize;
    Vcb->TotalBytes = sb.TotalBytes;
    Vcb->BytesUsed = sb.BytesUsed;
    Vcb->DevId = sb.DevItem.DevId;
    Vcb->RootTreeBytenr = sb.Root;
    Vcb->ChunkTreeBytenr = sb.ChunkRoot;
    Vcb->DefaultSubvolId = BTRFS_FS_TREE_OBJECTID;

    RtlCopyMemory(Vcb->Fsid, sb.Fsid, 16);
    if ((sb.IncompatFlags & BTRFS_INCOMPAT_METADATA_UUID) != 0) {
        RtlCopyMemory(Vcb->EffectiveMetadataUuid, sb.MetadataUuid, 16);
    } else {
        RtlCopyMemory(Vcb->EffectiveMetadataUuid, sb.Fsid, 16);
    }
    RtlCopyMemory(&Vcb->SerialNumber, sb.Fsid, sizeof(ULONG));

    /* Decode volume label (NUL-terminated UTF-8 in 256-byte field) */
    labelLen = 0;
    while (labelLen < sizeof(sb.Label) && sb.Label[labelLen] != '\0') {
        labelLen++;
    }
    if (labelLen > 0) {
        st = BtrfsUtf8ToUnicode(sb.Label, labelLen, &Vcb->VolumeLabel, BTRFS_TAG_STR);
        if (!NT_SUCCESS(st)) {
            RtlInitEmptyUnicodeString(&Vcb->VolumeLabel, NULL, 0);
        }
    }

    /* Bootstrap system chunks from superblock */
    st = BtrfsLoadSysChunkArray(Vcb, sb.SysChunkArray, sb.SysChunkArraySize);
    if (!NT_SUCCESS(st)) {
        return st;
    }

    /* Scan full CHUNK_TREE */
    minKey.ObjectId = BTRFS_FIRST_CHUNK_TREE_OBJECTID;
    minKey.Type = BTRFS_CHUNK_ITEM_KEY;
    minKey.Offset = 0;
    maxKey.ObjectId = BTRFS_FIRST_CHUNK_TREE_OBJECTID;
    maxKey.Type = BTRFS_CHUNK_ITEM_KEY;
    maxKey.Offset = MAXULONGLONG;

    st = BtrfsTreeScanRange(Vcb, Vcb->ChunkTreeBytenr, &minKey, &maxKey, BtrfsChunkTreeScanCb, Vcb);
    if (!NT_SUCCESS(st)) {
        return st;
    }

    /* Scan ROOT_TREE for CSUM_TREE and subvolumes (FS_TREE = 5, etc.) */
    minKey.ObjectId = 0;
    minKey.Type = 0;
    minKey.Offset = 0;
    maxKey.ObjectId = MAXULONGLONG;
    maxKey.Type = 0xFF;
    maxKey.Offset = MAXULONGLONG;

    st = BtrfsTreeScanRange(Vcb, Vcb->RootTreeBytenr, &minKey, &maxKey, BtrfsRootTreeScanCb, Vcb);
    if (!NT_SUCCESS(st)) {
        return st;
    }

    /* Check default subvolume override in ROOT_TREE_DIR ("default") */
    {
        BTRFS_DISK_KEY defKey;
        PUCHAR defData = NULL;
        ULONG defLen = 0;
        defKey.ObjectId = sb.RootDirObjectId ? sb.RootDirObjectId : BTRFS_ROOT_TREE_DIR_OBJECTID;
        defKey.Type = BTRFS_DIR_ITEM_KEY;
        defKey.Offset = BtrfsNameHash("default", 7);
        if (NT_SUCCESS(BtrfsTreeSearchExact(Vcb, Vcb->RootTreeBytenr, &defKey, &defData, &defLen))) {
            if (defData != NULL && defLen >= sizeof(BTRFS_DIR_ITEM)) {
                const BTRFS_DIR_ITEM* di = (const BTRFS_DIR_ITEM*)defData;
                if (di->NameLen == 7 &&
                    sizeof(BTRFS_DIR_ITEM) + di->NameLen <= defLen &&
                    RtlCompareMemory(defData + sizeof(BTRFS_DIR_ITEM), "default", 7) == 7 &&
                    di->Location.Type == BTRFS_ROOT_ITEM_KEY) {
                    ULONGLONG dummyRoot, dummyDir;
                    if (NT_SUCCESS(BtrfsGetSubvolRoot(Vcb, di->Location.ObjectId, &dummyRoot, &dummyDir))) {
                        Vcb->DefaultSubvolId = di->Location.ObjectId;
                    }
                }
            }
            if (defData != NULL) {
                ExFreePoolWithTag(defData, BTRFS_TAG_BUF);
            }
        }
    }

    /* Ensure default subvolume exists */
    {
        ULONGLONG rootBytenr = 0, rootDirId = 0;
        st = BtrfsGetSubvolRoot(Vcb, Vcb->DefaultSubvolId, &rootBytenr, &rootDirId);
        if (!NT_SUCCESS(st) || rootBytenr == 0) {
            return STATUS_UNRECOGNIZED_VOLUME;
        }
    }

    return STATUS_SUCCESS;
}

NTSTATUS
BtrfsVerifySuperblockStillMatches(
    _In_ PBTRFS_VCB Vcb
    )
{
    BTRFS_SUPER_BLOCK sb;
    NTSTATUS st = BtrfsReadBestSuperblock(Vcb->TargetDeviceObject, Vcb->DeviceSectorSize, Vcb->DiskSize, &sb);
    if (!NT_SUCCESS(st)) {
        return STATUS_WRONG_VOLUME;
    }
    if (RtlCompareMemory(sb.Fsid, Vcb->Fsid, 16) != 16) {
        return STATUS_WRONG_VOLUME;
    }
    return STATUS_SUCCESS;
}

VOID
BtrfsFreeVolumeEngine(
    _Inout_ PBTRFS_VCB Vcb
    )
{
    while (!IsListEmpty(&Vcb->NodeLruList)) {
        PLIST_ENTRY link = RemoveHeadList(&Vcb->NodeLruList);
        PBTRFS_NODE_CACHE_ENTRY e = CONTAINING_RECORD(link, BTRFS_NODE_CACHE_ENTRY, LruLink);
        RemoveEntryList(&e->HashLink);
        if (e->Data != NULL) {
            ExFreePoolWithTag(e->Data, BTRFS_TAG_NODE);
        }
        ExFreePoolWithTag(e, BTRFS_TAG_NODE);
    }
    Vcb->NodeCacheCount = 0;
    ExDeleteResourceLite(&Vcb->NodeCacheResource);

    if (Vcb->LookasideInitialized) {
        ExDeleteNPagedLookasideList(&Vcb->SectorBufLookaside);
        Vcb->LookasideInitialized = FALSE;
    }

    if (Vcb->Chunks != NULL) {
        ExFreePoolWithTag(Vcb->Chunks, BTRFS_TAG_CHUNK);
        Vcb->Chunks = NULL;
    }
    Vcb->ChunkCount = 0;
    Vcb->ChunkCapacity = 0;

    if (Vcb->Subvols != NULL) {
        ExFreePoolWithTag(Vcb->Subvols, BTRFS_TAG_VCB);
        Vcb->Subvols = NULL;
    }
    Vcb->SubvolCount = 0;
    Vcb->SubvolCapacity = 0;

    if (Vcb->VolumeLabel.Buffer != NULL) {
        ExFreePoolWithTag(Vcb->VolumeLabel.Buffer, BTRFS_TAG_STR);
        RtlInitEmptyUnicodeString(&Vcb->VolumeLabel, NULL, 0);
    }
}

/* ===================== Inode & Directory Operations ===================== */

/*
 * Zero-allocation exact B-tree search: copies item directly into caller buffer
 * from the pinned node leaf without heap allocations.
 */
static NTSTATUS
BtrfsTreeSearchExactInto(
    _In_  PBTRFS_VCB            Vcb,
    _In_  ULONGLONG             RootBytenr,
    _In_  const BTRFS_DISK_KEY* Target,
    _Out_writes_bytes_(BufCap) PUCHAR OutBuf,
    _In_  ULONG                 BufCap,
    _Out_ PULONG                OutLen
    )
{
    ULONGLONG cur = RootBytenr;
    ULONG depth;

    *OutLen = 0;

    for (depth = 0; depth <= BTRFS_MAX_TREE_DEPTH; depth++) {
        PBTRFS_NODE_CACHE_ENTRY node = NULL;
        const BTRFS_HEADER* hdr;
        NTSTATUS st = BtrfsPinNode(Vcb, cur, &node);
        if (!NT_SUCCESS(st)) {
            return st;
        }
        hdr = (const BTRFS_HEADER*)node->Data;

        if (hdr->Level == 0) {
            const BTRFS_ITEM* items = (const BTRFS_ITEM*)(node->Data + sizeof(BTRFS_HEADER));
            ULONG lo = 0, hi = hdr->NrItems;
            while (lo < hi) {
                ULONG mid = lo + (hi - lo) / 2;
                if (CompareDiskKey(&items[mid].Key, Target) < 0) {
                    lo = mid + 1;
                } else {
                    hi = mid;
                }
            }
            if (lo < hdr->NrItems && CompareDiskKey(&items[lo].Key, Target) == 0) {
                BTRFS_DISK_KEY k;
                const UCHAR* ptr = NULL;
                ULONG len = 0;
                st = BtrfsExtractLeafItem(node->Data, node->NodeSize, lo, &k, &ptr, &len);
                if (NT_SUCCESS(st)) {
                    *OutLen = len;
                    if (len <= BufCap) {
                        if (len > 0) {
                            RtlCopyMemory(OutBuf, ptr, len);
                        }
                    } else {
                        st = STATUS_BUFFER_TOO_SMALL;
                    }
                }
                BtrfsUnpinNode(node);
                return st;
            }
            BtrfsUnpinNode(node);
            return STATUS_NOT_FOUND;
        } else {
            const BTRFS_KEY_PTR* ptrs = (const BTRFS_KEY_PTR*)(node->Data + sizeof(BTRFS_HEADER));
            ULONG lo = 0, hi = hdr->NrItems;
            ULONGLONG nextPtr;
            if (hdr->NrItems == 0) {
                BtrfsUnpinNode(node);
                return STATUS_NOT_FOUND;
            }
            while (lo < hi) {
                ULONG mid = lo + (hi - lo) / 2;
                if (CompareDiskKey(&ptrs[mid].Key, Target) <= 0) {
                    lo = mid + 1;
                } else {
                    hi = mid;
                }
            }
            if (lo == 0) {
                BtrfsUnpinNode(node);
                return STATUS_NOT_FOUND;
            }
            nextPtr = ptrs[lo - 1].BlockPtr;
            BtrfsUnpinNode(node);
            cur = nextPtr;
        }
    }

    return STATUS_DISK_CORRUPT_ERROR;
}

NTSTATUS
BtrfsReadInode(
    _In_  PBTRFS_VCB        Vcb,
    _In_  ULONGLONG         SubvolId,
    _In_  ULONGLONG         Ino,
    _Out_ BTRFS_INODE_ITEM* OutInode
    )
{
    ULONGLONG rootBytenr = 0, rootDirId = 0;
    BTRFS_DISK_KEY key;
    ULONG len = 0;
    NTSTATUS st;

    if (Ino == BTRFS_EMPTY_SUBVOL_DIR_OBJECTID) {
        RtlZeroMemory(OutInode, sizeof(*OutInode));
        OutInode->Mode = BTRFS_MODE_DIR | 0555;
        OutInode->NLink = 2;
        return STATUS_SUCCESS;
    }

    st = BtrfsGetSubvolRoot(Vcb, SubvolId, &rootBytenr, &rootDirId);
    if (!NT_SUCCESS(st)) {
        return st;
    }

    key.ObjectId = Ino;
    key.Type = BTRFS_INODE_ITEM_KEY;
    key.Offset = 0;

    st = BtrfsTreeSearchExactInto(Vcb, rootBytenr, &key, (PUCHAR)OutInode, sizeof(BTRFS_INODE_ITEM), &len);
    if (!NT_SUCCESS(st)) {
        return (st == STATUS_NOT_FOUND) ? STATUS_OBJECT_NAME_NOT_FOUND : st;
    }
    if (len < sizeof(BTRFS_INODE_ITEM)) {
        return STATUS_DISK_CORRUPT_ERROR;
    }
    return STATUS_SUCCESS;
}

typedef struct _DIR_CASE_SEARCH_CTX {
    PBTRFS_VCB       Vcb;
    ULONGLONG        CurSubvolId;
    PCUNICODE_STRING TargetName;
    BOOLEAN          Found;
    ULONGLONG        FoundSubvolId;
    ULONGLONG        FoundIno;
    UNICODE_STRING   FoundActualName;
} DIR_CASE_SEARCH_CTX;

static VOID
ResolveDirEntryTarget(
    _In_  PBTRFS_VCB            Vcb,
    _In_  ULONGLONG             CurSubvolId,
    _In_  const BTRFS_DISK_KEY* Loc,
    _Out_ PULONGLONG            OutSubvolId,
    _Out_ PULONGLONG            OutIno
    )
{
    if (Loc->Type == BTRFS_ROOT_ITEM_KEY) {
        ULONGLONG childRoot = 0, childDir = 0;
        if (NT_SUCCESS(BtrfsGetSubvolRoot(Vcb, Loc->ObjectId, &childRoot, &childDir))) {
            *OutSubvolId = Loc->ObjectId;
            *OutIno = childDir;
        } else {
            *OutSubvolId = CurSubvolId;
            *OutIno = BTRFS_EMPTY_SUBVOL_DIR_OBJECTID;
        }
    } else {
        *OutSubvolId = CurSubvolId;
        *OutIno = Loc->ObjectId;
    }
}

static NTSTATUS
BtrfsDirCaseScanCb(
    _In_ const BTRFS_DISK_KEY* Key,
    _In_reads_bytes_(DataLen) const UCHAR* Data,
    _In_ ULONG DataLen,
    _In_opt_ PVOID Context,
    _Out_ PBOOLEAN StopScan
    )
{
    DIR_CASE_SEARCH_CTX* ctx = (DIR_CASE_SEARCH_CTX*)Context;
    ULONG pos = 0;

    UNREFERENCED_PARAMETER(Key);
    *StopScan = FALSE;

    while (pos + sizeof(BTRFS_DIR_ITEM) <= DataLen) {
        const BTRFS_DIR_ITEM* di = (const BTRFS_DIR_ITEM*)(Data + pos);
        ULONG entryEnd = pos + sizeof(BTRFS_DIR_ITEM) + di->NameLen + di->DataLen;
        UNICODE_STRING uName;
        NTSTATUS st;

        if (entryEnd > DataLen) {
            break;
        }
        RtlInitEmptyUnicodeString(&uName, NULL, 0);
        st = BtrfsUtf8ToUnicode((const CHAR*)(Data + pos + sizeof(BTRFS_DIR_ITEM)), di->NameLen, &uName, BTRFS_TAG_STR);
        if (NT_SUCCESS(st)) {
            if (RtlEqualUnicodeString(&uName, ctx->TargetName, TRUE)) {
                ResolveDirEntryTarget(ctx->Vcb, ctx->CurSubvolId, &di->Location, &ctx->FoundSubvolId, &ctx->FoundIno);
                ctx->Found = TRUE;
                ctx->FoundActualName = uName;
                *StopScan = TRUE;
                return STATUS_SUCCESS;
            }
            if (uName.Buffer != NULL) {
                ExFreePoolWithTag(uName.Buffer, BTRFS_TAG_STR);
            }
        }
        pos = entryEnd;
    }
    return STATUS_SUCCESS;
}

NTSTATUS
BtrfsLookupComponentInDir(
    _In_  PBTRFS_VCB       Vcb,
    _In_  ULONGLONG        SubvolId,
    _In_  ULONGLONG        DirIno,
    _In_  PCUNICODE_STRING Name,
    _Out_ PULONGLONG       OutSubvolId,
    _Out_ PULONGLONG       OutIno,
    _Out_opt_ PUNICODE_STRING OutActualName
    )
{
    ULONGLONG rootBytenr = 0, rootDirId = 0;
    BTRFS_DISK_KEY key;
    NTSTATUS st;

    if (OutActualName != NULL) {
        RtlInitEmptyUnicodeString(OutActualName, NULL, 0);
    }
    if (DirIno == BTRFS_EMPTY_SUBVOL_DIR_OBJECTID) {
        return STATUS_OBJECT_NAME_NOT_FOUND;
    }

    st = BtrfsGetSubvolRoot(Vcb, SubvolId, &rootBytenr, &rootDirId);
    if (!NT_SUCCESS(st)) {
        return st;
    }

    /* Fast path: zero-allocation exact UTF-8 match via DIR_ITEM hash */
    {
        CHAR stackUtf8[256];
        PCHAR utf8Name = NULL;
        ULONG utf8Len = 0;
        BOOLEAN heapUtf8 = FALSE;

        st = RtlUnicodeToUTF8N(stackUtf8, sizeof(stackUtf8) - 1, &utf8Len, Name->Buffer, Name->Length);
        if (NT_SUCCESS(st) || st == STATUS_SOME_NOT_MAPPED) {
            utf8Name = stackUtf8;
            stackUtf8[utf8Len] = '\0';
        } else {
            st = BtrfsUnicodeToUtf8(Name, &utf8Name, &utf8Len, BTRFS_TAG_STR);
            if (NT_SUCCESS(st)) {
                heapUtf8 = TRUE;
            }
        }

        if (utf8Name != NULL) {
            UCHAR stackDirBuf[384];
            PUCHAR data = NULL;
            ULONG len = 0;
            BOOLEAN heapData = FALSE;

            key.ObjectId = DirIno;
            key.Type = BTRFS_DIR_ITEM_KEY;
            key.Offset = BtrfsNameHash(utf8Name, utf8Len);

            st = BtrfsTreeSearchExactInto(Vcb, rootBytenr, &key, stackDirBuf, sizeof(stackDirBuf), &len);
            if (NT_SUCCESS(st)) {
                data = stackDirBuf;
            } else if (st == STATUS_BUFFER_TOO_SMALL) {
                if (NT_SUCCESS(BtrfsTreeSearchExact(Vcb, rootBytenr, &key, &data, &len)) && data != NULL) {
                    heapData = TRUE;
                }
            }

            if (data != NULL) {
                ULONG pos = 0;
                while (pos + sizeof(BTRFS_DIR_ITEM) <= len) {
                    const BTRFS_DIR_ITEM* di = (const BTRFS_DIR_ITEM*)(data + pos);
                    ULONG end = pos + sizeof(BTRFS_DIR_ITEM) + di->NameLen + di->DataLen;
                    if (end > len) {
                        break;
                    }
                    if (di->NameLen == utf8Len &&
                        RtlCompareMemory(data + pos + sizeof(BTRFS_DIR_ITEM), utf8Name, utf8Len) == utf8Len) {
                        ResolveDirEntryTarget(Vcb, SubvolId, &di->Location, OutSubvolId, OutIno);
                        if (OutActualName != NULL) {
                            BtrfsUtf8ToUnicode(utf8Name, utf8Len, OutActualName, BTRFS_TAG_STR);
                        }
                        if (heapData) ExFreePoolWithTag(data, BTRFS_TAG_BUF);
                        if (heapUtf8) ExFreePoolWithTag(utf8Name, BTRFS_TAG_STR);
                        return STATUS_SUCCESS;
                    }
                    pos = end;
                }
                if (heapData) ExFreePoolWithTag(data, BTRFS_TAG_BUF);
            }
            if (heapUtf8) ExFreePoolWithTag(utf8Name, BTRFS_TAG_STR);
        }
    }

    /* Slow path: Windows case-insensitive scan over DIR_INDEX */
    {
        DIR_CASE_SEARCH_CTX ctx;
        BTRFS_DISK_KEY minKey, maxKey;

        RtlZeroMemory(&ctx, sizeof(ctx));
        ctx.Vcb = Vcb;
        ctx.CurSubvolId = SubvolId;
        ctx.TargetName = Name;

        minKey.ObjectId = DirIno;
        minKey.Type = BTRFS_DIR_INDEX_KEY;
        minKey.Offset = 0;
        maxKey.ObjectId = DirIno;
        maxKey.Type = BTRFS_DIR_INDEX_KEY;
        maxKey.Offset = MAXULONGLONG;

        st = BtrfsTreeScanRange(Vcb, rootBytenr, &minKey, &maxKey, BtrfsDirCaseScanCb, &ctx);
        if (!NT_SUCCESS(st)) {
            if (ctx.FoundActualName.Buffer != NULL) {
                ExFreePoolWithTag(ctx.FoundActualName.Buffer, BTRFS_TAG_STR);
            }
            return st;
        }
        if (ctx.Found) {
            *OutSubvolId = ctx.FoundSubvolId;
            *OutIno = ctx.FoundIno;
            if (OutActualName != NULL) {
                *OutActualName = ctx.FoundActualName;
            } else if (ctx.FoundActualName.Buffer != NULL) {
                ExFreePoolWithTag(ctx.FoundActualName.Buffer, BTRFS_TAG_STR);
            }
            return STATUS_SUCCESS;
        }
    }

    return STATUS_OBJECT_NAME_NOT_FOUND;
}

typedef struct _DIR_ENUM_COLLECT_CTX {
    PBTRFS_VCB           Vcb;
    ULONGLONG            CurSubvolId;
    PBTRFS_DIR_ENUM_ITEM Items;
    ULONG                Count;
    ULONG                Capacity;
} DIR_ENUM_COLLECT_CTX;

static NTSTATUS
BtrfsAppendDirEnumItem(
    _Inout_ DIR_ENUM_COLLECT_CTX* Ctx,
    _In_    ULONGLONG             DirIndex,
    _In_    const BTRFS_DISK_KEY* Loc,
    _In_    const CHAR*           NameUtf8,
    _In_    ULONG                 NameLen
    )
{
    ULONGLONG targetSubvol = 0, targetIno = 0;
    BTRFS_INODE_ITEM inode;
    UNICODE_STRING uName;
    PBTRFS_DIR_ENUM_ITEM item;
    NTSTATUS st;

    ResolveDirEntryTarget(Ctx->Vcb, Ctx->CurSubvolId, Loc, &targetSubvol, &targetIno);

    st = BtrfsReadInode(Ctx->Vcb, targetSubvol, targetIno, &inode);
    if (!NT_SUCCESS(st)) {
        RtlZeroMemory(&inode, sizeof(inode));
    }

    RtlInitEmptyUnicodeString(&uName, NULL, 0);
    st = BtrfsUtf8ToUnicode(NameUtf8, NameLen, &uName, BTRFS_TAG_DIR);
    if (!NT_SUCCESS(st)) {
        return st;
    }

    if (Ctx->Count == Ctx->Capacity) {
        ULONG newCap = (Ctx->Capacity == 0) ? 32U : (Ctx->Capacity * 2U);
        PBTRFS_DIR_ENUM_ITEM newArr = (PBTRFS_DIR_ENUM_ITEM)ExAllocatePool2(
            POOL_FLAG_NON_PAGED,
            (SIZE_T)newCap * sizeof(BTRFS_DIR_ENUM_ITEM),
            BTRFS_TAG_DIR);
        if (newArr == NULL) {
            if (uName.Buffer != NULL) ExFreePoolWithTag(uName.Buffer, BTRFS_TAG_DIR);
            return STATUS_INSUFFICIENT_RESOURCES;
        }
        if (Ctx->Items != NULL) {
            RtlCopyMemory(newArr, Ctx->Items, (SIZE_T)Ctx->Count * sizeof(BTRFS_DIR_ENUM_ITEM));
            ExFreePoolWithTag(Ctx->Items, BTRFS_TAG_DIR);
        }
        Ctx->Items = newArr;
        Ctx->Capacity = newCap;
    }

    item = &Ctx->Items[Ctx->Count++];
    item->Ino = targetIno;
    item->SubvolId = targetSubvol;
    item->DirIndex = DirIndex;
    item->Size = ((inode.Mode & BTRFS_MODE_TYPE_MASK) == BTRFS_MODE_DIR) ? 0ULL : inode.Size;
    item->NBytes = inode.NBytes;
    item->FileAttributes = BtrfsModeToWinAttributes(inode.Mode);
    item->CreationTime = BtrfsTimespecToFileTime(inode.OTime.Sec ? &inode.OTime : &inode.CTime);
    item->LastAccessTime = BtrfsTimespecToFileTime(&inode.ATime);
    item->LastWriteTime = BtrfsTimespecToFileTime(&inode.MTime);
    item->ChangeTime = BtrfsTimespecToFileTime(&inode.CTime);
    item->Name = uName;
    return STATUS_SUCCESS;
}

static NTSTATUS
BtrfsDirEnumScanCb(
    _In_ const BTRFS_DISK_KEY* Key,
    _In_reads_bytes_(DataLen) const UCHAR* Data,
    _In_ ULONG DataLen,
    _In_opt_ PVOID Context,
    _Out_ PBOOLEAN StopScan
    )
{
    DIR_ENUM_COLLECT_CTX* ctx = (DIR_ENUM_COLLECT_CTX*)Context;
    ULONG pos = 0;

    *StopScan = FALSE;
    while (pos + sizeof(BTRFS_DIR_ITEM) <= DataLen) {
        const BTRFS_DIR_ITEM* di = (const BTRFS_DIR_ITEM*)(Data + pos);
        ULONG end = pos + sizeof(BTRFS_DIR_ITEM) + di->NameLen + di->DataLen;
        NTSTATUS st;
        if (end > DataLen) {
            break;
        }
        st = BtrfsAppendDirEnumItem(
            ctx, Key->Offset, &di->Location,
            (const CHAR*)(Data + pos + sizeof(BTRFS_DIR_ITEM)), di->NameLen);
        if (!NT_SUCCESS(st)) {
            return st;
        }
        pos = end;
    }
    return STATUS_SUCCESS;
}

NTSTATUS
BtrfsEnumerateDirectory(
    _In_  PBTRFS_VCB            Vcb,
    _In_  PBTRFS_FCB            DirFcb,
    _In_opt_ PCUNICODE_STRING   ExactNameOpt,
    _Out_ PBTRFS_DIR_ENUM_ITEM* OutItems,
    _Out_ PULONG                OutCount
    )
{
    ULONGLONG rootBytenr = 0, rootDirId = 0;
    DIR_ENUM_COLLECT_CTX ctx;
    NTSTATUS st;

    *OutItems = NULL;
    *OutCount = 0;

    if (DirFcb->Ino == BTRFS_EMPTY_SUBVOL_DIR_OBJECTID) {
        return STATUS_SUCCESS;
    }

    /* Single exact entry optimization when search pattern has no wildcards */
    if (ExactNameOpt != NULL && ExactNameOpt->Length > 0) {
        ULONGLONG childSubvol = 0, childIno = 0;
        UNICODE_STRING actualName;
        BTRFS_INODE_ITEM inode;
        PBTRFS_DIR_ENUM_ITEM single;

        RtlInitEmptyUnicodeString(&actualName, NULL, 0);
        st = BtrfsLookupComponentInDir(Vcb, DirFcb->SubvolId, DirFcb->Ino, ExactNameOpt, &childSubvol, &childIno, &actualName);
        if (st == STATUS_OBJECT_NAME_NOT_FOUND) {
            return STATUS_SUCCESS;
        }
        if (!NT_SUCCESS(st)) {
            return st;
        }
        st = BtrfsReadInode(Vcb, childSubvol, childIno, &inode);
        if (!NT_SUCCESS(st)) {
            if (actualName.Buffer != NULL) ExFreePoolWithTag(actualName.Buffer, BTRFS_TAG_STR);
            return st;
        }

        single = (PBTRFS_DIR_ENUM_ITEM)ExAllocatePool2(POOL_FLAG_NON_PAGED, sizeof(BTRFS_DIR_ENUM_ITEM), BTRFS_TAG_DIR);
        if (single == NULL) {
            if (actualName.Buffer != NULL) ExFreePoolWithTag(actualName.Buffer, BTRFS_TAG_STR);
            return STATUS_INSUFFICIENT_RESOURCES;
        }
        single->Ino = childIno;
        single->SubvolId = childSubvol;
        single->DirIndex = 2;
        single->Size = ((inode.Mode & BTRFS_MODE_TYPE_MASK) == BTRFS_MODE_DIR) ? 0ULL : inode.Size;
        single->NBytes = inode.NBytes;
        single->FileAttributes = BtrfsModeToWinAttributes(inode.Mode);
        single->CreationTime = BtrfsTimespecToFileTime(inode.OTime.Sec ? &inode.OTime : &inode.CTime);
        single->LastAccessTime = BtrfsTimespecToFileTime(&inode.ATime);
        single->LastWriteTime = BtrfsTimespecToFileTime(&inode.MTime);
        single->ChangeTime = BtrfsTimespecToFileTime(&inode.CTime);
        /* Re-copy name under BTRFS_TAG_DIR for consistent free tag */
        if (actualName.Length > 0 && actualName.Buffer != NULL) {
            PWCHAR copy = (PWCHAR)ExAllocatePool2(POOL_FLAG_NON_PAGED, actualName.Length + sizeof(WCHAR), BTRFS_TAG_DIR);
            if (copy == NULL) {
                ExFreePoolWithTag(actualName.Buffer, BTRFS_TAG_STR);
                ExFreePoolWithTag(single, BTRFS_TAG_DIR);
                return STATUS_INSUFFICIENT_RESOURCES;
            }
            RtlCopyMemory(copy, actualName.Buffer, actualName.Length);
            copy[actualName.Length / sizeof(WCHAR)] = L'\0';
            single->Name.Buffer = copy;
            single->Name.Length = actualName.Length;
            single->Name.MaximumLength = actualName.Length + sizeof(WCHAR);
            ExFreePoolWithTag(actualName.Buffer, BTRFS_TAG_STR);
        }
        *OutItems = single;
        *OutCount = 1;
        return STATUS_SUCCESS;
    }

    st = BtrfsGetSubvolRoot(Vcb, DirFcb->SubvolId, &rootBytenr, &rootDirId);
    if (!NT_SUCCESS(st)) {
        return st;
    }

    RtlZeroMemory(&ctx, sizeof(ctx));
    ctx.Vcb = Vcb;
    ctx.CurSubvolId = DirFcb->SubvolId;

    {
        BTRFS_DISK_KEY minKey, maxKey;
        minKey.ObjectId = DirFcb->Ino;
        minKey.Type = BTRFS_DIR_INDEX_KEY;
        minKey.Offset = 0;
        maxKey.ObjectId = DirFcb->Ino;
        maxKey.Type = BTRFS_DIR_INDEX_KEY;
        maxKey.Offset = MAXULONGLONG;

        st = BtrfsTreeScanRange(Vcb, rootBytenr, &minKey, &maxKey, BtrfsDirEnumScanCb, &ctx);
        if (!NT_SUCCESS(st)) {
            ULONG i;
            for (i = 0; i < ctx.Count; i++) {
                if (ctx.Items[i].Name.Buffer != NULL) {
                    ExFreePoolWithTag(ctx.Items[i].Name.Buffer, BTRFS_TAG_DIR);
                }
            }
            if (ctx.Items != NULL) {
                ExFreePoolWithTag(ctx.Items, BTRFS_TAG_DIR);
            }
            return st;
        }
    }

    *OutItems = ctx.Items;
    *OutCount = ctx.Count;
    return STATUS_SUCCESS;
}

/* ===================== File Extent Loading & Verified Reads ===================== */

typedef struct _EXTENT_COLLECT_CTX {
    PBTRFS_CACHED_EXTENT Items;
    ULONG                Count;
    ULONG                Capacity;
} EXTENT_COLLECT_CTX;

static NTSTATUS
BtrfsExtentScanCb(
    _In_ const BTRFS_DISK_KEY* Key,
    _In_reads_bytes_(DataLen) const UCHAR* Data,
    _In_ ULONG DataLen,
    _In_opt_ PVOID Context,
    _Out_ PBOOLEAN StopScan
    )
{
    EXTENT_COLLECT_CTX* ctx = (EXTENT_COLLECT_CTX*)Context;
    const BTRFS_FILE_EXTENT_HEAD* head;
    PBTRFS_CACHED_EXTENT ext;

    *StopScan = FALSE;
    if (DataLen < sizeof(BTRFS_FILE_EXTENT_HEAD)) {
        return STATUS_DISK_CORRUPT_ERROR;
    }
    head = (const BTRFS_FILE_EXTENT_HEAD*)Data;

    if (ctx->Count == ctx->Capacity) {
        ULONG newCap = (ctx->Capacity == 0) ? 8U : (ctx->Capacity * 2U);
        PBTRFS_CACHED_EXTENT newArr = (PBTRFS_CACHED_EXTENT)ExAllocatePool2(
            POOL_FLAG_NON_PAGED,
            (SIZE_T)newCap * sizeof(BTRFS_CACHED_EXTENT),
            BTRFS_TAG_EXTENT);
        if (newArr == NULL) {
            return STATUS_INSUFFICIENT_RESOURCES;
        }
        if (ctx->Items != NULL) {
            RtlCopyMemory(newArr, ctx->Items, (SIZE_T)ctx->Count * sizeof(BTRFS_CACHED_EXTENT));
            ExFreePoolWithTag(ctx->Items, BTRFS_TAG_EXTENT);
        }
        ctx->Items = newArr;
        ctx->Capacity = newCap;
    }

    ext = &ctx->Items[ctx->Count];
    RtlZeroMemory(ext, sizeof(*ext));
    ext->FileOffset = Key->Offset;
    ext->RamBytes = head->RamBytes;
    ext->Type = head->Type;
    ext->Compression = head->Compression;

    if (head->Type == BTRFS_FILE_EXTENT_INLINE) {
        ULONG inlineLen = DataLen - sizeof(BTRFS_FILE_EXTENT_HEAD);
        ext->NumBytes = head->RamBytes;
        ext->InlineDataLen = inlineLen;
        if (inlineLen > 0) {
            ext->InlineData = (PUCHAR)ExAllocatePool2(POOL_FLAG_NON_PAGED, inlineLen, BTRFS_TAG_EXTENT);
            if (ext->InlineData == NULL) {
                return STATUS_INSUFFICIENT_RESOURCES;
            }
            RtlCopyMemory(ext->InlineData, Data + sizeof(BTRFS_FILE_EXTENT_HEAD), inlineLen);
        }
    } else if (head->Type == BTRFS_FILE_EXTENT_REG || head->Type == BTRFS_FILE_EXTENT_PREALLOC) {
        const BTRFS_FILE_EXTENT_REG_ITEM* reg;
        if (DataLen < sizeof(BTRFS_FILE_EXTENT_REG_ITEM)) {
            return STATUS_DISK_CORRUPT_ERROR;
        }
        reg = (const BTRFS_FILE_EXTENT_REG_ITEM*)Data;
        ext->DiskBytenr = reg->DiskBytenr;
        ext->DiskNumBytes = reg->DiskNumBytes;
        ext->ExtentOffset = reg->Offset;
        ext->NumBytes = reg->NumBytes;
    } else {
        return STATUS_DISK_CORRUPT_ERROR;
    }

    ctx->Count++;
    return STATUS_SUCCESS;
}

NTSTATUS
BtrfsLoadFileExtents(
    _In_    PBTRFS_VCB Vcb,
    _Inout_ PBTRFS_FCB Fcb
    )
{
    ULONGLONG rootBytenr = 0, rootDirId = 0;
    EXTENT_COLLECT_CTX ctx;
    BTRFS_DISK_KEY minKey, maxKey;
    NTSTATUS st;

    if (Fcb->ExtentsLoaded) {
        return STATUS_SUCCESS;
    }

    BTRFS_ACQUIRE_EXCLUSIVE(&Fcb->ExtentLock);
    if (Fcb->ExtentsLoaded) {
        BTRFS_RELEASE(&Fcb->ExtentLock);
        return STATUS_SUCCESS;
    }

    st = BtrfsGetSubvolRoot(Vcb, Fcb->SubvolId, &rootBytenr, &rootDirId);
    if (!NT_SUCCESS(st)) {
        BTRFS_RELEASE(&Fcb->ExtentLock);
        return st;
    }

    RtlZeroMemory(&ctx, sizeof(ctx));
    minKey.ObjectId = Fcb->Ino;
    minKey.Type = BTRFS_EXTENT_DATA_KEY;
    minKey.Offset = 0;
    maxKey.ObjectId = Fcb->Ino;
    maxKey.Type = BTRFS_EXTENT_DATA_KEY;
    maxKey.Offset = MAXULONGLONG;

    st = BtrfsTreeScanRange(Vcb, rootBytenr, &minKey, &maxKey, BtrfsExtentScanCb, &ctx);
    if (!NT_SUCCESS(st)) {
        ULONG i;
        for (i = 0; i < ctx.Count; i++) {
            if (ctx.Items[i].InlineData != NULL) {
                ExFreePoolWithTag(ctx.Items[i].InlineData, BTRFS_TAG_EXTENT);
            }
        }
        if (ctx.Items != NULL) {
            ExFreePoolWithTag(ctx.Items, BTRFS_TAG_EXTENT);
        }
        BTRFS_RELEASE(&Fcb->ExtentLock);
        return st;
    }

    Fcb->Extents = ctx.Items;
    Fcb->ExtentCount = ctx.Count;
    Fcb->ExtentsLoaded = TRUE;
    BTRFS_RELEASE(&Fcb->ExtentLock);
    return STATUS_SUCCESS;
}

/* Batch CSUM_TREE lookup for [LogicalStart, LogicalStart + NumSectors * SectorSize) */
typedef struct _CSUM_FILL_CTX {
    ULONGLONG LogicalStart;
    ULONGLONG EndAddr;
    ULONG     SectorSize;
    ULONG     NumSectors;
    PULONG    OutCsums;
    PBOOLEAN  Filled;
} CSUM_FILL_CTX;

static VOID
BtrfsFillCsumsFromItem(
    _Inout_ CSUM_FILL_CTX*        Ctx,
    _In_    const BTRFS_DISK_KEY* Key,
    _In_reads_bytes_(DataLen) const UCHAR* Data,
    _In_    ULONG                 DataLen
    )
{
    ULONGLONG itemStart;
    ULONGLONG itemSectors;
    ULONGLONG itemEnd;
    ULONGLONG ovStart;
    ULONGLONG ovEnd;
    ULONGLONG addr;

    if (Key->ObjectId != BTRFS_EXTENT_CSUM_OBJECTID || Key->Type != BTRFS_EXTENT_CSUM_KEY) {
        return;
    }
    itemStart = Key->Offset;
    itemSectors = DataLen / sizeof(ULONG);
    itemEnd = itemStart + itemSectors * Ctx->SectorSize;
    if (itemEnd <= Ctx->LogicalStart || itemStart >= Ctx->EndAddr) {
        return;
    }

    ovStart = (itemStart > Ctx->LogicalStart) ? itemStart : Ctx->LogicalStart;
    ovEnd = (itemEnd < Ctx->EndAddr) ? itemEnd : Ctx->EndAddr;

    for (addr = ovStart; addr < ovEnd; addr += Ctx->SectorSize) {
        ULONG srcIdx = (ULONG)((addr - itemStart) / Ctx->SectorSize);
        ULONG dstIdx = (ULONG)((addr - Ctx->LogicalStart) / Ctx->SectorSize);
        if (dstIdx < Ctx->NumSectors) {
            RtlCopyMemory(&Ctx->OutCsums[dstIdx], Data + (SIZE_T)srcIdx * sizeof(ULONG), sizeof(ULONG));
            Ctx->Filled[dstIdx] = TRUE;
        }
    }
}

static NTSTATUS
BtrfsCsumScanCb(
    _In_ const BTRFS_DISK_KEY* Key,
    _In_reads_bytes_(DataLen) const UCHAR* Data,
    _In_ ULONG DataLen,
    _In_opt_ PVOID Context,
    _Out_ PBOOLEAN StopScan
    )
{
    *StopScan = FALSE;
    BtrfsFillCsumsFromItem((CSUM_FILL_CTX*)Context, Key, Data, DataLen);
    return STATUS_SUCCESS;
}

static NTSTATUS
BtrfsReadLogicalVerified(
    _In_ PBTRFS_VCB Vcb,
    _In_ ULONGLONG  AlignedLogical,
    _Out_writes_bytes_(AlignedLen) PUCHAR OutBuf,
    _In_ ULONG      AlignedLen,
    _In_ BOOLEAN    VerifyCsum
    )
{
    ULONGLONG phys[2] = { 0, 0 };
    ULONG stripes = 0;
    ULONG sectorSize = Vcb->SectorSize;
    ULONG numSectors = AlignedLen / sectorSize;
    ULONG stackCsums[64];
    BOOLEAN stackFilled[64];
    PULONG expectedCsums = NULL;
    PBOOLEAN filled = NULL;
    BOOLEAN heapCsums = FALSE;
    NTSTATUS st;
    ULONG i;

    st = BtrfsMapLogical(Vcb, AlignedLogical, AlignedLen, phys, &stripes);
    if (!NT_SUCCESS(st)) {
        return st;
    }

    if (VerifyCsum && Vcb->CsumTreeBytenr != 0 && numSectors > 0) {
        CSUM_FILL_CTX ctx;
        BTRFS_DISK_KEY target, prevKey;
        PUCHAR prevData = NULL;
        ULONG prevLen = 0;

        if (numSectors <= ARRAYSIZE(stackCsums)) {
            expectedCsums = stackCsums;
            filled = stackFilled;
            RtlZeroMemory(stackFilled, numSectors * sizeof(BOOLEAN));
        } else {
            expectedCsums = (PULONG)ExAllocatePool2(POOL_FLAG_NON_PAGED | POOL_FLAG_UNINITIALIZED, (SIZE_T)numSectors * sizeof(ULONG), BTRFS_TAG_BUF);
            filled = (PBOOLEAN)ExAllocatePool2(POOL_FLAG_NON_PAGED, (SIZE_T)numSectors * sizeof(BOOLEAN), BTRFS_TAG_BUF);
            heapCsums = TRUE;
            if (expectedCsums == NULL || filled == NULL) {
                if (expectedCsums != NULL) ExFreePoolWithTag(expectedCsums, BTRFS_TAG_BUF);
                if (filled != NULL) ExFreePoolWithTag(filled, BTRFS_TAG_BUF);
                return STATUS_INSUFFICIENT_RESOURCES;
            }
        }

        ctx.LogicalStart = AlignedLogical;
        ctx.EndAddr = AlignedLogical + AlignedLen;
        ctx.SectorSize = sectorSize;
        ctx.NumSectors = numSectors;
        ctx.OutCsums = expectedCsums;
        ctx.Filled = filled;

        target.ObjectId = BTRFS_EXTENT_CSUM_OBJECTID;
        target.Type = BTRFS_EXTENT_CSUM_KEY;
        target.Offset = AlignedLogical;

        st = BtrfsTreeSearchLower(Vcb, Vcb->CsumTreeBytenr, &target, &prevKey, &prevData, &prevLen);
        if (NT_SUCCESS(st)) {
            if (prevData != NULL) {
                BtrfsFillCsumsFromItem(&ctx, &prevKey, prevData, prevLen);
                ExFreePoolWithTag(prevData, BTRFS_TAG_BUF);
            }
        } else if (st != STATUS_NOT_FOUND) {
            if (heapCsums) {
                ExFreePoolWithTag(expectedCsums, BTRFS_TAG_BUF);
                ExFreePoolWithTag(filled, BTRFS_TAG_BUF);
            }
            return st;
        }

        if (AlignedLen > sectorSize) {
            BTRFS_DISK_KEY minKey, maxKey;
            minKey.ObjectId = BTRFS_EXTENT_CSUM_OBJECTID;
            minKey.Type = BTRFS_EXTENT_CSUM_KEY;
            minKey.Offset = AlignedLogical + 1ULL;
            maxKey.ObjectId = BTRFS_EXTENT_CSUM_OBJECTID;
            maxKey.Type = BTRFS_EXTENT_CSUM_KEY;
            maxKey.Offset = AlignedLogical + AlignedLen - 1ULL;

            st = BtrfsTreeScanRange(Vcb, Vcb->CsumTreeBytenr, &minKey, &maxKey, BtrfsCsumScanCb, &ctx);
            if (!NT_SUCCESS(st)) {
                if (heapCsums) {
                    ExFreePoolWithTag(expectedCsums, BTRFS_TAG_BUF);
                    ExFreePoolWithTag(filled, BTRFS_TAG_BUF);
                }
                return st;
            }
        }

        for (i = 0; i < numSectors; i++) {
            if (!filled[i]) {
                if (heapCsums) {
                    ExFreePoolWithTag(expectedCsums, BTRFS_TAG_BUF);
                    ExFreePoolWithTag(filled, BTRFS_TAG_BUF);
                }
                return STATUS_CRC_ERROR;
            }
        }
    }

    st = STATUS_CRC_ERROR;
    for (i = 0; i < stripes; i++) {
        NTSTATUS readSt = BtrfsReadDeviceEx(
            Vcb->TargetDeviceObject,
            Vcb->DeviceSectorSize,
            Vcb->LookasideInitialized ? &Vcb->SectorBufLookaside : NULL,
            phys[i], OutBuf, AlignedLen);
        if (!NT_SUCCESS(readSt)) {
            st = readSt;
            continue;
        }
        if (expectedCsums != NULL) {
            ULONG s;
            BOOLEAN ok = TRUE;
            for (s = 0; s < numSectors; s++) {
                ULONG got = BtrfsCrc32cBtrfs(OutBuf + (SIZE_T)s * sectorSize, sectorSize);
                if (got != expectedCsums[s]) {
                    ok = FALSE;
                    break;
                }
            }
            if (!ok) {
                st = STATUS_CRC_ERROR;
                continue;
            }
        }
        st = STATUS_SUCCESS;
        break;
    }

    if (heapCsums) {
        if (expectedCsums != NULL) ExFreePoolWithTag(expectedCsums, BTRFS_TAG_BUF);
        if (filled != NULL) ExFreePoolWithTag(filled, BTRFS_TAG_BUF);
    }
    return st;
}

NTSTATUS
BtrfsReadFileData(
    _In_  PBTRFS_VCB Vcb,
    _In_  PBTRFS_FCB Fcb,
    _In_  ULONGLONG  FileOffset,
    _Out_writes_bytes_(Length) PUCHAR Buffer,
    _In_  ULONG      Length,
    _Out_ PULONG     BytesRead
    )
{
    ULONGLONG fileSize = Fcb->Inode.Size;
    ULONG toRead;
    ULONGLONG endOff;
    ULONGLONG covered;
    BOOLEAN verifyCsum;
    ULONG lo, hi, idx;
    NTSTATUS st;

    *BytesRead = 0;

    if (Length == 0) {
        return STATUS_SUCCESS;
    }
    if (FileOffset >= fileSize) {
        return STATUS_END_OF_FILE;
    }

    toRead = Length;
    if ((ULONGLONG)toRead > fileSize - FileOffset) {
        toRead = (ULONG)(fileSize - FileOffset);
    }

    st = BtrfsLoadFileExtents(Vcb, Fcb);
    if (!NT_SUCCESS(st)) {
        return st;
    }

    if (Fcb->ExtentCount == 0) {
        RtlZeroMemory(Buffer, toRead);
        *BytesRead = toRead;
        return STATUS_SUCCESS;
    }

    endOff = FileOffset + toRead;
    covered = FileOffset;
    verifyCsum = ((Fcb->Inode.Flags & BTRFS_INODE_NODATASUM) == 0);

    /* Binary search first extent whose FileOffset + NumBytes > FileOffset */
    lo = 0;
    hi = Fcb->ExtentCount;
    while (lo < hi) {
        ULONG mid = lo + (hi - lo) / 2;
        if (Fcb->Extents[mid].FileOffset + Fcb->Extents[mid].NumBytes <= FileOffset) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }

    for (idx = lo; idx < Fcb->ExtentCount; idx++) {
        const BTRFS_CACHED_EXTENT* fe = &Fcb->Extents[idx];
        ULONGLONG extStart = fe->FileOffset;
        ULONGLONG extEnd = fe->FileOffset + fe->NumBytes;
        ULONGLONG ovStart, ovEnd;
        ULONG dstOff, ovLen;
        ULONGLONG inExtOff;

        if (extStart >= endOff) {
            break;
        }
        if (extEnd <= FileOffset) {
            continue;
        }

        ovStart = (extStart > FileOffset) ? extStart : FileOffset;
        ovEnd = (extEnd < endOff) ? extEnd : endOff;

        /* Zero any sparse NO_HOLES gap before this extent */
        if (ovStart > covered) {
            RtlZeroMemory(Buffer + (ULONG)(covered - FileOffset), (ULONG)(ovStart - covered));
        }

        dstOff = (ULONG)(ovStart - FileOffset);
        ovLen = (ULONG)(ovEnd - ovStart);
        inExtOff = ovStart - extStart;

        if (fe->Type == BTRFS_FILE_EXTENT_PREALLOC) {
            RtlZeroMemory(Buffer + dstOff, ovLen);
            covered = ovEnd;
            continue;
        }

        if (fe->Compression != BTRFS_COMPRESS_NONE) {
            return STATUS_NOT_SUPPORTED;
        }

        if (fe->Type == BTRFS_FILE_EXTENT_INLINE) {
            ULONG copyLen = 0;
            if (fe->InlineData != NULL && inExtOff < fe->InlineDataLen) {
                ULONG avail = fe->InlineDataLen - (ULONG)inExtOff;
                copyLen = (ovLen < avail) ? ovLen : avail;
                RtlCopyMemory(Buffer + dstOff, fe->InlineData + (ULONG)inExtOff, copyLen);
            }
            if (copyLen < ovLen) {
                RtlZeroMemory(Buffer + dstOff + copyLen, ovLen - copyLen);
            }
        } else if (fe->Type == BTRFS_FILE_EXTENT_REG) {
            ULONG sectorSize = Vcb->SectorSize;
            ULONGLONG logicalStart;
            ULONGLONG logicalEnd;
            ULONGLONG alignedStart;
            ULONGLONG alignedEnd;
            ULONG alignedLen;

            if (fe->DiskBytenr == 0) {
                RtlZeroMemory(Buffer + dstOff, ovLen);
                covered = ovEnd;
                continue;
            }

            logicalStart = fe->DiskBytenr + fe->ExtentOffset + inExtOff;
            logicalEnd = logicalStart + ovLen;
            alignedStart = logicalStart & ~((ULONGLONG)sectorSize - 1ULL);
            alignedEnd = (logicalEnd + sectorSize - 1ULL) & ~((ULONGLONG)sectorSize - 1ULL);
            alignedLen = (ULONG)(alignedEnd - alignedStart);

            if (logicalStart == alignedStart && ovLen == alignedLen) {
                /* Sector-aligned fast path directly into caller buffer */
                st = BtrfsReadLogicalVerified(Vcb, alignedStart, Buffer + dstOff, alignedLen, verifyCsum);
                if (!NT_SUCCESS(st)) {
                    return st;
                }
            } else {
                PUCHAR tmp = (PUCHAR)ExAllocatePool2(POOL_FLAG_NON_PAGED | POOL_FLAG_UNINITIALIZED, alignedLen, BTRFS_TAG_BUF);
                if (tmp == NULL) {
                    return STATUS_INSUFFICIENT_RESOURCES;
                }
                st = BtrfsReadLogicalVerified(Vcb, alignedStart, tmp, alignedLen, verifyCsum);
                if (NT_SUCCESS(st)) {
                    RtlCopyMemory(Buffer + dstOff, tmp + (ULONG)(logicalStart - alignedStart), ovLen);
                }
                ExFreePoolWithTag(tmp, BTRFS_TAG_BUF);
                if (!NT_SUCCESS(st)) {
                    return st;
                }
            }
        }

        if (ovEnd > covered) {
            covered = ovEnd;
        }
    }

    if (covered < endOff) {
        RtlZeroMemory(Buffer + (ULONG)(covered - FileOffset), (ULONG)(endOff - covered));
    }

    *BytesRead = toRead;
    return STATUS_SUCCESS;
}
