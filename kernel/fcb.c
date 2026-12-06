#include "btrfskm.h"

/* Unix epoch (1970-01-01) minus Windows FILETIME epoch (1601-01-01) in seconds */
#define EPOCH_DIFF_SECONDS 11644473600LL

LARGE_INTEGER
BtrfsTimespecToFileTime(
    _In_ const BTRFS_TIMESPEC* Ts
    )
{
    LARGE_INTEGER li;
    if (Ts == NULL || Ts->Sec < -EPOCH_DIFF_SECONDS) {
        li.QuadPart = 0;
        return li;
    }
    li.QuadPart = (Ts->Sec + EPOCH_DIFF_SECONDS) * 10000000LL + (LONGLONG)(Ts->Nsec / 100U);
    return li;
}

ULONG
BtrfsModeToWinAttributes(
    _In_ ULONG Mode
    )
{
    if ((Mode & BTRFS_MODE_TYPE_MASK) == BTRFS_MODE_DIR) {
        return FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_READONLY;
    }
    return FILE_ATTRIBUTE_READONLY;
}

NTSTATUS
BtrfsUtf8ToUnicode(
    _In_reads_bytes_(Utf8Len) const CHAR* Utf8,
    _In_  ULONG           Utf8Len,
    _Out_ PUNICODE_STRING OutStr,
    _In_  ULONG           PoolTag
    )
{
    ULONG outBytes = 0;
    PWCHAR buf;
    NTSTATUS st;

    RtlInitEmptyUnicodeString(OutStr, NULL, 0);
    if (Utf8Len == 0 || Utf8 == NULL) {
        return STATUS_SUCCESS;
    }

    st = RtlUTF8ToUnicodeN(NULL, 0, &outBytes, Utf8, Utf8Len);
    if (!NT_SUCCESS(st) && st != STATUS_BUFFER_TOO_SMALL && st != STATUS_SOME_NOT_MAPPED) {
        return st;
    }
    if (outBytes > 65530U) {
        return STATUS_NAME_TOO_LONG;
    }

    buf = (PWCHAR)ExAllocatePool2(POOL_FLAG_NON_PAGED, outBytes + sizeof(WCHAR), PoolTag);
    if (buf == NULL) {
        return STATUS_INSUFFICIENT_RESOURCES;
    }

    st = RtlUTF8ToUnicodeN(buf, outBytes, &outBytes, Utf8, Utf8Len);
    if (!NT_SUCCESS(st) && st != STATUS_SOME_NOT_MAPPED) {
        ExFreePoolWithTag(buf, PoolTag);
        return st;
    }
    buf[outBytes / sizeof(WCHAR)] = L'\0';

    OutStr->Buffer = buf;
    OutStr->Length = (USHORT)outBytes;
    OutStr->MaximumLength = (USHORT)(outBytes + sizeof(WCHAR));
    return STATUS_SUCCESS;
}

NTSTATUS
BtrfsUnicodeToUtf8(
    _In_  PCUNICODE_STRING InStr,
    _Out_ PCHAR*           OutBuf,
    _Out_ PULONG           OutLen,
    _In_  ULONG            PoolTag
    )
{
    ULONG utf8Bytes = 0;
    PCHAR buf;
    NTSTATUS st;

    *OutBuf = NULL;
    *OutLen = 0;
    if (InStr == NULL || InStr->Length == 0) {
        return STATUS_SUCCESS;
    }

    st = RtlUnicodeToUTF8N(NULL, 0, &utf8Bytes, InStr->Buffer, InStr->Length);
    if (!NT_SUCCESS(st) && st != STATUS_BUFFER_TOO_SMALL && st != STATUS_SOME_NOT_MAPPED) {
        return st;
    }

    buf = (PCHAR)ExAllocatePool2(POOL_FLAG_NON_PAGED, utf8Bytes + 1, PoolTag);
    if (buf == NULL) {
        return STATUS_INSUFFICIENT_RESOURCES;
    }

    st = RtlUnicodeToUTF8N(buf, utf8Bytes, &utf8Bytes, InStr->Buffer, InStr->Length);
    if (!NT_SUCCESS(st) && st != STATUS_SOME_NOT_MAPPED) {
        ExFreePoolWithTag(buf, PoolTag);
        return st;
    }
    buf[utf8Bytes] = '\0';

    *OutBuf = buf;
    *OutLen = utf8Bytes;
    return STATUS_SUCCESS;
}

static __inline ULONG
FcbHashBucket(ULONGLONG SubvolId, ULONGLONG Ino)
{
    ULONGLONG h = (SubvolId * 0x9E3779B97F4A7C15ULL) ^ Ino;
    h ^= h >> 29;
    return (ULONG)(h & (BTRFS_FCB_HASH_BUCKETS - 1));
}

static PBTRFS_FCB
BtrfsAllocateFcbInternal(
    _In_ PBTRFS_VCB Vcb,
    _In_ BOOLEAN    IsVolumeFcb,
    _In_ ULONGLONG  SubvolId,
    _In_ ULONGLONG  Ino,
    _In_opt_ const BTRFS_INODE_ITEM* InodeOpt,
    _In_ PCUNICODE_STRING FullPath
    )
{
    PBTRFS_FCB fcb;
    ULONGLONG fileSize = 0;
    ULONGLONG allocSize = 0;

    fcb = (PBTRFS_FCB)ExAllocatePool2(POOL_FLAG_NON_PAGED, sizeof(BTRFS_FCB), BTRFS_TAG_FCB);
    if (fcb == NULL) {
        return NULL;
    }

    ExInitializeFastMutex(&fcb->FastMutex);
    ExInitializeResourceLite(&fcb->ExtentLock);
    ExInitializeResourceLite(&fcb->MainResource);
    ExInitializeResourceLite(&fcb->PagingIoResource);
    FsRtlInitializeFileLock(&fcb->FileLock, NULL, NULL);

    FsRtlSetupAdvancedHeader(&fcb->Header, &fcb->FastMutex);
    fcb->Header.NodeTypeCode = BTRFS_NODE_TYPE_FCB;
    fcb->Header.NodeByteSize = sizeof(BTRFS_FCB);
    fcb->Header.Resource = &fcb->MainResource;
    fcb->Header.PagingIoResource = &fcb->PagingIoResource;

    fcb->Vcb = Vcb;
    fcb->SubvolId = SubvolId;
    fcb->Ino = Ino;
    fcb->IsVolumeFcb = IsVolumeFcb;
    InitializeListHead(&fcb->VcbListLink);
    InitializeListHead(&fcb->HashLink);

    if (InodeOpt != NULL) {
        fcb->Inode = *InodeOpt;
        fcb->IsDirectory = ((InodeOpt->Mode & BTRFS_MODE_TYPE_MASK) == BTRFS_MODE_DIR);
        fcb->FileAttributes = BtrfsModeToWinAttributes(InodeOpt->Mode);
        fcb->CreationTime = BtrfsTimespecToFileTime(InodeOpt->OTime.Sec ? &InodeOpt->OTime : &InodeOpt->CTime);
        fcb->LastAccessTime = BtrfsTimespecToFileTime(&InodeOpt->ATime);
        fcb->LastWriteTime = BtrfsTimespecToFileTime(&InodeOpt->MTime);
        fcb->ChangeTime = BtrfsTimespecToFileTime(&InodeOpt->CTime);
        if (!fcb->IsDirectory) {
            fileSize = InodeOpt->Size;
            allocSize = (fileSize + Vcb->SectorSize - 1ULL) & ~((ULONGLONG)Vcb->SectorSize - 1ULL);
        }
    } else if (IsVolumeFcb) {
        fcb->IsDirectory = FALSE;
        fcb->FileAttributes = FILE_ATTRIBUTE_READONLY;
        fileSize = Vcb->DiskSize;
        allocSize = Vcb->DiskSize;
    }

    fcb->Header.AllocationSize.QuadPart = (LONGLONG)allocSize;
    fcb->Header.FileSize.QuadPart = (LONGLONG)fileSize;
    fcb->Header.ValidDataLength.QuadPart = (LONGLONG)fileSize;
    fcb->Header.IsFastIoPossible = (!IsVolumeFcb && !fcb->IsDirectory) ? FastIoIsPossible : FastIoIsNotPossible;

    if (FullPath != NULL && FullPath->Length > 0 && FullPath->Buffer != NULL) {
        PWCHAR p = (PWCHAR)ExAllocatePool2(POOL_FLAG_NON_PAGED, FullPath->Length + sizeof(WCHAR), BTRFS_TAG_STR);
        if (p == NULL) {
            FsRtlUninitializeFileLock(&fcb->FileLock);
            FsRtlTeardownPerStreamContexts(&fcb->Header);
            ExDeleteResourceLite(&fcb->ExtentLock);
            ExDeleteResourceLite(&fcb->MainResource);
            ExDeleteResourceLite(&fcb->PagingIoResource);
            ExFreePoolWithTag(fcb, BTRFS_TAG_FCB);
            return NULL;
        }
        RtlCopyMemory(p, FullPath->Buffer, FullPath->Length);
        p[FullPath->Length / sizeof(WCHAR)] = L'\0';
        fcb->FullPath.Buffer = p;
        fcb->FullPath.Length = FullPath->Length;
        fcb->FullPath.MaximumLength = FullPath->Length + sizeof(WCHAR);
    }

    fcb->RefCount = 1;
    fcb->OpenCount = 0;
    return fcb;
}

static VOID
BtrfsDestroyFcb(
    _Inout_ PBTRFS_FCB Fcb
    )
{
    ULONG i;

    if (Fcb->Extents != NULL) {
        for (i = 0; i < Fcb->ExtentCount; i++) {
            if (Fcb->Extents[i].InlineData != NULL) {
                ExFreePoolWithTag(Fcb->Extents[i].InlineData, BTRFS_TAG_EXTENT);
            }
        }
        ExFreePoolWithTag(Fcb->Extents, BTRFS_TAG_EXTENT);
        Fcb->Extents = NULL;
    }

    if (Fcb->FullPath.Buffer != NULL) {
        ExFreePoolWithTag(Fcb->FullPath.Buffer, BTRFS_TAG_STR);
        RtlInitEmptyUnicodeString(&Fcb->FullPath, NULL, 0);
    }

    FsRtlUninitializeFileLock(&Fcb->FileLock);
    FsRtlTeardownPerStreamContexts(&Fcb->Header);
    ExDeleteResourceLite(&Fcb->ExtentLock);
    ExDeleteResourceLite(&Fcb->MainResource);
    ExDeleteResourceLite(&Fcb->PagingIoResource);
    ExFreePoolWithTag(Fcb, BTRFS_TAG_FCB);
}

PBTRFS_FCB
BtrfsCreateSpecialFcb(
    _In_ PBTRFS_VCB Vcb,
    _In_ BOOLEAN    IsVolumeFcb,
    _In_ ULONGLONG  SubvolId,
    _In_ ULONGLONG  Ino,
    _In_opt_ const BTRFS_INODE_ITEM* InodeOpt,
    _In_ PCUNICODE_STRING FullPath
    )
{
    PBTRFS_FCB fcb = BtrfsAllocateFcbInternal(Vcb, IsVolumeFcb, SubvolId, Ino, InodeOpt, FullPath);
    if (fcb == NULL) {
        return NULL;
    }

    ExAcquireFastMutex(&Vcb->FcbTableLock);
    InsertTailList(&Vcb->FcbList, &fcb->VcbListLink);
    if (!IsVolumeFcb) {
        ULONG bucket = FcbHashBucket(SubvolId, Ino);
        InsertHeadList(&Vcb->FcbHashBuckets[bucket], &fcb->HashLink);
    }
    ExReleaseFastMutex(&Vcb->FcbTableLock);

    return fcb;
}

NTSTATUS
BtrfsGetOrCreateFcb(
    _In_  PBTRFS_VCB              Vcb,
    _In_  ULONGLONG               SubvolId,
    _In_  ULONGLONG               Ino,
    _In_  const BTRFS_INODE_ITEM* Inode,
    _In_  PCUNICODE_STRING        FullPath,
    _Out_ PBTRFS_FCB*             OutFcb
    )
{
    ULONG bucket = FcbHashBucket(SubvolId, Ino);
    PLIST_ENTRY link;
    PBTRFS_FCB fcb = NULL;

    *OutFcb = NULL;

    ExAcquireFastMutex(&Vcb->FcbTableLock);
    for (link = Vcb->FcbHashBuckets[bucket].Flink;
         link != &Vcb->FcbHashBuckets[bucket];
         link = link->Flink) {
        PBTRFS_FCB cand = CONTAINING_RECORD(link, BTRFS_FCB, HashLink);
        if (cand->SubvolId == SubvolId && cand->Ino == Ino) {
            InterlockedIncrement(&cand->RefCount);
            InterlockedIncrement(&Vcb->FcbRefTotal);
            fcb = cand;
            break;
        }
    }
    ExReleaseFastMutex(&Vcb->FcbTableLock);

    if (fcb != NULL) {
        *OutFcb = fcb;
        return STATUS_SUCCESS;
    }

    fcb = BtrfsAllocateFcbInternal(Vcb, FALSE, SubvolId, Ino, Inode, FullPath);
    if (fcb == NULL) {
        return STATUS_INSUFFICIENT_RESOURCES;
    }

    ExAcquireFastMutex(&Vcb->FcbTableLock);
    /* Re-check in case another thread raced */
    for (link = Vcb->FcbHashBuckets[bucket].Flink;
         link != &Vcb->FcbHashBuckets[bucket];
         link = link->Flink) {
        PBTRFS_FCB cand = CONTAINING_RECORD(link, BTRFS_FCB, HashLink);
        if (cand->SubvolId == SubvolId && cand->Ino == Ino) {
            InterlockedIncrement(&cand->RefCount);
            InterlockedIncrement(&Vcb->FcbRefTotal);
            ExReleaseFastMutex(&Vcb->FcbTableLock);
            BtrfsDestroyFcb(fcb);
            *OutFcb = cand;
            return STATUS_SUCCESS;
        }
    }

    InsertTailList(&Vcb->FcbList, &fcb->VcbListLink);
    InsertHeadList(&Vcb->FcbHashBuckets[bucket], &fcb->HashLink);
    InterlockedIncrement(&Vcb->FcbRefTotal);
    ExReleaseFastMutex(&Vcb->FcbTableLock);

    *OutFcb = fcb;
    return STATUS_SUCCESS;
}

VOID
BtrfsReferenceFcb(
    _Inout_ PBTRFS_FCB Fcb
    )
{
    InterlockedIncrement(&Fcb->RefCount);
    InterlockedIncrement(&Fcb->Vcb->FcbRefTotal);
}

VOID
BtrfsDereferenceFcb(
    _Inout_ PBTRFS_FCB Fcb,
    _In_    BOOLEAN    AllowVcbCleanup
    )
{
    PBTRFS_VCB vcb = Fcb->Vcb;
    BOOLEAN destroy = FALSE;

    ExAcquireFastMutex(&vcb->FcbTableLock);
    if (InterlockedDecrement(&Fcb->RefCount) == 0) {
        if (!IsListEmpty(&Fcb->VcbListLink)) {
            RemoveEntryList(&Fcb->VcbListLink);
            InitializeListHead(&Fcb->VcbListLink);
        }
        if (!IsListEmpty(&Fcb->HashLink)) {
            RemoveEntryList(&Fcb->HashLink);
            InitializeListHead(&Fcb->HashLink);
        }
        if (vcb->RootFcb == Fcb) {
            vcb->RootFcb = NULL;
        }
        if (vcb->VolumeFcb == Fcb) {
            vcb->VolumeFcb = NULL;
        }
        destroy = TRUE;
    }
    ExReleaseFastMutex(&vcb->FcbTableLock);

    if (destroy) {
        BtrfsDestroyFcb(Fcb);
    }

    InterlockedDecrement(&vcb->FcbRefTotal);
    if (AllowVcbCleanup && vcb->Dismounted) {
        BtrfsTryCleanupVcb(vcb);
    }
}

PBTRFS_CCB
BtrfsAllocateCcb(
    _In_ PBTRFS_FCB Fcb
    )
{
    PBTRFS_CCB ccb = (PBTRFS_CCB)ExAllocatePool2(POOL_FLAG_NON_PAGED, sizeof(BTRFS_CCB), BTRFS_TAG_CCB);
    if (ccb == NULL) {
        return NULL;
    }
    ccb->NodeTypeCode = BTRFS_NODE_TYPE_CCB;
    ccb->NodeByteSize = sizeof(BTRFS_CCB);
    ccb->Fcb = Fcb;
    ExInitializeResourceLite(&ccb->DirLock);
    return ccb;
}

VOID
BtrfsFreeCcb(
    _Inout_ PBTRFS_CCB Ccb
    )
{
    if (Ccb == NULL) {
        return;
    }
    ExDeleteResourceLite(&Ccb->DirLock);
    if (Ccb->SearchPattern.Buffer != NULL) {
        ExFreePoolWithTag(Ccb->SearchPattern.Buffer, BTRFS_TAG_STR);
        RtlInitEmptyUnicodeString(&Ccb->SearchPattern, NULL, 0);
    }
    ExFreePoolWithTag(Ccb, BTRFS_TAG_CCB);
}

/*
 * Purge Cache Manager sections for every cached FCB on the volume so Cc/Mm
 * drop internal FileObject references promptly during lock/dismount/offline.
 * Returns TRUE only if every cached file section was confirmed closed.
 */
BOOLEAN
BtrfsPurgeAllVolumeCaches(
    _Inout_ PBTRFS_VCB Vcb
    )
{
    PBTRFS_FCB* snapshot = NULL;
    ULONG count = 0;
    ULONG cap = 0;
    PLIST_ENTRY link;
    ULONG i;
    BOOLEAN allClosed = TRUE;

    ExAcquireFastMutex(&Vcb->FcbTableLock);
    InterlockedIncrement(&Vcb->FcbRefTotal);
    for (link = Vcb->FcbList.Flink; link != &Vcb->FcbList; link = link->Flink) {
        cap++;
    }
    if (cap > 0) {
        snapshot = (PBTRFS_FCB*)ExAllocatePool2(POOL_FLAG_NON_PAGED, (SIZE_T)cap * sizeof(PBTRFS_FCB), BTRFS_TAG_BUF);
        if (snapshot != NULL) {
            for (link = Vcb->FcbList.Flink; link != &Vcb->FcbList && count < cap; link = link->Flink) {
                PBTRFS_FCB fcb = CONTAINING_RECORD(link, BTRFS_FCB, VcbListLink);
                InterlockedIncrement(&fcb->RefCount);
                InterlockedIncrement(&Vcb->FcbRefTotal);
                snapshot[count++] = fcb;
            }
        } else {
            allClosed = FALSE;
        }
    }
    ExReleaseFastMutex(&Vcb->FcbTableLock);

    if (snapshot != NULL) {
        for (i = 0; i < count; i++) {
            PBTRFS_FCB fcb = snapshot[i];
            if (fcb->SectionObjectPointers.DataSectionObject != NULL ||
                fcb->SectionObjectPointers.ImageSectionObject != NULL) {
                BOOLEAN purged = TRUE;
                BOOLEAN closed = TRUE;
                KeEnterCriticalRegion();
                ExAcquireResourceExclusiveLite(&fcb->MainResource, TRUE);
                if (fcb->SectionObjectPointers.DataSectionObject != NULL) {
                    /* UninitializeCacheMaps=TRUE forces deferred Cc shared maps to tear down now */
                    purged = CcPurgeCacheSection(&fcb->SectionObjectPointers, NULL, 0, TRUE);
                }
                ExReleaseResourceLite(&fcb->MainResource);
                KeLeaveCriticalRegion();

                if (fcb->SectionObjectPointers.DataSectionObject != NULL ||
                    fcb->SectionObjectPointers.ImageSectionObject != NULL) {
                    closed = MmForceSectionClosed(&fcb->SectionObjectPointers, TRUE);
                }

                if (!purged || !closed ||
                    fcb->SectionObjectPointers.DataSectionObject != NULL ||
                    fcb->SectionObjectPointers.ImageSectionObject != NULL) {
                    allClosed = FALSE;
                }
            }
            BtrfsDereferenceFcb(fcb, FALSE);
        }
        ExFreePoolWithTag(snapshot, BTRFS_TAG_BUF);
    }

    InterlockedDecrement(&Vcb->FcbRefTotal);
    return allClosed;
}

/*
 * Initiate VCB rundown once and wait until every in-flight IRP / Fast I/O
 * holding VcbRundown has exited. Safe to call from multiple teardown paths.
 * Must NEVER be called by a thread currently holding VcbRundown.
 */
VOID
BtrfsWaitVcbRundown(
    _Inout_ PBTRFS_VCB Vcb
    )
{
    if (InterlockedExchange(&Vcb->RundownStarted, 1) == 0) {
        ExWaitForRundownProtectionRelease(&Vcb->VcbRundown);
        InterlockedExchange(&Vcb->RundownDone, 1);
        KeSetEvent(&Vcb->RundownCompletedEvent, IO_NO_INCREMENT, FALSE);
    } else {
        KeWaitForSingleObject(&Vcb->RundownCompletedEvent, Executive, KernelMode, FALSE, NULL);
    }
}

VOID
BtrfsTryCleanupVcb(
    _Inout_ PBTRFS_VCB Vcb
    )
{
    PDEVICE_OBJECT vdo = NULL;
    BOOLEAN doDelete = FALSE;

    if (!Vcb->Dismounted) {
        return;
    }

    /* Guarantee all in-flight IRP / Fast I/O threads have completely exited before teardown */
    if (InterlockedCompareExchange(&Vcb->RundownDone, 0, 0) == 0) {
        BtrfsWaitVcbRundown(Vcb);
    }

    ExAcquireFastMutex(&g_GlobalLock);
    if (Vcb->Dismounted &&
        InterlockedCompareExchange(&Vcb->RundownDone, 0, 0) != 0 &&
        InterlockedCompareExchange(&Vcb->OpenHandleCount, 0, 0) == 0 &&
        InterlockedCompareExchange(&Vcb->FcbRefTotal, 0, 0) == 0 &&
        Vcb->VolumeDeviceObject != NULL) {
        if (!IsListEmpty(&Vcb->GlobalListLink)) {
            RemoveEntryList(&Vcb->GlobalListLink);
            InitializeListHead(&Vcb->GlobalListLink);
            if (g_MountedVolumeCount > 0) {
                g_MountedVolumeCount--;
            }
        }
        vdo = Vcb->VolumeDeviceObject;
        Vcb->VolumeDeviceObject = NULL;
        doDelete = TRUE;
    }
    ExReleaseFastMutex(&g_GlobalLock);

    if (!doDelete) {
        return;
    }

    /* Release the special RootFcb and VolumeFcb kept by Vcb */
    if (Vcb->RootFcb != NULL) {
        PBTRFS_FCB r = Vcb->RootFcb;
        Vcb->RootFcb = NULL;
        if (!IsListEmpty(&r->VcbListLink)) RemoveEntryList(&r->VcbListLink);
        if (!IsListEmpty(&r->HashLink)) RemoveEntryList(&r->HashLink);
        BtrfsDestroyFcb(r);
    }
    if (Vcb->VolumeFcb != NULL) {
        PBTRFS_FCB v = Vcb->VolumeFcb;
        Vcb->VolumeFcb = NULL;
        if (!IsListEmpty(&v->VcbListLink)) RemoveEntryList(&v->VcbListLink);
        if (!IsListEmpty(&v->HashLink)) RemoveEntryList(&v->HashLink);
        BtrfsDestroyFcb(v);
    }

    BtrfsFreeVolumeEngine(Vcb);
    ExDeleteResourceLite(&Vcb->VcbResource);

    if (Vcb->Vpb != NULL) {
        KIRQL oldIrql;
        IoAcquireVpbSpinLock(&oldIrql);
        Vcb->Vpb->Flags &= ~VPB_MOUNTED;
        Vcb->Vpb->DeviceObject = NULL;
        IoReleaseVpbSpinLock(oldIrql);
    }
    if (vdo != NULL) {
        IoDeleteDevice(vdo);
    }
}
