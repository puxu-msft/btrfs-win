#include "btrfskm.h"

/* ===================== Cache Manager & Fast I/O Callbacks ===================== */

static BOOLEAN
BtrfsAcquireForLazyWrite(
    _In_ PVOID   Context,
    _In_ BOOLEAN Wait
    )
{
    PBTRFS_FCB fcb = (PBTRFS_FCB)Context;
    if (!ExAcquireResourceSharedLite(&fcb->MainResource, Wait)) {
        return FALSE;
    }
    IoSetTopLevelIrp((PIRP)FSRTL_CACHE_TOP_LEVEL_IRP);
    return TRUE;
}

static VOID
BtrfsReleaseFromLazyWrite(
    _In_ PVOID Context
    )
{
    PBTRFS_FCB fcb = (PBTRFS_FCB)Context;
    IoSetTopLevelIrp(NULL);
    ExReleaseResourceLite(&fcb->MainResource);
}

static BOOLEAN
BtrfsAcquireForReadAhead(
    _In_ PVOID   Context,
    _In_ BOOLEAN Wait
    )
{
    PBTRFS_FCB fcb = (PBTRFS_FCB)Context;
    if (!ExAcquireResourceSharedLite(&fcb->MainResource, Wait)) {
        return FALSE;
    }
    IoSetTopLevelIrp((PIRP)FSRTL_CACHE_TOP_LEVEL_IRP);
    return TRUE;
}

static VOID
BtrfsReleaseFromReadAhead(
    _In_ PVOID Context
    )
{
    PBTRFS_FCB fcb = (PBTRFS_FCB)Context;
    IoSetTopLevelIrp(NULL);
    ExReleaseResourceLite(&fcb->MainResource);
}

static BOOLEAN
BtrfsFastIoCheckIfPossible(
    _In_ PFILE_OBJECT     FileObject,
    _In_ PLARGE_INTEGER   FileOffset,
    _In_ ULONG            Length,
    _In_ BOOLEAN          Wait,
    _In_ ULONG            LockKey,
    _In_ BOOLEAN          CheckForReadOperation,
    _Out_ PIO_STATUS_BLOCK IoStatus,
    _In_ PDEVICE_OBJECT   DeviceObject
    )
{
    PBTRFS_FCB fcb;
    PBTRFS_VCB vcb;
    BOOLEAN allowed = TRUE;

    UNREFERENCED_PARAMETER(Wait);
    UNREFERENCED_PARAMETER(IoStatus);

    if (BTRFS_IS_NON_VOLUME_DEVICE(DeviceObject) || !CheckForReadOperation || FileObject == NULL) {
        return FALSE;
    }
    fcb = (PBTRFS_FCB)FileObject->FsContext;
    if (fcb == NULL || fcb->Header.NodeTypeCode != BTRFS_NODE_TYPE_FCB) {
        return FALSE;
    }
    vcb = fcb->Vcb;
    if (vcb == NULL || fcb->IsVolumeFcb || fcb->IsDirectory) {
        return FALSE;
    }
    if (!ExAcquireRundownProtection(&vcb->VcbRundown)) {
        return FALSE;
    }
    if (vcb->Dismounted) {
        ExReleaseRundownProtection(&vcb->VcbRundown);
        return FALSE;
    }

    if (FsRtlAreThereCurrentFileLocks(&fcb->FileLock)) {
        LARGE_INTEGER lenLi;
        lenLi.QuadPart = (LONGLONG)Length;
        if (FileOffset == NULL ||
            !FsRtlFastCheckLockForRead(&fcb->FileLock, FileOffset, &lenLi, LockKey, FileObject, PsGetCurrentProcess())) {
            allowed = FALSE;
        }
    }

    ExReleaseRundownProtection(&vcb->VcbRundown);
    return allowed;
}

static BOOLEAN
BtrfsFastIoQueryBasicInfo(
    _In_  PFILE_OBJECT            FileObject,
    _In_  BOOLEAN                 Wait,
    _Out_ PFILE_BASIC_INFORMATION Buffer,
    _Out_ PIO_STATUS_BLOCK        IoStatus,
    _In_  PDEVICE_OBJECT          DeviceObject
    )
{
    PBTRFS_FCB fcb;
    PBTRFS_VCB vcb;

    if (BTRFS_IS_NON_VOLUME_DEVICE(DeviceObject) || FileObject == NULL || Buffer == NULL) {
        return FALSE;
    }
    fcb = (PBTRFS_FCB)FileObject->FsContext;
    if (fcb == NULL || fcb->Header.NodeTypeCode != BTRFS_NODE_TYPE_FCB || fcb->IsVolumeFcb) {
        return FALSE;
    }
    vcb = fcb->Vcb;
    if (vcb == NULL || !ExAcquireRundownProtection(&vcb->VcbRundown)) {
        return FALSE;
    }
    if (vcb->Dismounted) {
        ExReleaseRundownProtection(&vcb->VcbRundown);
        return FALSE;
    }

    FsRtlEnterFileSystem();
    if (!ExAcquireResourceSharedLite(&fcb->MainResource, Wait)) {
        FsRtlExitFileSystem();
        ExReleaseRundownProtection(&vcb->VcbRundown);
        return FALSE;
    }

    __try {
        RtlZeroMemory(Buffer, sizeof(FILE_BASIC_INFORMATION));
        Buffer->CreationTime = fcb->CreationTime;
        Buffer->LastAccessTime = fcb->LastAccessTime;
        Buffer->LastWriteTime = fcb->LastWriteTime;
        Buffer->ChangeTime = fcb->ChangeTime;
        Buffer->FileAttributes = fcb->FileAttributes;
        IoStatus->Status = STATUS_SUCCESS;
        IoStatus->Information = sizeof(FILE_BASIC_INFORMATION);
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        IoStatus->Status = GetExceptionCode();
        IoStatus->Information = 0;
    }

    ExReleaseResourceLite(&fcb->MainResource);
    FsRtlExitFileSystem();
    ExReleaseRundownProtection(&vcb->VcbRundown);
    return TRUE;
}

static BOOLEAN
BtrfsFastIoQueryStandardInfo(
    _In_  PFILE_OBJECT               FileObject,
    _In_  BOOLEAN                    Wait,
    _Out_ PFILE_STANDARD_INFORMATION Buffer,
    _Out_ PIO_STATUS_BLOCK           IoStatus,
    _In_  PDEVICE_OBJECT             DeviceObject
    )
{
    PBTRFS_FCB fcb;
    PBTRFS_VCB vcb;

    if (BTRFS_IS_NON_VOLUME_DEVICE(DeviceObject) || FileObject == NULL || Buffer == NULL) {
        return FALSE;
    }
    fcb = (PBTRFS_FCB)FileObject->FsContext;
    if (fcb == NULL || fcb->Header.NodeTypeCode != BTRFS_NODE_TYPE_FCB || fcb->IsVolumeFcb) {
        return FALSE;
    }
    vcb = fcb->Vcb;
    if (vcb == NULL || !ExAcquireRundownProtection(&vcb->VcbRundown)) {
        return FALSE;
    }
    if (vcb->Dismounted) {
        ExReleaseRundownProtection(&vcb->VcbRundown);
        return FALSE;
    }

    FsRtlEnterFileSystem();
    if (!ExAcquireResourceSharedLite(&fcb->MainResource, Wait)) {
        FsRtlExitFileSystem();
        ExReleaseRundownProtection(&vcb->VcbRundown);
        return FALSE;
    }

    __try {
        RtlZeroMemory(Buffer, sizeof(FILE_STANDARD_INFORMATION));
        Buffer->AllocationSize = fcb->Header.AllocationSize;
        Buffer->EndOfFile = fcb->Header.FileSize;
        Buffer->NumberOfLinks = fcb->Inode.NLink ? fcb->Inode.NLink : 1U;
        Buffer->DeletePending = FALSE;
        Buffer->Directory = fcb->IsDirectory;
        IoStatus->Status = STATUS_SUCCESS;
        IoStatus->Information = sizeof(FILE_STANDARD_INFORMATION);
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        IoStatus->Status = GetExceptionCode();
        IoStatus->Information = 0;
    }

    ExReleaseResourceLite(&fcb->MainResource);
    FsRtlExitFileSystem();
    ExReleaseRundownProtection(&vcb->VcbRundown);
    return TRUE;
}

static BOOLEAN
BtrfsFastIoQueryNetworkOpenInfo(
    _In_  PFILE_OBJECT                   FileObject,
    _In_  BOOLEAN                        Wait,
    _Out_ PFILE_NETWORK_OPEN_INFORMATION Buffer,
    _Out_ PIO_STATUS_BLOCK               IoStatus,
    _In_  PDEVICE_OBJECT                 DeviceObject
    )
{
    PBTRFS_FCB fcb;
    PBTRFS_VCB vcb;

    if (BTRFS_IS_NON_VOLUME_DEVICE(DeviceObject) || FileObject == NULL || Buffer == NULL) {
        return FALSE;
    }
    fcb = (PBTRFS_FCB)FileObject->FsContext;
    if (fcb == NULL || fcb->Header.NodeTypeCode != BTRFS_NODE_TYPE_FCB || fcb->IsVolumeFcb) {
        return FALSE;
    }
    vcb = fcb->Vcb;
    if (vcb == NULL || !ExAcquireRundownProtection(&vcb->VcbRundown)) {
        return FALSE;
    }
    if (vcb->Dismounted) {
        ExReleaseRundownProtection(&vcb->VcbRundown);
        return FALSE;
    }

    FsRtlEnterFileSystem();
    if (!ExAcquireResourceSharedLite(&fcb->MainResource, Wait)) {
        FsRtlExitFileSystem();
        ExReleaseRundownProtection(&vcb->VcbRundown);
        return FALSE;
    }

    __try {
        RtlZeroMemory(Buffer, sizeof(FILE_NETWORK_OPEN_INFORMATION));
        Buffer->CreationTime = fcb->CreationTime;
        Buffer->LastAccessTime = fcb->LastAccessTime;
        Buffer->LastWriteTime = fcb->LastWriteTime;
        Buffer->ChangeTime = fcb->ChangeTime;
        Buffer->AllocationSize = fcb->Header.AllocationSize;
        Buffer->EndOfFile = fcb->Header.FileSize;
        Buffer->FileAttributes = fcb->FileAttributes;
        IoStatus->Status = STATUS_SUCCESS;
        IoStatus->Information = sizeof(FILE_NETWORK_OPEN_INFORMATION);
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        IoStatus->Status = GetExceptionCode();
        IoStatus->Information = 0;
    }

    ExReleaseResourceLite(&fcb->MainResource);
    FsRtlExitFileSystem();
    ExReleaseRundownProtection(&vcb->VcbRundown);
    return TRUE;
}

static VOID
BtrfsAcquireFileForNtCreateSection(
    _In_ PFILE_OBJECT FileObject
    )
{
    PBTRFS_FCB fcb = (PBTRFS_FCB)FileObject->FsContext;
    if (fcb != NULL && fcb->Header.NodeTypeCode == BTRFS_NODE_TYPE_FCB) {
        FsRtlEnterFileSystem();
        ExAcquireResourceSharedLite(&fcb->MainResource, TRUE);
    }
}

static VOID
BtrfsReleaseFileForNtCreateSection(
    _In_ PFILE_OBJECT FileObject
    )
{
    PBTRFS_FCB fcb = (PBTRFS_FCB)FileObject->FsContext;
    if (fcb != NULL && fcb->Header.NodeTypeCode == BTRFS_NODE_TYPE_FCB) {
        ExReleaseResourceLite(&fcb->MainResource);
        FsRtlExitFileSystem();
    }
}

static NTSTATUS
BtrfsAcquireForCcFlush(
    _In_ PFILE_OBJECT   FileObject,
    _In_ PDEVICE_OBJECT DeviceObject
    )
{
    PBTRFS_FCB fcb;
    UNREFERENCED_PARAMETER(DeviceObject);
    fcb = (PBTRFS_FCB)FileObject->FsContext;
    if (fcb != NULL && fcb->Header.NodeTypeCode == BTRFS_NODE_TYPE_FCB) {
        FsRtlEnterFileSystem();
        ExAcquireResourceSharedLite(&fcb->MainResource, TRUE);
    }
    return STATUS_SUCCESS;
}

static NTSTATUS
BtrfsReleaseForCcFlush(
    _In_ PFILE_OBJECT   FileObject,
    _In_ PDEVICE_OBJECT DeviceObject
    )
{
    PBTRFS_FCB fcb;
    UNREFERENCED_PARAMETER(DeviceObject);
    fcb = (PBTRFS_FCB)FileObject->FsContext;
    if (fcb != NULL && fcb->Header.NodeTypeCode == BTRFS_NODE_TYPE_FCB) {
        ExReleaseResourceLite(&fcb->MainResource);
        FsRtlExitFileSystem();
    }
    return STATUS_SUCCESS;
}

VOID
BtrfsInitFastIoAndCacheCallbacks(VOID)
{
    RtlZeroMemory(&g_CacheManagerCallbacks, sizeof(g_CacheManagerCallbacks));
    g_CacheManagerCallbacks.AcquireForLazyWrite = BtrfsAcquireForLazyWrite;
    g_CacheManagerCallbacks.ReleaseFromLazyWrite = BtrfsReleaseFromLazyWrite;
    g_CacheManagerCallbacks.AcquireForReadAhead = BtrfsAcquireForReadAhead;
    g_CacheManagerCallbacks.ReleaseFromReadAhead = BtrfsReleaseFromReadAhead;

    RtlZeroMemory(&g_FastIoDispatch, sizeof(g_FastIoDispatch));
    g_FastIoDispatch.SizeOfFastIoDispatch = sizeof(FAST_IO_DISPATCH);
    g_FastIoDispatch.FastIoCheckIfPossible = BtrfsFastIoCheckIfPossible;
    g_FastIoDispatch.FastIoRead = FsRtlCopyRead;
    g_FastIoDispatch.FastIoQueryBasicInfo = BtrfsFastIoQueryBasicInfo;
    g_FastIoDispatch.FastIoQueryStandardInfo = BtrfsFastIoQueryStandardInfo;
    g_FastIoDispatch.FastIoQueryNetworkOpenInfo = BtrfsFastIoQueryNetworkOpenInfo;
    g_FastIoDispatch.AcquireFileForNtCreateSection = BtrfsAcquireFileForNtCreateSection;
    g_FastIoDispatch.ReleaseFileForNtCreateSection = BtrfsReleaseFileForNtCreateSection;
    g_FastIoDispatch.AcquireForCcFlush = BtrfsAcquireForCcFlush;
    g_FastIoDispatch.ReleaseForCcFlush = BtrfsReleaseForCcFlush;
}

/* ===================== Helper: Map User Buffer Safely ===================== */

static PVOID
BtrfsGetIrpBuffer(
    _In_ PIRP Irp
    )
{
    if (Irp->MdlAddress != NULL) {
        return MmGetSystemAddressForMdlSafe(Irp->MdlAddress, NormalPagePriority | MdlMappingNoExecute);
    }
    return Irp->UserBuffer;
}

/* ===================== IRP_MJ_CREATE ===================== */

static NTSTATUS
BtrfsAppendPathSegment(
    _Inout_ PUNICODE_STRING  Path,
    _In_    PCUNICODE_STRING Segment
    )
{
    USHORT curChars = Path->Length / sizeof(WCHAR);
    USHORT segChars = Segment->Length / sizeof(WCHAR);
    BOOLEAN needSlash = (curChars == 0 || Path->Buffer[curChars - 1] != L'\\');
    ULONG newChars = (ULONG)curChars + (needSlash ? 1U : 0U) + (ULONG)segChars;
    ULONG newBytes = newChars * sizeof(WCHAR);
    PWCHAR newBuf;

    if (newBytes > 65500U) {
        return STATUS_NAME_TOO_LONG;
    }

    newBuf = (PWCHAR)ExAllocatePool2(POOL_FLAG_NON_PAGED, newBytes + sizeof(WCHAR), BTRFS_TAG_STR);
    if (newBuf == NULL) {
        return STATUS_INSUFFICIENT_RESOURCES;
    }

    if (Path->Length > 0 && Path->Buffer != NULL) {
        RtlCopyMemory(newBuf, Path->Buffer, Path->Length);
    }
    if (needSlash) {
        newBuf[curChars++] = L'\\';
    }
    if (Segment->Length > 0 && Segment->Buffer != NULL) {
        RtlCopyMemory(newBuf + curChars, Segment->Buffer, Segment->Length);
    }
    newBuf[newChars] = L'\0';

    if (Path->Buffer != NULL) {
        ExFreePoolWithTag(Path->Buffer, BTRFS_TAG_STR);
    }
    Path->Buffer = newBuf;
    Path->Length = (USHORT)newBytes;
    Path->MaximumLength = (USHORT)(newBytes + sizeof(WCHAR));
    return STATUS_SUCCESS;
}

NTSTATUS
BtrfsDispatchCreate(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    PIO_STACK_LOCATION irpSp = IoGetCurrentIrpStackLocation(Irp);
    PFILE_OBJECT fileObject = irpSp->FileObject;
    PBTRFS_VCB vcb;
    ULONG createDisposition;
    ULONG createOptions;
    ACCESS_MASK desiredAccess;
    BOOLEAN isDasdOpen;
    NTSTATUS status = STATUS_SUCCESS;

    if (BTRFS_IS_NON_VOLUME_DEVICE(DeviceObject)) {
        if (!BtrfsCallerIsAdminOrSystem(Irp)) {
            Irp->IoStatus.Status = STATUS_ACCESS_DENIED;
            Irp->IoStatus.Information = 0;
            IoCompleteRequest(Irp, IO_NO_INCREMENT);
            return STATUS_ACCESS_DENIED;
        }
        Irp->IoStatus.Status = STATUS_SUCCESS;
        Irp->IoStatus.Information = FILE_OPENED;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_SUCCESS;
    }

    vcb = (PBTRFS_VCB)DeviceObject->DeviceExtension;
    if (vcb == NULL || !ExAcquireRundownProtection(&vcb->VcbRundown)) {
        Irp->IoStatus.Status = STATUS_VOLUME_DISMOUNTED;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_VOLUME_DISMOUNTED;
    }

    FsRtlEnterFileSystem();
    ExAcquireResourceSharedLite(&vcb->VcbResource, TRUE);

    if (vcb->Dismounted) {
        status = STATUS_VOLUME_DISMOUNTED;
        goto Done;
    }
    if (vcb->VolumeLocked) {
        status = STATUS_ACCESS_DENIED;
        goto Done;
    }

    createDisposition = (irpSp->Parameters.Create.Options >> 24) & 0xFFU;
    createOptions = irpSp->Parameters.Create.Options & 0x00FFFFFFU;
    desiredAccess = (irpSp->Parameters.Create.SecurityContext != NULL)
        ? irpSp->Parameters.Create.SecurityContext->DesiredAccess
        : 0;

    isDasdOpen = (fileObject->FileName.Length == 0 && fileObject->RelatedFileObject == NULL);

    /* DASD Volume Open (e.g. \\.\B:, Get-Volume, FSCTL_DISMOUNT_VOLUME) */
    if (isDasdOpen) {
        PBTRFS_CCB ccb;
        if (createDisposition != FILE_OPEN && createDisposition != FILE_OPEN_IF) {
            status = STATUS_MEDIA_WRITE_PROTECTED;
            goto Done;
        }
        if ((createOptions & FILE_DIRECTORY_FILE) != 0) {
            status = STATUS_NOT_A_DIRECTORY;
            goto Done;
        }
        ccb = BtrfsAllocateCcb(vcb->VolumeFcb);
        if (ccb == NULL) {
            status = STATUS_INSUFFICIENT_RESOURCES;
            goto Done;
        }
        BtrfsReferenceFcb(vcb->VolumeFcb);
        InterlockedIncrement(&vcb->VolumeFcb->OpenCount);
        InterlockedIncrement(&vcb->OpenHandleCount);
        fileObject->FsContext = vcb->VolumeFcb;
        fileObject->FsContext2 = ccb;
        fileObject->SectionObjectPointer = &vcb->VolumeFcb->SectionObjectPointers;
        fileObject->Vpb = vcb->Vpb;
        Irp->IoStatus.Information = FILE_OPENED;
        status = STATUS_SUCCESS;
        goto Done;
    }

    /* Enforce read-only policy for files and directories */
    if (createDisposition == FILE_CREATE ||
        createDisposition == FILE_OVERWRITE ||
        createDisposition == FILE_OVERWRITE_IF ||
        createDisposition == FILE_SUPERSEDE ||
        (createOptions & FILE_DELETE_ON_CLOSE) != 0) {
        status = STATUS_MEDIA_WRITE_PROTECTED;
        goto Done;
    }

    if ((desiredAccess & (FILE_WRITE_DATA | FILE_APPEND_DATA | FILE_WRITE_EA |
                          FILE_WRITE_ATTRIBUTES | DELETE | WRITE_DAC | WRITE_OWNER)) != 0) {
        status = STATUS_MEDIA_WRITE_PROTECTED;
        goto Done;
    }

    /* Resolve path starting from RootFcb or RelatedFileObject */
    {
        PBTRFS_FCB startFcb = vcb->RootFcb;
        ULONGLONG curSubvol;
        ULONGLONG curIno;
        BTRFS_INODE_ITEM curInode;
        UNICODE_STRING curPath;
        UNICODE_STRING remName = fileObject->FileName;
        BOOLEAN trailingSlash = FALSE;
        USHORT pos = 0;
        USHORT totalChars;
        PBTRFS_FCB targetFcb = NULL;
        PBTRFS_CCB ccb = NULL;

        if (fileObject->RelatedFileObject != NULL &&
            fileObject->RelatedFileObject->FsContext != NULL) {
            PBTRFS_FCB relFcb = (PBTRFS_FCB)fileObject->RelatedFileObject->FsContext;
            if (relFcb->Header.NodeTypeCode == BTRFS_NODE_TYPE_FCB && !relFcb->IsVolumeFcb) {
                startFcb = relFcb;
            }
        }

        curSubvol = startFcb->SubvolId;
        curIno = startFcb->Ino;
        curInode = startFcb->Inode;

        RtlInitEmptyUnicodeString(&curPath, NULL, 0);
        if (startFcb->FullPath.Length > 0 && startFcb->FullPath.Buffer != NULL) {
            PWCHAR p = (PWCHAR)ExAllocatePool2(POOL_FLAG_NON_PAGED, startFcb->FullPath.Length + sizeof(WCHAR), BTRFS_TAG_STR);
            if (p == NULL) {
                status = STATUS_INSUFFICIENT_RESOURCES;
                goto Done;
            }
            RtlCopyMemory(p, startFcb->FullPath.Buffer, startFcb->FullPath.Length);
            p[startFcb->FullPath.Length / sizeof(WCHAR)] = L'\0';
            curPath.Buffer = p;
            curPath.Length = startFcb->FullPath.Length;
            curPath.MaximumLength = startFcb->FullPath.Length + sizeof(WCHAR);
        }

        totalChars = remName.Length / sizeof(WCHAR);
        if (totalChars > 0 && remName.Buffer[totalChars - 1] == L'\\') {
            trailingSlash = TRUE;
        }

        /* Walk path components */
        while (pos < totalChars) {
            USHORT segStart, segLen;
            UNICODE_STRING seg;
            ULONGLONG nextSubvol = 0, nextIno = 0;
            UNICODE_STRING actualName;
            USHORT k;

            while (pos < totalChars && remName.Buffer[pos] == L'\\') {
                pos++;
            }
            if (pos >= totalChars) {
                break;
            }

            if ((curInode.Mode & BTRFS_MODE_TYPE_MASK) != BTRFS_MODE_DIR) {
                status = STATUS_OBJECT_PATH_NOT_FOUND;
                break;
            }

            segStart = pos;
            while (pos < totalChars && remName.Buffer[pos] != L'\\') {
                pos++;
            }
            segLen = pos - segStart;

            /* Reject alternate data streams (':') cleanly */
            for (k = 0; k < segLen; k++) {
                if (remName.Buffer[segStart + k] == L':') {
                    status = STATUS_OBJECT_NAME_NOT_FOUND;
                    break;
                }
            }
            if (!NT_SUCCESS(status)) {
                break;
            }

            seg.Buffer = remName.Buffer + segStart;
            seg.Length = segLen * sizeof(WCHAR);
            seg.MaximumLength = seg.Length;

            if (segLen == 1 && seg.Buffer[0] == L'.') {
                continue;
            }

            RtlInitEmptyUnicodeString(&actualName, NULL, 0);
            status = BtrfsLookupComponentInDir(vcb, curSubvol, curIno, &seg, &nextSubvol, &nextIno, &actualName);
            if (!NT_SUCCESS(status)) {
                /* If more path components follow, Windows expects OBJECT_PATH_NOT_FOUND */
                while (pos < totalChars && remName.Buffer[pos] == L'\\') pos++;
                if (pos < totalChars && status == STATUS_OBJECT_NAME_NOT_FOUND) {
                    status = STATUS_OBJECT_PATH_NOT_FOUND;
                }
                break;
            }

            status = BtrfsReadInode(vcb, nextSubvol, nextIno, &curInode);
            if (!NT_SUCCESS(status)) {
                if (actualName.Buffer != NULL) ExFreePoolWithTag(actualName.Buffer, BTRFS_TAG_STR);
                break;
            }

            curSubvol = nextSubvol;
            curIno = nextIno;

            if (actualName.Length > 0) {
                status = BtrfsAppendPathSegment(&curPath, &actualName);
                ExFreePoolWithTag(actualName.Buffer, BTRFS_TAG_STR);
            } else {
                status = BtrfsAppendPathSegment(&curPath, &seg);
            }
            if (!NT_SUCCESS(status)) {
                break;
            }
        }

        if (!NT_SUCCESS(status)) {
            if (curPath.Buffer != NULL) ExFreePoolWithTag(curPath.Buffer, BTRFS_TAG_STR);
            goto Done;
        }

        {
            BOOLEAN isDir = ((curInode.Mode & BTRFS_MODE_TYPE_MASK) == BTRFS_MODE_DIR);
            if (trailingSlash && !isDir && !(totalChars == 1 && remName.Buffer[0] == L'\\')) {
                if (curPath.Buffer != NULL) ExFreePoolWithTag(curPath.Buffer, BTRFS_TAG_STR);
                status = STATUS_OBJECT_NAME_INVALID;
                goto Done;
            }
            if ((createOptions & FILE_DIRECTORY_FILE) != 0 && !isDir) {
                if (curPath.Buffer != NULL) ExFreePoolWithTag(curPath.Buffer, BTRFS_TAG_STR);
                status = STATUS_NOT_A_DIRECTORY;
                goto Done;
            }
            if ((createOptions & FILE_NON_DIRECTORY_FILE) != 0 && isDir) {
                if (curPath.Buffer != NULL) ExFreePoolWithTag(curPath.Buffer, BTRFS_TAG_STR);
                status = STATUS_FILE_IS_A_DIRECTORY;
                goto Done;
            }
        }

        status = BtrfsGetOrCreateFcb(vcb, curSubvol, curIno, &curInode, &curPath, &targetFcb);
        if (curPath.Buffer != NULL) {
            ExFreePoolWithTag(curPath.Buffer, BTRFS_TAG_STR);
        }
        if (!NT_SUCCESS(status)) {
            goto Done;
        }

        ccb = BtrfsAllocateCcb(targetFcb);
        if (ccb == NULL) {
            BtrfsDereferenceFcb(targetFcb, FALSE);
            status = STATUS_INSUFFICIENT_RESOURCES;
            goto Done;
        }

        InterlockedIncrement(&targetFcb->OpenCount);
        InterlockedIncrement(&vcb->OpenHandleCount);

        fileObject->FsContext = targetFcb;
        fileObject->FsContext2 = ccb;
        fileObject->SectionObjectPointer = &targetFcb->SectionObjectPointers;
        fileObject->Vpb = vcb->Vpb;
        Irp->IoStatus.Information = FILE_OPENED;
        status = STATUS_SUCCESS;
    }

Done:
    ExReleaseResourceLite(&vcb->VcbResource);
    Irp->IoStatus.Status = status;
    if (!NT_SUCCESS(status)) {
        Irp->IoStatus.Information = 0;
    }
    IoCompleteRequest(Irp, IO_NO_INCREMENT);
    FsRtlExitFileSystem();
    ExReleaseRundownProtection(&vcb->VcbRundown);
    return status;
}

/* ===================== IRP_MJ_CLEANUP & IRP_MJ_CLOSE ===================== */

NTSTATUS
BtrfsDispatchCleanup(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    PIO_STACK_LOCATION irpSp = IoGetCurrentIrpStackLocation(Irp);
    PFILE_OBJECT fileObject = irpSp->FileObject;
    PBTRFS_FCB fcb;

    if (BTRFS_IS_NON_VOLUME_DEVICE(DeviceObject)) {
        Irp->IoStatus.Status = STATUS_SUCCESS;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_SUCCESS;
    }

    FsRtlEnterFileSystem();

    fcb = (PBTRFS_FCB)fileObject->FsContext;
    if (fcb != NULL && fcb->Header.NodeTypeCode == BTRFS_NODE_TYPE_FCB) {
        PBTRFS_VCB vcb = fcb->Vcb;

        ExAcquireResourceExclusiveLite(&fcb->MainResource, TRUE);
        FsRtlFastUnlockAll(&fcb->FileLock, fileObject, IoGetRequestorProcess(Irp), NULL);
        if (!fcb->IsVolumeFcb && !fcb->IsDirectory) {
            fcb->Header.IsFastIoPossible = FsRtlAreThereCurrentFileLocks(&fcb->FileLock)
                ? FastIoIsQuestionable
                : FastIoIsPossible;
        }
        SetFlag(fileObject->Flags, FO_CLEANUP_COMPLETE);
        ExReleaseResourceLite(&fcb->MainResource);

        if (fileObject->PrivateCacheMap != NULL) {
            CcUninitializeCacheMap(fileObject, NULL, NULL);
        }

        if (fcb->IsVolumeFcb) {
            ExAcquireResourceExclusiveLite(&vcb->VcbResource, TRUE);
            if (vcb->VolumeLocked && vcb->LockFileObject == fileObject) {
                vcb->VolumeLocked = FALSE;
                vcb->LockFileObject = NULL;
            }
            ExReleaseResourceLite(&vcb->VcbResource);
        }

        InterlockedDecrement(&fcb->OpenCount);
        InterlockedDecrement(&vcb->OpenHandleCount);
    }

    Irp->IoStatus.Status = STATUS_SUCCESS;
    Irp->IoStatus.Information = 0;
    IoCompleteRequest(Irp, IO_NO_INCREMENT);

    FsRtlExitFileSystem();
    return STATUS_SUCCESS;
}

NTSTATUS
BtrfsDispatchClose(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    PIO_STACK_LOCATION irpSp = IoGetCurrentIrpStackLocation(Irp);
    PFILE_OBJECT fileObject = irpSp->FileObject;

    if (BTRFS_IS_NON_VOLUME_DEVICE(DeviceObject)) {
        Irp->IoStatus.Status = STATUS_SUCCESS;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_SUCCESS;
    }

    FsRtlEnterFileSystem();

    {
        PBTRFS_FCB fcb = (PBTRFS_FCB)fileObject->FsContext;
        PBTRFS_CCB ccb = (PBTRFS_CCB)fileObject->FsContext2;

        fileObject->FsContext = NULL;
        fileObject->FsContext2 = NULL;

        if (ccb != NULL) {
            BtrfsFreeCcb(ccb);
        }
        if (fcb != NULL && fcb->Header.NodeTypeCode == BTRFS_NODE_TYPE_FCB) {
            BtrfsDereferenceFcb(fcb, TRUE);
        }
    }

    Irp->IoStatus.Status = STATUS_SUCCESS;
    Irp->IoStatus.Information = 0;
    IoCompleteRequest(Irp, IO_NO_INCREMENT);

    FsRtlExitFileSystem();
    return STATUS_SUCCESS;
}

/* ===================== IRP_MJ_READ (Paging + Non-Cached + Cached CcCopyRead) ===================== */

NTSTATUS
BtrfsDispatchRead(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    PIO_STACK_LOCATION irpSp = IoGetCurrentIrpStackLocation(Irp);
    PFILE_OBJECT fileObject = irpSp->FileObject;
    PBTRFS_VCB vcb;
    PBTRFS_FCB fcb;
    ULONG length;
    LARGE_INTEGER byteOffset;
    BOOLEAN pagingIo;
    BOOLEAN nonCached;
    BOOLEAN syncIo;
    BOOLEAN rundownAcquired = FALSE;
    NTSTATUS status = STATUS_SUCCESS;
    ULONG bytesRead = 0;

    if (BTRFS_IS_NON_VOLUME_DEVICE(DeviceObject)) {
        Irp->IoStatus.Status = STATUS_INVALID_DEVICE_REQUEST;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_INVALID_DEVICE_REQUEST;
    }

    vcb = (PBTRFS_VCB)DeviceObject->DeviceExtension;
    fcb = (PBTRFS_FCB)fileObject->FsContext;

    if (vcb == NULL || fcb == NULL || fcb->Header.NodeTypeCode != BTRFS_NODE_TYPE_FCB) {
        Irp->IoStatus.Status = STATUS_INVALID_PARAMETER;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_INVALID_PARAMETER;
    }

    pagingIo = BooleanFlagOn(Irp->Flags, IRP_PAGING_IO);
    if (!pagingIo) {
        if (!ExAcquireRundownProtection(&vcb->VcbRundown)) {
            Irp->IoStatus.Status = STATUS_VOLUME_DISMOUNTED;
            Irp->IoStatus.Information = 0;
            IoCompleteRequest(Irp, IO_NO_INCREMENT);
            return STATUS_VOLUME_DISMOUNTED;
        }
        rundownAcquired = TRUE;
        if (vcb->Dismounted) {
            ExReleaseRundownProtection(&vcb->VcbRundown);
            Irp->IoStatus.Status = STATUS_VOLUME_DISMOUNTED;
            Irp->IoStatus.Information = 0;
            IoCompleteRequest(Irp, IO_NO_INCREMENT);
            return STATUS_VOLUME_DISMOUNTED;
        }
    }

    if (fcb->IsDirectory) {
        if (rundownAcquired) ExReleaseRundownProtection(&vcb->VcbRundown);
        Irp->IoStatus.Status = STATUS_INVALID_DEVICE_REQUEST;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_INVALID_DEVICE_REQUEST;
    }

    length = irpSp->Parameters.Read.Length;
    byteOffset = irpSp->Parameters.Read.ByteOffset;
    nonCached = BooleanFlagOn(Irp->Flags, IRP_NOCACHE);
    syncIo = BooleanFlagOn(fileObject->Flags, FO_SYNCHRONOUS_IO) && !pagingIo;

    if (byteOffset.LowPart == FILE_USE_FILE_POINTER_POSITION && byteOffset.HighPart == -1) {
        byteOffset = fileObject->CurrentByteOffset;
    }
    if (byteOffset.QuadPart < 0) {
        if (rundownAcquired) ExReleaseRundownProtection(&vcb->VcbRundown);
        Irp->IoStatus.Status = STATUS_INVALID_PARAMETER;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_INVALID_PARAMETER;
    }
    if (length == 0) {
        if (rundownAcquired) ExReleaseRundownProtection(&vcb->VcbRundown);
        Irp->IoStatus.Status = STATUS_SUCCESS;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_SUCCESS;
    }

    FsRtlEnterFileSystem();

    /* DASD Volume read */
    if (fcb->IsVolumeFcb) {
        PVOID dstBuf = BtrfsGetIrpBuffer(Irp);
        ULONGLONG fileSize = vcb->DiskSize;
        ULONGLONG avail;
        ULONG toRead;

        if (dstBuf == NULL) {
            status = STATUS_INSUFFICIENT_RESOURCES;
            goto Complete;
        }
        if ((ULONGLONG)byteOffset.QuadPart >= fileSize) {
            status = STATUS_END_OF_FILE;
            goto Complete;
        }
        avail = fileSize - (ULONGLONG)byteOffset.QuadPart;
        toRead = ((ULONGLONG)length < avail) ? length : (ULONG)avail;

        if (Irp->MdlAddress != NULL) {
            status = BtrfsReadDevice(vcb->TargetDeviceObject, vcb->DeviceSectorSize, (ULONGLONG)byteOffset.QuadPart, dstBuf, toRead);
            if (NT_SUCCESS(status)) {
                bytesRead = toRead;
            }
        } else {
            ULONG chunkCap = (toRead < BTRFS_MAX_READ_CHUNK_BYTES) ? toRead : BTRFS_MAX_READ_CHUNK_BYTES;
            PUCHAR kBuf = (PUCHAR)ExAllocatePool2(POOL_FLAG_NON_PAGED | POOL_FLAG_UNINITIALIZED, chunkCap, BTRFS_TAG_BUF);
            if (kBuf == NULL) {
                status = STATUS_INSUFFICIENT_RESOURCES;
                goto Complete;
            }
            while (bytesRead < toRead) {
                ULONG step = toRead - bytesRead;
                if (step > chunkCap) step = chunkCap;
                status = BtrfsReadDevice(vcb->TargetDeviceObject, vcb->DeviceSectorSize, (ULONGLONG)byteOffset.QuadPart + bytesRead, kBuf, step);
                if (!NT_SUCCESS(status)) {
                    break;
                }
                __try {
                    RtlCopyMemory((PUCHAR)dstBuf + bytesRead, kBuf, step);
                } __except (EXCEPTION_EXECUTE_HANDLER) {
                    status = GetExceptionCode();
                    break;
                }
                bytesRead += step;
            }
            ExFreePoolWithTag(kBuf, BTRFS_TAG_BUF);
        }

        if (NT_SUCCESS(status) && syncIo) {
            fileObject->CurrentByteOffset.QuadPart = byteOffset.QuadPart + bytesRead;
        }
        goto Complete;
    }

    if ((ULONGLONG)byteOffset.QuadPart >= (ULONGLONG)fcb->Header.FileSize.QuadPart) {
        status = STATUS_END_OF_FILE;
        goto Complete;
    }

    /* Enforce byte-range file locks for all non-paging reads */
    if (!pagingIo && !FsRtlCheckLockForReadAccess(&fcb->FileLock, Irp)) {
        status = STATUS_FILE_LOCK_CONFLICT;
        goto Complete;
    }

    /* Path 1 & 2: Paging I/O or Non-Cached I/O -> direct verified Btrfs disk read under PagingIoResource */
    if (pagingIo || nonCached) {
        PVOID dstBuf = BtrfsGetIrpBuffer(Irp);
        ULONGLONG avail;
        ULONG toRead;

        if (dstBuf == NULL) {
            status = STATUS_INSUFFICIENT_RESOURCES;
            goto Complete;
        }

        ExAcquireResourceSharedLite(&fcb->PagingIoResource, TRUE);

        avail = (ULONGLONG)fcb->Header.FileSize.QuadPart - (ULONGLONG)byteOffset.QuadPart;
        toRead = ((ULONGLONG)length < avail) ? length : (ULONG)avail;

        if (Irp->MdlAddress != NULL) {
            status = BtrfsReadFileData(vcb, fcb, (ULONGLONG)byteOffset.QuadPart, (PUCHAR)dstBuf, toRead, &bytesRead);
            if (NT_SUCCESS(status) && pagingIo && bytesRead < length) {
                /* Zero-pad tail of partial EOF page for Memory/Cache Manager */
                RtlZeroMemory((PUCHAR)dstBuf + bytesRead, length - bytesRead);
            }
        } else {
            ULONG chunkCap = (toRead < BTRFS_MAX_READ_CHUNK_BYTES) ? toRead : BTRFS_MAX_READ_CHUNK_BYTES;
            PUCHAR kBuf = (PUCHAR)ExAllocatePool2(POOL_FLAG_NON_PAGED | POOL_FLAG_UNINITIALIZED, chunkCap, BTRFS_TAG_BUF);
            if (kBuf == NULL) {
                ExReleaseResourceLite(&fcb->PagingIoResource);
                status = STATUS_INSUFFICIENT_RESOURCES;
                goto Complete;
            }
            while (bytesRead < toRead) {
                ULONG step = toRead - bytesRead;
                ULONG got = 0;
                if (step > chunkCap) step = chunkCap;
                status = BtrfsReadFileData(vcb, fcb, (ULONGLONG)byteOffset.QuadPart + bytesRead, kBuf, step, &got);
                if (!NT_SUCCESS(status)) {
                    break;
                }
                if (got == 0) {
                    break;
                }
                __try {
                    RtlCopyMemory((PUCHAR)dstBuf + bytesRead, kBuf, got);
                } __except (EXCEPTION_EXECUTE_HANDLER) {
                    status = GetExceptionCode();
                    break;
                }
                bytesRead += got;
                if (got < step) {
                    break;
                }
            }
            ExFreePoolWithTag(kBuf, BTRFS_TAG_BUF);
        }

        ExReleaseResourceLite(&fcb->PagingIoResource);

        if (NT_SUCCESS(status) && syncIo) {
            fileObject->CurrentByteOffset.QuadPart = byteOffset.QuadPart + bytesRead;
        }
        goto Complete;
    }

    /* Path 3: Cached I/O -> Windows Cache Manager (CcInitializeCacheMap + CcCopyRead) */
    {
        PVOID dstBuf = BtrfsGetIrpBuffer(Irp);
        ULONGLONG avail;
        ULONG toRead;
        IO_STATUS_BLOCK ccStatus;

        if (dstBuf == NULL) {
            status = STATUS_INSUFFICIENT_RESOURCES;
            goto Complete;
        }

        ExAcquireResourceSharedLite(&fcb->MainResource, TRUE);

        avail = (ULONGLONG)fcb->Header.FileSize.QuadPart - (ULONGLONG)byteOffset.QuadPart;
        toRead = ((ULONGLONG)length < avail) ? length : (ULONG)avail;

        RtlZeroMemory(&ccStatus, sizeof(ccStatus));

        __try {
            if (fileObject->PrivateCacheMap == NULL) {
                CcInitializeCacheMap(
                    fileObject,
                    (PCC_FILE_SIZES)&fcb->Header.AllocationSize,
                    FALSE,
                    &g_CacheManagerCallbacks,
                    fcb);
            }

            if (CcCopyRead(fileObject, &byteOffset, toRead, TRUE, dstBuf, &ccStatus)) {
                status = ccStatus.Status;
                bytesRead = (ULONG)ccStatus.Information;
            } else {
                status = STATUS_CANT_WAIT;
                bytesRead = 0;
            }
        } __except (EXCEPTION_EXECUTE_HANDLER) {
            status = GetExceptionCode();
            bytesRead = 0;
        }

        ExReleaseResourceLite(&fcb->MainResource);

        if (NT_SUCCESS(status) && syncIo) {
            fileObject->CurrentByteOffset.QuadPart = byteOffset.QuadPart + bytesRead;
        }
    }

Complete:
    Irp->IoStatus.Status = status;
    Irp->IoStatus.Information = NT_SUCCESS(status) ? bytesRead : 0;
    IoCompleteRequest(Irp, IO_NO_INCREMENT);
    FsRtlExitFileSystem();
    if (rundownAcquired) {
        ExReleaseRundownProtection(&vcb->VcbRundown);
    }
    return status;
}

/* ===================== IRP_MJ_QUERY_INFORMATION & IRP_MJ_SET_INFORMATION ===================== */

static NTSTATUS
BtrfsFillFileNameInfo(
    _In_  PBTRFS_FCB             Fcb,
    _Out_ PFILE_NAME_INFORMATION Info,
    _In_  ULONG                  BufferLen,
    _Out_ PULONG                 BytesWritten
    )
{
    ULONG headerLen = FIELD_OFFSET(FILE_NAME_INFORMATION, FileName);
    ULONG nameBytes = Fcb->FullPath.Length;
    ULONG copyBytes;

    if (BufferLen < headerLen) {
        *BytesWritten = 0;
        return STATUS_BUFFER_TOO_SMALL;
    }

    Info->FileNameLength = nameBytes;
    if (BufferLen >= headerLen + nameBytes) {
        if (nameBytes > 0 && Fcb->FullPath.Buffer != NULL) {
            RtlCopyMemory(Info->FileName, Fcb->FullPath.Buffer, nameBytes);
        }
        *BytesWritten = headerLen + nameBytes;
        return STATUS_SUCCESS;
    }

    copyBytes = BufferLen - headerLen;
    if (copyBytes > 0 && Fcb->FullPath.Buffer != NULL) {
        RtlCopyMemory(Info->FileName, Fcb->FullPath.Buffer, copyBytes);
    }
    *BytesWritten = BufferLen;
    return STATUS_BUFFER_OVERFLOW;
}

NTSTATUS
BtrfsDispatchQueryInfo(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    PIO_STACK_LOCATION irpSp = IoGetCurrentIrpStackLocation(Irp);
    PFILE_OBJECT fileObject = irpSp->FileObject;
    PBTRFS_FCB fcb;
    FILE_INFORMATION_CLASS infoClass = irpSp->Parameters.QueryFile.FileInformationClass;
    ULONG bufLen = irpSp->Parameters.QueryFile.Length;
    PVOID buf = Irp->AssociatedIrp.SystemBuffer;
    ULONG written = 0;
    NTSTATUS status = STATUS_SUCCESS;

    if (BTRFS_IS_NON_VOLUME_DEVICE(DeviceObject)) {
        Irp->IoStatus.Status = STATUS_INVALID_DEVICE_REQUEST;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_INVALID_DEVICE_REQUEST;
    }

    fcb = (PBTRFS_FCB)fileObject->FsContext;
    if (fcb == NULL || fcb->Header.NodeTypeCode != BTRFS_NODE_TYPE_FCB || buf == NULL || fcb->Vcb == NULL) {
        Irp->IoStatus.Status = STATUS_INVALID_PARAMETER;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_INVALID_PARAMETER;
    }

    if (!ExAcquireRundownProtection(&fcb->Vcb->VcbRundown)) {
        Irp->IoStatus.Status = STATUS_VOLUME_DISMOUNTED;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_VOLUME_DISMOUNTED;
    }

    FsRtlEnterFileSystem();
    ExAcquireResourceSharedLite(&fcb->MainResource, TRUE);

    switch (infoClass) {
    case FileBasicInformation:
        if (bufLen < sizeof(FILE_BASIC_INFORMATION)) {
            status = STATUS_BUFFER_TOO_SMALL;
        } else {
            PFILE_BASIC_INFORMATION info = (PFILE_BASIC_INFORMATION)buf;
            RtlZeroMemory(info, sizeof(*info));
            info->CreationTime = fcb->CreationTime;
            info->LastAccessTime = fcb->LastAccessTime;
            info->LastWriteTime = fcb->LastWriteTime;
            info->ChangeTime = fcb->ChangeTime;
            info->FileAttributes = fcb->FileAttributes;
            written = sizeof(*info);
        }
        break;

    case FileStandardInformation:
        if (bufLen < sizeof(FILE_STANDARD_INFORMATION)) {
            status = STATUS_BUFFER_TOO_SMALL;
        } else {
            PFILE_STANDARD_INFORMATION info = (PFILE_STANDARD_INFORMATION)buf;
            RtlZeroMemory(info, sizeof(*info));
            info->AllocationSize = fcb->Header.AllocationSize;
            info->EndOfFile = fcb->Header.FileSize;
            info->NumberOfLinks = fcb->Inode.NLink ? fcb->Inode.NLink : 1U;
            info->DeletePending = FALSE;
            info->Directory = fcb->IsDirectory;
            written = sizeof(*info);
        }
        break;

    case FileInternalInformation:
        if (bufLen < sizeof(FILE_INTERNAL_INFORMATION)) {
            status = STATUS_BUFFER_TOO_SMALL;
        } else {
            PFILE_INTERNAL_INFORMATION info = (PFILE_INTERNAL_INFORMATION)buf;
            info->IndexNumber.QuadPart = (LONGLONG)fcb->Ino;
            written = sizeof(*info);
        }
        break;

    case FileEaInformation:
        if (bufLen < sizeof(FILE_EA_INFORMATION)) {
            status = STATUS_BUFFER_TOO_SMALL;
        } else {
            ((PFILE_EA_INFORMATION)buf)->EaSize = 0;
            written = sizeof(FILE_EA_INFORMATION);
        }
        break;

    case FileAccessInformation:
        if (bufLen < sizeof(FILE_ACCESS_INFORMATION)) {
            status = STATUS_BUFFER_TOO_SMALL;
        } else {
            ((PFILE_ACCESS_INFORMATION)buf)->AccessFlags = FILE_GENERIC_READ;
            written = sizeof(FILE_ACCESS_INFORMATION);
        }
        break;

    case FilePositionInformation:
        if (bufLen < sizeof(FILE_POSITION_INFORMATION)) {
            status = STATUS_BUFFER_TOO_SMALL;
        } else {
            ((PFILE_POSITION_INFORMATION)buf)->CurrentByteOffset = fileObject->CurrentByteOffset;
            written = sizeof(FILE_POSITION_INFORMATION);
        }
        break;

    case FileNameInformation:
    case FileNormalizedNameInformation:
        status = BtrfsFillFileNameInfo(fcb, (PFILE_NAME_INFORMATION)buf, bufLen, &written);
        break;

    case FileNetworkOpenInformation:
        if (bufLen < sizeof(FILE_NETWORK_OPEN_INFORMATION)) {
            status = STATUS_BUFFER_TOO_SMALL;
        } else {
            PFILE_NETWORK_OPEN_INFORMATION info = (PFILE_NETWORK_OPEN_INFORMATION)buf;
            RtlZeroMemory(info, sizeof(*info));
            info->CreationTime = fcb->CreationTime;
            info->LastAccessTime = fcb->LastAccessTime;
            info->LastWriteTime = fcb->LastWriteTime;
            info->ChangeTime = fcb->ChangeTime;
            info->AllocationSize = fcb->Header.AllocationSize;
            info->EndOfFile = fcb->Header.FileSize;
            info->FileAttributes = fcb->FileAttributes;
            written = sizeof(*info);
        }
        break;

    case FileAttributeTagInformation:
        if (bufLen < sizeof(FILE_ATTRIBUTE_TAG_INFORMATION)) {
            status = STATUS_BUFFER_TOO_SMALL;
        } else {
            PFILE_ATTRIBUTE_TAG_INFORMATION info = (PFILE_ATTRIBUTE_TAG_INFORMATION)buf;
            info->FileAttributes = fcb->FileAttributes;
            info->ReparseTag = 0;
            written = sizeof(*info);
        }
        break;

    case FileIdInformation:
        if (bufLen < sizeof(FILE_ID_INFORMATION)) {
            status = STATUS_BUFFER_TOO_SMALL;
        } else {
            PFILE_ID_INFORMATION info = (PFILE_ID_INFORMATION)buf;
            RtlZeroMemory(info, sizeof(*info));
            info->VolumeSerialNumber = fcb->Vcb->SerialNumber;
            RtlCopyMemory(info->FileId.Identifier, &fcb->Ino, sizeof(ULONGLONG));
            RtlCopyMemory(info->FileId.Identifier + 8, &fcb->SubvolId, sizeof(ULONGLONG));
            written = sizeof(*info);
        }
        break;

    case FileAllInformation:
        if (bufLen < (ULONG)FIELD_OFFSET(FILE_ALL_INFORMATION, NameInformation)) {
            status = STATUS_BUFFER_TOO_SMALL;
        } else {
            PFILE_ALL_INFORMATION info = (PFILE_ALL_INFORMATION)buf;
            ULONG nameWritten = 0;
            ULONG remLen = bufLen - (ULONG)FIELD_OFFSET(FILE_ALL_INFORMATION, NameInformation);

            RtlZeroMemory(info, (ULONG)FIELD_OFFSET(FILE_ALL_INFORMATION, NameInformation));
            info->BasicInformation.CreationTime = fcb->CreationTime;
            info->BasicInformation.LastAccessTime = fcb->LastAccessTime;
            info->BasicInformation.LastWriteTime = fcb->LastWriteTime;
            info->BasicInformation.ChangeTime = fcb->ChangeTime;
            info->BasicInformation.FileAttributes = fcb->FileAttributes;

            info->StandardInformation.AllocationSize = fcb->Header.AllocationSize;
            info->StandardInformation.EndOfFile = fcb->Header.FileSize;
            info->StandardInformation.NumberOfLinks = fcb->Inode.NLink ? fcb->Inode.NLink : 1U;
            info->StandardInformation.DeletePending = FALSE;
            info->StandardInformation.Directory = fcb->IsDirectory;

            info->InternalInformation.IndexNumber.QuadPart = (LONGLONG)fcb->Ino;
            info->EaInformation.EaSize = 0;
            info->AccessInformation.AccessFlags = FILE_GENERIC_READ;
            info->PositionInformation.CurrentByteOffset = fileObject->CurrentByteOffset;

            status = BtrfsFillFileNameInfo(fcb, &info->NameInformation, remLen, &nameWritten);
            written = FIELD_OFFSET(FILE_ALL_INFORMATION, NameInformation) + nameWritten;
        }
        break;

    case FileStreamInformation:
        if (fcb->IsDirectory || fcb->IsVolumeFcb) {
            status = STATUS_SUCCESS;
            written = 0;
        } else {
            static const WCHAR dataStream[] = L"::$DATA";
            ULONG nameBytes = sizeof(dataStream) - sizeof(WCHAR);
            ULONG needed = FIELD_OFFSET(FILE_STREAM_INFORMATION, StreamName) + nameBytes;
            if (bufLen < needed) {
                status = STATUS_BUFFER_OVERFLOW;
                written = 0;
            } else {
                PFILE_STREAM_INFORMATION info = (PFILE_STREAM_INFORMATION)buf;
                RtlZeroMemory(info, needed);
                info->NextEntryOffset = 0;
                info->StreamNameLength = nameBytes;
                info->StreamSize = fcb->Header.FileSize;
                info->StreamAllocationSize = fcb->Header.AllocationSize;
                RtlCopyMemory(info->StreamName, dataStream, nameBytes);
                written = needed;
            }
        }
        break;

    default:
        status = STATUS_INVALID_PARAMETER;
        written = 0;
        break;
    }

    ExReleaseResourceLite(&fcb->MainResource);
    FsRtlExitFileSystem();
    ExReleaseRundownProtection(&fcb->Vcb->VcbRundown);

    Irp->IoStatus.Status = status;
    Irp->IoStatus.Information = written;
    IoCompleteRequest(Irp, IO_NO_INCREMENT);
    return status;
}

NTSTATUS
BtrfsDispatchSetInfo(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    PIO_STACK_LOCATION irpSp = IoGetCurrentIrpStackLocation(Irp);
    PFILE_OBJECT fileObject = irpSp->FileObject;
    PBTRFS_VCB vcb;
    NTSTATUS status;

    if (BTRFS_IS_NON_VOLUME_DEVICE(DeviceObject)) {
        Irp->IoStatus.Status = STATUS_INVALID_DEVICE_REQUEST;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_INVALID_DEVICE_REQUEST;
    }

    vcb = (PBTRFS_VCB)DeviceObject->DeviceExtension;
    if (vcb == NULL || !ExAcquireRundownProtection(&vcb->VcbRundown)) {
        Irp->IoStatus.Status = STATUS_VOLUME_DISMOUNTED;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_VOLUME_DISMOUNTED;
    }

    if (irpSp->Parameters.SetFile.FileInformationClass == FilePositionInformation) {
        if (irpSp->Parameters.SetFile.Length < sizeof(FILE_POSITION_INFORMATION) ||
            Irp->AssociatedIrp.SystemBuffer == NULL) {
            status = STATUS_INVALID_PARAMETER;
        } else {
            PFILE_POSITION_INFORMATION pos = (PFILE_POSITION_INFORMATION)Irp->AssociatedIrp.SystemBuffer;
            if (pos->CurrentByteOffset.QuadPart < 0) {
                status = STATUS_INVALID_PARAMETER;
            } else {
                fileObject->CurrentByteOffset = pos->CurrentByteOffset;
                status = STATUS_SUCCESS;
            }
        }
    } else {
        status = STATUS_MEDIA_WRITE_PROTECTED;
    }

    ExReleaseRundownProtection(&vcb->VcbRundown);
    Irp->IoStatus.Status = status;
    Irp->IoStatus.Information = 0;
    IoCompleteRequest(Irp, IO_NO_INCREMENT);
    return status;
}

/* ===================== IRP_MJ_QUERY_VOLUME_INFORMATION ===================== */

NTSTATUS
BtrfsDispatchQueryVolumeInfo(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    PIO_STACK_LOCATION irpSp = IoGetCurrentIrpStackLocation(Irp);
    PBTRFS_VCB vcb;
    FS_INFORMATION_CLASS infoClass = irpSp->Parameters.QueryVolume.FsInformationClass;
    ULONG bufLen = irpSp->Parameters.QueryVolume.Length;
    PVOID buf = Irp->AssociatedIrp.SystemBuffer;
    ULONG written = 0;
    NTSTATUS status = STATUS_SUCCESS;

    if (BTRFS_IS_NON_VOLUME_DEVICE(DeviceObject)) {
        Irp->IoStatus.Status = STATUS_INVALID_DEVICE_REQUEST;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_INVALID_DEVICE_REQUEST;
    }

    vcb = (PBTRFS_VCB)DeviceObject->DeviceExtension;
    if (vcb == NULL || buf == NULL) {
        Irp->IoStatus.Status = STATUS_INVALID_PARAMETER;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_INVALID_PARAMETER;
    }

    if (!ExAcquireRundownProtection(&vcb->VcbRundown)) {
        Irp->IoStatus.Status = STATUS_VOLUME_DISMOUNTED;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_VOLUME_DISMOUNTED;
    }

    switch (infoClass) {
    case FileFsVolumeInformation:
        {
            ULONG hdrLen = FIELD_OFFSET(FILE_FS_VOLUME_INFORMATION, VolumeLabel);
            ULONG labelBytes = vcb->VolumeLabel.Length;
            if (bufLen < hdrLen) {
                status = STATUS_BUFFER_TOO_SMALL;
            } else {
                PFILE_FS_VOLUME_INFORMATION info = (PFILE_FS_VOLUME_INFORMATION)buf;
                ULONG copyBytes = labelBytes;
                RtlZeroMemory(info, hdrLen);
                info->VolumeCreationTime.QuadPart = 0;
                info->VolumeSerialNumber = vcb->SerialNumber;
                info->VolumeLabelLength = labelBytes;
                info->SupportsObjects = FALSE;
                if (hdrLen + copyBytes > bufLen) {
                    copyBytes = bufLen - hdrLen;
                    status = STATUS_BUFFER_OVERFLOW;
                }
                if (copyBytes > 0 && vcb->VolumeLabel.Buffer != NULL) {
                    RtlCopyMemory(info->VolumeLabel, vcb->VolumeLabel.Buffer, copyBytes);
                }
                written = hdrLen + copyBytes;
            }
        }
        break;

    case FileFsLabelInformation:
        {
            ULONG hdrLen = FIELD_OFFSET(FILE_FS_LABEL_INFORMATION, VolumeLabel);
            ULONG labelBytes = vcb->VolumeLabel.Length;
            if (bufLen < hdrLen) {
                status = STATUS_BUFFER_TOO_SMALL;
            } else {
                PFILE_FS_LABEL_INFORMATION info = (PFILE_FS_LABEL_INFORMATION)buf;
                ULONG copyBytes = labelBytes;
                info->VolumeLabelLength = labelBytes;
                if (hdrLen + copyBytes > bufLen) {
                    copyBytes = bufLen - hdrLen;
                    status = STATUS_BUFFER_OVERFLOW;
                }
                if (copyBytes > 0 && vcb->VolumeLabel.Buffer != NULL) {
                    RtlCopyMemory(info->VolumeLabel, vcb->VolumeLabel.Buffer, copyBytes);
                }
                written = hdrLen + copyBytes;
            }
        }
        break;

    case FileFsAttributeInformation:
        {
            static const WCHAR fsNameBtrfs[] = L"Btrfs";
            static const WCHAR fsNameRefs[] = L"ReFS";
            const WCHAR* fsName = (vcb->DevDriveMode == BTRFSKM_DEVDRV_MODE_REFS_ATTR) ? fsNameRefs : fsNameBtrfs;
            ULONG fsNameBytes = (vcb->DevDriveMode == BTRFSKM_DEVDRV_MODE_REFS_ATTR)
                ? (ULONG)(sizeof(fsNameRefs) - sizeof(WCHAR))
                : (ULONG)(sizeof(fsNameBtrfs) - sizeof(WCHAR));
            ULONG hdrLen = FIELD_OFFSET(FILE_FS_ATTRIBUTE_INFORMATION, FileSystemName);
            if (bufLen < hdrLen) {
                status = STATUS_BUFFER_TOO_SMALL;
            } else {
                PFILE_FS_ATTRIBUTE_INFORMATION info = (PFILE_FS_ATTRIBUTE_INFORMATION)buf;
                ULONG copyBytes = fsNameBytes;
                ULONG fsAttrs =
                    FILE_CASE_SENSITIVE_SEARCH |
                    FILE_CASE_PRESERVED_NAMES |
                    FILE_UNICODE_ON_DISK;
                if (vcb->DevDriveMode != 3U) {
                    fsAttrs |= FILE_READ_ONLY_VOLUME;
                }
                info->FileSystemAttributes = fsAttrs;
                info->MaximumComponentNameLength = 255;
                info->FileSystemNameLength = fsNameBytes;
                if (hdrLen + copyBytes > bufLen) {
                    copyBytes = bufLen - hdrLen;
                    status = STATUS_BUFFER_OVERFLOW;
                }
                RtlCopyMemory(info->FileSystemName, fsName, copyBytes);
                written = hdrLen + copyBytes;
            }
        }
        break;

    case FileFsSizeInformation:
        if (bufLen < sizeof(FILE_FS_SIZE_INFORMATION)) {
            status = STATUS_BUFFER_TOO_SMALL;
        } else {
            PFILE_FS_SIZE_INFORMATION info = (PFILE_FS_SIZE_INFORMATION)buf;
            ULONGLONG totalUnits = vcb->TotalBytes / vcb->SectorSize;
            ULONGLONG usedUnits = vcb->BytesUsed / vcb->SectorSize;
            info->TotalAllocationUnits.QuadPart = (LONGLONG)totalUnits;
            info->AvailableAllocationUnits.QuadPart = (LONGLONG)((totalUnits > usedUnits) ? (totalUnits - usedUnits) : 0ULL);
            info->SectorsPerAllocationUnit = 1;
            info->BytesPerSector = vcb->SectorSize;
            written = sizeof(*info);
        }
        break;

    case FileFsFullSizeInformation:
        if (bufLen < sizeof(FILE_FS_FULL_SIZE_INFORMATION)) {
            status = STATUS_BUFFER_TOO_SMALL;
        } else {
            PFILE_FS_FULL_SIZE_INFORMATION info = (PFILE_FS_FULL_SIZE_INFORMATION)buf;
            ULONGLONG totalUnits = vcb->TotalBytes / vcb->SectorSize;
            ULONGLONG usedUnits = vcb->BytesUsed / vcb->SectorSize;
            ULONGLONG avail = (totalUnits > usedUnits) ? (totalUnits - usedUnits) : 0ULL;
            info->TotalAllocationUnits.QuadPart = (LONGLONG)totalUnits;
            info->CallerAvailableAllocationUnits.QuadPart = (LONGLONG)avail;
            info->ActualAvailableAllocationUnits.QuadPart = (LONGLONG)avail;
            info->SectorsPerAllocationUnit = 1;
            info->BytesPerSector = vcb->SectorSize;
            written = sizeof(*info);
        }
        break;

    case FileFsDeviceInformation:
        if (bufLen < sizeof(FILE_FS_DEVICE_INFORMATION)) {
            status = STATUS_BUFFER_TOO_SMALL;
        } else {
            PFILE_FS_DEVICE_INFORMATION info = (PFILE_FS_DEVICE_INFORMATION)buf;
            info->DeviceType = FILE_DEVICE_DISK;
            info->Characteristics = FILE_READ_ONLY_DEVICE |
                (vcb->TargetDeviceObject->Characteristics & FILE_REMOVABLE_MEDIA);
            written = sizeof(*info);
        }
        break;

    case FileFsSectorSizeInformation:
        if (bufLen < sizeof(FILE_FS_SECTOR_SIZE_INFORMATION)) {
            status = STATUS_BUFFER_TOO_SMALL;
        } else {
            PFILE_FS_SECTOR_SIZE_INFORMATION info = (PFILE_FS_SECTOR_SIZE_INFORMATION)buf;
            RtlZeroMemory(info, sizeof(*info));
            info->LogicalBytesPerSector = vcb->DeviceSectorSize;
            info->PhysicalBytesPerSectorForAtomicity = vcb->SectorSize;
            info->PhysicalBytesPerSectorForPerformance = vcb->SectorSize;
            info->FileSystemEffectivePhysicalBytesPerSectorForAtomicity = vcb->SectorSize;
            info->Flags = SSINFO_FLAGS_ALIGNED_DEVICE | SSINFO_FLAGS_PARTITION_ALIGNED_ON_DEVICE;
            written = sizeof(*info);
        }
        break;

    case (FS_INFORMATION_CLASS)BTRFS_FILE_FS_GUID_INFORMATION_CLASS:
        if (bufLen < sizeof(BTRFS_FILE_FS_GUID_INFORMATION)) {
            status = STATUS_BUFFER_TOO_SMALL;
        } else {
            PBTRFS_FILE_FS_GUID_INFORMATION info = (PBTRFS_FILE_FS_GUID_INFORMATION)buf;
            RtlCopyMemory(&info->FsGuid, vcb->Fsid, 16);
            written = sizeof(*info);
        }
        break;

    default:
        status = STATUS_INVALID_PARAMETER;
        written = 0;
        break;
    }

    BtrfsRecordTelemetry(
        BTRFSKM_EVT_QUERY_VOL_INFO,
        (ULONG)infoClass,
        (ULONG)Irp->RequestorMode,
        bufLen,
        vcb->DevDriveMode,
        written,
        status);

    ExReleaseRundownProtection(&vcb->VcbRundown);
    Irp->IoStatus.Status = status;
    Irp->IoStatus.Information = written;
    IoCompleteRequest(Irp, IO_NO_INCREMENT);
    return status;
}

/* ===================== IRP_MJ_DIRECTORY_CONTROL ===================== */

static ULONG
BtrfsDirEntryBaseSize(FILE_INFORMATION_CLASS InfoClass)
{
    switch (InfoClass) {
    case FileDirectoryInformation:       return FIELD_OFFSET(FILE_DIRECTORY_INFORMATION, FileName);
    case FileFullDirectoryInformation:   return FIELD_OFFSET(FILE_FULL_DIR_INFORMATION, FileName);
    case FileBothDirectoryInformation:   return FIELD_OFFSET(FILE_BOTH_DIR_INFORMATION, FileName);
    case FileNamesInformation:           return FIELD_OFFSET(FILE_NAMES_INFORMATION, FileName);
    case FileIdBothDirectoryInformation: return FIELD_OFFSET(FILE_ID_BOTH_DIR_INFORMATION, FileName);
    case FileIdFullDirectoryInformation: return FIELD_OFFSET(FILE_ID_FULL_DIR_INFORMATION, FileName);
    default: return 0;
    }
}

static VOID
BtrfsWriteDirEntryRecord(
    _In_ FILE_INFORMATION_CLASS     InfoClass,
    _Out_writes_bytes_(RecordSize) PUCHAR Dst,
    _In_ ULONG                      RecordSize,
    _In_ ULONG                      FileIndex,
    _In_ const BTRFS_DIR_ENUM_ITEM* Entry,
    _In_ ULONG                      SectorSize
    )
{
    ULONGLONG allocSize = (Entry->FileAttributes & FILE_ATTRIBUTE_DIRECTORY)
        ? 0ULL
        : ((Entry->Size + SectorSize - 1ULL) & ~((ULONGLONG)SectorSize - 1ULL));

    RtlZeroMemory(Dst, RecordSize);

    switch (InfoClass) {
    case FileDirectoryInformation:
        {
            PFILE_DIRECTORY_INFORMATION r = (PFILE_DIRECTORY_INFORMATION)Dst;
            r->FileIndex = FileIndex;
            r->CreationTime = Entry->CreationTime;
            r->LastAccessTime = Entry->LastAccessTime;
            r->LastWriteTime = Entry->LastWriteTime;
            r->ChangeTime = Entry->ChangeTime;
            r->EndOfFile.QuadPart = (LONGLONG)Entry->Size;
            r->AllocationSize.QuadPart = (LONGLONG)allocSize;
            r->FileAttributes = Entry->FileAttributes;
            r->FileNameLength = Entry->Name.Length;
            RtlCopyMemory(r->FileName, Entry->Name.Buffer, Entry->Name.Length);
        }
        break;

    case FileFullDirectoryInformation:
        {
            PFILE_FULL_DIR_INFORMATION r = (PFILE_FULL_DIR_INFORMATION)Dst;
            r->FileIndex = FileIndex;
            r->CreationTime = Entry->CreationTime;
            r->LastAccessTime = Entry->LastAccessTime;
            r->LastWriteTime = Entry->LastWriteTime;
            r->ChangeTime = Entry->ChangeTime;
            r->EndOfFile.QuadPart = (LONGLONG)Entry->Size;
            r->AllocationSize.QuadPart = (LONGLONG)allocSize;
            r->FileAttributes = Entry->FileAttributes;
            r->FileNameLength = Entry->Name.Length;
            r->EaSize = 0;
            RtlCopyMemory(r->FileName, Entry->Name.Buffer, Entry->Name.Length);
        }
        break;

    case FileBothDirectoryInformation:
        {
            PFILE_BOTH_DIR_INFORMATION r = (PFILE_BOTH_DIR_INFORMATION)Dst;
            r->FileIndex = FileIndex;
            r->CreationTime = Entry->CreationTime;
            r->LastAccessTime = Entry->LastAccessTime;
            r->LastWriteTime = Entry->LastWriteTime;
            r->ChangeTime = Entry->ChangeTime;
            r->EndOfFile.QuadPart = (LONGLONG)Entry->Size;
            r->AllocationSize.QuadPart = (LONGLONG)allocSize;
            r->FileAttributes = Entry->FileAttributes;
            r->FileNameLength = Entry->Name.Length;
            r->EaSize = 0;
            r->ShortNameLength = 0;
            RtlCopyMemory(r->FileName, Entry->Name.Buffer, Entry->Name.Length);
        }
        break;

    case FileNamesInformation:
        {
            PFILE_NAMES_INFORMATION r = (PFILE_NAMES_INFORMATION)Dst;
            r->FileIndex = FileIndex;
            r->FileNameLength = Entry->Name.Length;
            RtlCopyMemory(r->FileName, Entry->Name.Buffer, Entry->Name.Length);
        }
        break;

    case FileIdBothDirectoryInformation:
        {
            PFILE_ID_BOTH_DIR_INFORMATION r = (PFILE_ID_BOTH_DIR_INFORMATION)Dst;
            r->FileIndex = FileIndex;
            r->CreationTime = Entry->CreationTime;
            r->LastAccessTime = Entry->LastAccessTime;
            r->LastWriteTime = Entry->LastWriteTime;
            r->ChangeTime = Entry->ChangeTime;
            r->EndOfFile.QuadPart = (LONGLONG)Entry->Size;
            r->AllocationSize.QuadPart = (LONGLONG)allocSize;
            r->FileAttributes = Entry->FileAttributes;
            r->FileNameLength = Entry->Name.Length;
            r->EaSize = 0;
            r->ShortNameLength = 0;
            r->FileId.QuadPart = (LONGLONG)Entry->Ino;
            RtlCopyMemory(r->FileName, Entry->Name.Buffer, Entry->Name.Length);
        }
        break;

    case FileIdFullDirectoryInformation:
        {
            PFILE_ID_FULL_DIR_INFORMATION r = (PFILE_ID_FULL_DIR_INFORMATION)Dst;
            r->FileIndex = FileIndex;
            r->CreationTime = Entry->CreationTime;
            r->LastAccessTime = Entry->LastAccessTime;
            r->LastWriteTime = Entry->LastWriteTime;
            r->ChangeTime = Entry->ChangeTime;
            r->EndOfFile.QuadPart = (LONGLONG)Entry->Size;
            r->AllocationSize.QuadPart = (LONGLONG)allocSize;
            r->FileAttributes = Entry->FileAttributes;
            r->FileNameLength = Entry->Name.Length;
            r->EaSize = 0;
            r->FileId.QuadPart = (LONGLONG)Entry->Ino;
            RtlCopyMemory(r->FileName, Entry->Name.Buffer, Entry->Name.Length);
        }
        break;

    default:
        break;
    }
}

/*
 * SEH-protected directory pattern match.
 * WDK documents that FsRtlIsNameInExpression may raise STATUS_NO_MEMORY under
 * memory pressure; catching it ensures exceptions never escape IRP dispatch.
 */
static NTSTATUS
BtrfsMatchDirPatternSafe(
    _In_  PBTRFS_CCB       Ccb,
    _In_  PCUNICODE_STRING Candidate,
    _Out_ PBOOLEAN         Matched
    )
{
    NTSTATUS st = STATUS_SUCCESS;
    BOOLEAN res = FALSE;

    *Matched = FALSE;

    if (Ccb->SearchPattern.Length == 0 ||
        (Ccb->SearchPattern.Length == sizeof(WCHAR) && Ccb->SearchPattern.Buffer[0] == L'*')) {
        *Matched = TRUE;
        return STATUS_SUCCESS;
    }

    __try {
        if (Ccb->HasWildCard) {
            res = FsRtlIsNameInExpression(&Ccb->SearchPattern, (PUNICODE_STRING)Candidate, TRUE, NULL);
        } else {
            res = RtlEqualUnicodeString(&Ccb->SearchPattern, Candidate, TRUE);
        }
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        st = GetExceptionCode();
        res = FALSE;
    }

    *Matched = res;
    return st;
}

typedef struct _DIR_EMIT_CTX {
    PBTRFS_VCB             Vcb;
    PBTRFS_CCB             Ccb;
    FILE_INFORMATION_CLASS InfoClass;
    ULONG                  BaseSize;
    PUCHAR                 OutBuf;
    ULONG                  BufLen;
    ULONG                  OutPos;
    ULONG                  PrevEntryPos;
    ULONG                  Emitted;
    BOOLEAN                ReturnSingle;
    BOOLEAN                BufferOverflow;
    BOOLEAN                ReachedEndOfStream;
    ULONGLONG              NextDirIndex;
    NTSTATUS               Status;
} DIR_EMIT_CTX;

static NTSTATUS
BtrfsTryEmitDirEntry(
    _Inout_ DIR_EMIT_CTX*            Ctx,
    _In_    ULONG                    FileIndex,
    _In_    const BTRFS_DIR_ENUM_ITEM* Entry,
    _Out_   PBOOLEAN                 EmittedOut
    )
{
    ULONG recSize;
    ULONG alignedSize;

    *EmittedOut = FALSE;
    if (Entry->Name.Length > 65500U || Ctx->BaseSize > MAXULONG - Entry->Name.Length) {
        return STATUS_DISK_CORRUPT_ERROR;
    }
    recSize = Ctx->BaseSize + Entry->Name.Length;
    alignedSize = (recSize + 7U) & ~7U;

    if (recSize > Ctx->BufLen || Ctx->OutPos > Ctx->BufLen - recSize) {
        if (Ctx->Emitted == 0) {
            Ctx->BufferOverflow = TRUE;
            return STATUS_BUFFER_OVERFLOW;
        }
        return STATUS_SUCCESS;
    }

    __try {
        if (Ctx->Emitted > 0) {
            *(PULONG)(Ctx->OutBuf + Ctx->PrevEntryPos) = Ctx->OutPos - Ctx->PrevEntryPos;
        }
        BtrfsWriteDirEntryRecord(Ctx->InfoClass, Ctx->OutBuf + Ctx->OutPos, recSize, FileIndex, Entry, Ctx->Vcb->SectorSize);
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return GetExceptionCode();
    }

    Ctx->PrevEntryPos = Ctx->OutPos;
    Ctx->OutPos += (alignedSize <= Ctx->BufLen && Ctx->OutPos <= Ctx->BufLen - alignedSize)
        ? alignedSize
        : recSize;
    Ctx->Emitted++;
    *EmittedOut = TRUE;
    return STATUS_SUCCESS;
}

static NTSTATUS
BtrfsDirStreamEmitCb(
    _In_     const BTRFS_DIR_ENUM_ITEM* Item,
    _In_opt_ PVOID                      Context,
    _Out_    PBOOLEAN                   StopScan
    )
{
    DIR_EMIT_CTX* ctx = (DIR_EMIT_CTX*)Context;
    BOOLEAN matched = FALSE;
    BOOLEAN didEmit = FALSE;
    NTSTATUS st;

    *StopScan = FALSE;

    st = BtrfsMatchDirPatternSafe(ctx->Ccb, &Item->Name, &matched);
    if (!NT_SUCCESS(st)) {
        ctx->Status = st;
        *StopScan = TRUE;
        return st;
    }

    if (!matched) {
        if (Item->DirIndex == MAXULONGLONG) {
            ctx->ReachedEndOfStream = TRUE;
        } else {
            ctx->NextDirIndex = Item->DirIndex + 1ULL;
        }
        return STATUS_SUCCESS;
    }

    st = BtrfsTryEmitDirEntry(ctx, (ULONG)Item->DirIndex, Item, &didEmit);
    if (!NT_SUCCESS(st)) {
        ctx->Status = st;
        *StopScan = TRUE;
        return st;
    }

    if (!didEmit) {
        /* Buffer full after at least 1 entry: do NOT advance NextDirIndex */
        *StopScan = TRUE;
        return STATUS_SUCCESS;
    }

    /* Advance cursor only AFTER entry was successfully written to output buffer */
    if (Item->DirIndex == MAXULONGLONG) {
        ctx->ReachedEndOfStream = TRUE;
    } else {
        ctx->NextDirIndex = Item->DirIndex + 1ULL;
    }

    if (ctx->ReturnSingle) {
        *StopScan = TRUE;
    }
    return STATUS_SUCCESS;
}

static NTSTATUS
BtrfsQueryDirectory(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    PIO_STACK_LOCATION irpSp = IoGetCurrentIrpStackLocation(Irp);
    PFILE_OBJECT fileObject = irpSp->FileObject;
    PBTRFS_VCB vcb = (PBTRFS_VCB)DeviceObject->DeviceExtension;
    PBTRFS_FCB fcb = (PBTRFS_FCB)fileObject->FsContext;
    PBTRFS_CCB ccb = (PBTRFS_CCB)fileObject->FsContext2;
    FILE_INFORMATION_CLASS infoClass = irpSp->Parameters.QueryDirectory.FileInformationClass;
    ULONG bufLen = irpSp->Parameters.QueryDirectory.Length;
    PUNICODE_STRING fileNameParam = irpSp->Parameters.QueryDirectory.FileName;
    BOOLEAN restartScan = BooleanFlagOn(irpSp->Flags, SL_RESTART_SCAN);
    BOOLEAN returnSingle = BooleanFlagOn(irpSp->Flags, SL_RETURN_SINGLE_ENTRY);
    BOOLEAN indexSpecified = BooleanFlagOn(irpSp->Flags, SL_INDEX_SPECIFIED);
    ULONG baseSize;
    PUCHAR outBuf;
    BOOLEAN firstQuery = FALSE;
    BOOLEAN isRootDir;
    DIR_EMIT_CTX emitCtx;
    NTSTATUS status = STATUS_SUCCESS;

    if (vcb == NULL || fcb == NULL || ccb == NULL || !fcb->IsDirectory) {
        return STATUS_INVALID_PARAMETER;
    }

    baseSize = BtrfsDirEntryBaseSize(infoClass);
    if (baseSize == 0) {
        return STATUS_INVALID_INFO_CLASS;
    }

    outBuf = (PUCHAR)BtrfsGetIrpBuffer(Irp);
    if (outBuf == NULL || bufLen == 0) {
        return STATUS_BUFFER_TOO_SMALL;
    }

    isRootDir = (fcb == vcb->RootFcb);

    RtlZeroMemory(&emitCtx, sizeof(emitCtx));
    emitCtx.Vcb = vcb;
    emitCtx.Ccb = ccb;
    emitCtx.InfoClass = infoClass;
    emitCtx.BaseSize = baseSize;
    emitCtx.OutBuf = outBuf;
    emitCtx.BufLen = bufLen;
    emitCtx.ReturnSingle = returnSingle;
    emitCtx.Status = STATUS_SUCCESS;

    ExAcquireResourceExclusiveLite(&ccb->DirLock, TRUE);
    __try {
        if (!ccb->DirQueryStarted) {
            UNICODE_STRING newPattern;
            BOOLEAN newHasWild = TRUE;
            BOOLEAN newExactMode = FALSE;

            RtlInitEmptyUnicodeString(&newPattern, NULL, 0);

            if (fileNameParam != NULL && fileNameParam->Length > 0) {
                PWCHAR upBuf;
                if (fileNameParam->Length > BTRFS_MAX_SEARCH_PATTERN_BYTES ||
                    fileNameParam->Buffer == NULL) {
                    status = STATUS_INVALID_PARAMETER;
                    __leave;
                }
                /* Allocate bounded pattern in PagedPool (directory queries run at PASSIVE_LEVEL) */
                upBuf = (PWCHAR)ExAllocatePool2(POOL_FLAG_PAGED, (SIZE_T)fileNameParam->Length + sizeof(WCHAR), BTRFS_TAG_STR);
                if (upBuf == NULL) {
                    status = STATUS_INSUFFICIENT_RESOURCES;
                    __leave;
                }
                newPattern.Buffer = upBuf;
                newPattern.Length = fileNameParam->Length;
                newPattern.MaximumLength = fileNameParam->Length + sizeof(WCHAR);

                __try {
                    RtlUpcaseUnicodeString(&newPattern, fileNameParam, FALSE);
                    newPattern.Buffer[newPattern.Length / sizeof(WCHAR)] = L'\0';
                    newHasWild = FsRtlDoesNameContainWildCards(&newPattern);
                } __except (EXCEPTION_EXECUTE_HANDLER) {
                    status = GetExceptionCode();
                }

                if (!NT_SUCCESS(status)) {
                    ExFreePoolWithTag(newPattern.Buffer, BTRFS_TAG_STR);
                    __leave;
                }

                if (!newHasWild &&
                    !(newPattern.Length == sizeof(WCHAR) && newPattern.Buffer[0] == L'.') &&
                    !(newPattern.Length == 2 * sizeof(WCHAR) && newPattern.Buffer[0] == L'.' && newPattern.Buffer[1] == L'.')) {
                    newExactMode = TRUE;
                }
            } else {
                PWCHAR star = (PWCHAR)ExAllocatePool2(POOL_FLAG_PAGED, 2 * sizeof(WCHAR), BTRFS_TAG_STR);
                if (star == NULL) {
                    status = STATUS_INSUFFICIENT_RESOURCES;
                    __leave;
                }
                star[0] = L'*';
                star[1] = L'\0';
                newPattern.Buffer = star;
                newPattern.Length = sizeof(WCHAR);
                newPattern.MaximumLength = 2 * sizeof(WCHAR);
                newHasWild = TRUE;
                newExactMode = FALSE;
            }

            /* Initialization succeeded: commit pattern and initial cursor atomically */
            if (ccb->SearchPattern.Buffer != NULL) {
                ExFreePoolWithTag(ccb->SearchPattern.Buffer, BTRFS_TAG_STR);
            }
            ccb->SearchPattern = newPattern;
            ccb->HasWildCard = newHasWild;
            ccb->ExactLookupMode = newExactMode;
            ccb->DirPhase = (isRootDir || newExactMode) ? 2U : 0U;
            ccb->NextBtrfsDirIndex = 0ULL;
            ccb->DirQueryStarted = TRUE;
            firstQuery = TRUE;
        } else if (restartScan) {
            ccb->DirPhase = (isRootDir || ccb->ExactLookupMode) ? 2U : 0U;
            ccb->NextBtrfsDirIndex = 0ULL;
        } else if (indexSpecified) {
            ULONG reqIdx = irpSp->Parameters.QueryDirectory.FileIndex;
            if (isRootDir || ccb->ExactLookupMode) {
                ccb->DirPhase = 2U;
                ccb->NextBtrfsDirIndex = (ULONGLONG)reqIdx;
            } else if (reqIdx < 2U) {
                ccb->DirPhase = reqIdx;
                ccb->NextBtrfsDirIndex = 0ULL;
            } else {
                ccb->DirPhase = 2U;
                ccb->NextBtrfsDirIndex = (ULONGLONG)reqIdx;
            }
        }

        /* Phase 0 ('.') and Phase 1 ('..') for non-root directories */
        while (ccb->DirPhase < 2U && !isRootDir) {
            static WCHAR dotName[] = L".";
            static WCHAR dotDotName[] = L"..";
            BTRFS_DIR_ENUM_ITEM dotItem;
            BOOLEAN matched = FALSE;
            BOOLEAN didEmit = FALSE;

            RtlZeroMemory(&dotItem, sizeof(dotItem));
            dotItem.Ino = fcb->Ino;
            dotItem.SubvolId = fcb->SubvolId;
            dotItem.FileAttributes = FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_READONLY;
            dotItem.CreationTime = fcb->CreationTime;
            dotItem.LastAccessTime = fcb->LastAccessTime;
            dotItem.LastWriteTime = fcb->LastWriteTime;
            dotItem.ChangeTime = fcb->ChangeTime;
            if (ccb->DirPhase == 0U) {
                dotItem.Name.Buffer = dotName;
                dotItem.Name.Length = sizeof(WCHAR);
                dotItem.Name.MaximumLength = sizeof(dotName);
            } else {
                dotItem.Name.Buffer = dotDotName;
                dotItem.Name.Length = 2 * sizeof(WCHAR);
                dotItem.Name.MaximumLength = sizeof(dotDotName);
            }

            status = BtrfsMatchDirPatternSafe(ccb, &dotItem.Name, &matched);
            if (!NT_SUCCESS(status)) {
                __leave;
            }
            if (!matched) {
                ccb->DirPhase++;
                continue;
            }

            status = BtrfsTryEmitDirEntry(&emitCtx, ccb->DirPhase, &dotItem, &didEmit);
            if (!NT_SUCCESS(status)) {
                __leave;
            }
            if (!didEmit) {
                __leave;
            }
            ccb->DirPhase++;
            if (returnSingle) {
                __leave;
            }
        }

        /* Phase 2: exact lookup or streaming Btrfs DIR_INDEX scan */
        if (ccb->DirPhase == 2U) {
            if (ccb->ExactLookupMode) {
                ULONGLONG childSubvol = 0, childIno = 0;
                UNICODE_STRING actualName;
                BTRFS_INODE_ITEM inode;
                BTRFS_DIR_ENUM_ITEM single;
                BOOLEAN didEmit = FALSE;
                NTSTATUS lkupSt;

                RtlInitEmptyUnicodeString(&actualName, NULL, 0);
                lkupSt = BtrfsLookupComponentInDir(vcb, fcb->SubvolId, fcb->Ino, &ccb->SearchPattern, &childSubvol, &childIno, &actualName);
                if (lkupSt == STATUS_OBJECT_NAME_NOT_FOUND) {
                    ccb->DirPhase = 3U;
                } else if (!NT_SUCCESS(lkupSt)) {
                    status = lkupSt;
                    __leave;
                } else {
                    lkupSt = BtrfsReadInode(vcb, childSubvol, childIno, &inode);
                    if (!NT_SUCCESS(lkupSt)) {
                        if (actualName.Buffer != NULL) ExFreePoolWithTag(actualName.Buffer, BTRFS_TAG_STR);
                        status = lkupSt;
                        __leave;
                    }
                    RtlZeroMemory(&single, sizeof(single));
                    single.Ino = childIno;
                    single.SubvolId = childSubvol;
                    single.DirIndex = 2;
                    single.Size = ((inode.Mode & BTRFS_MODE_TYPE_MASK) == BTRFS_MODE_DIR) ? 0ULL : inode.Size;
                    single.NBytes = inode.NBytes;
                    single.FileAttributes = BtrfsModeToWinAttributes(inode.Mode);
                    single.CreationTime = BtrfsTimespecToFileTime(inode.OTime.Sec ? &inode.OTime : &inode.CTime);
                    single.LastAccessTime = BtrfsTimespecToFileTime(&inode.ATime);
                    single.LastWriteTime = BtrfsTimespecToFileTime(&inode.MTime);
                    single.ChangeTime = BtrfsTimespecToFileTime(&inode.CTime);
                    single.Name = actualName;

                    status = BtrfsTryEmitDirEntry(&emitCtx, 2U, &single, &didEmit);
                    if (actualName.Buffer != NULL) {
                        ExFreePoolWithTag(actualName.Buffer, BTRFS_TAG_STR);
                    }
                    if (!NT_SUCCESS(status)) {
                        __leave;
                    }
                    if (didEmit) {
                        ccb->DirPhase = 3U;
                    }
                }
            } else {
                NTSTATUS scanSt;
                emitCtx.NextDirIndex = ccb->NextBtrfsDirIndex;
                emitCtx.ReachedEndOfStream = FALSE;

                scanSt = BtrfsStreamDirectoryEntries(vcb, fcb, ccb->NextBtrfsDirIndex, BtrfsDirStreamEmitCb, &emitCtx);
                if (!NT_SUCCESS(emitCtx.Status)) {
                    status = emitCtx.Status;
                    __leave;
                }
                if (!NT_SUCCESS(scanSt)) {
                    status = scanSt;
                    __leave;
                }

                /* Update cursor from streaming progress */
                ccb->NextBtrfsDirIndex = emitCtx.NextDirIndex;
                if (emitCtx.ReachedEndOfStream || (emitCtx.Emitted == 0 && !emitCtx.BufferOverflow)) {
                    ccb->DirPhase = 3U;
                }
            }
        }
    } __finally {
        ExReleaseResourceLite(&ccb->DirLock);
    }

    if (!NT_SUCCESS(status)) {
        Irp->IoStatus.Information = 0;
        return status;
    }

    if (emitCtx.Emitted == 0) {
        Irp->IoStatus.Information = 0;
        return firstQuery ? STATUS_NO_SUCH_FILE : STATUS_NO_MORE_FILES;
    }

    Irp->IoStatus.Information = emitCtx.OutPos;
    return STATUS_SUCCESS;
}

NTSTATUS
BtrfsDispatchDirectoryControl(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    PIO_STACK_LOCATION irpSp = IoGetCurrentIrpStackLocation(Irp);
    PBTRFS_VCB vcb;
    NTSTATUS status;

    if (BTRFS_IS_NON_VOLUME_DEVICE(DeviceObject)) {
        Irp->IoStatus.Status = STATUS_INVALID_DEVICE_REQUEST;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_INVALID_DEVICE_REQUEST;
    }

    vcb = (PBTRFS_VCB)DeviceObject->DeviceExtension;
    if (vcb == NULL || !ExAcquireRundownProtection(&vcb->VcbRundown)) {
        Irp->IoStatus.Status = STATUS_VOLUME_DISMOUNTED;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_VOLUME_DISMOUNTED;
    }

    FsRtlEnterFileSystem();

    switch (irpSp->MinorFunction) {
    case IRP_MN_QUERY_DIRECTORY:
        status = BtrfsQueryDirectory(DeviceObject, Irp);
        break;
    case IRP_MN_NOTIFY_CHANGE_DIRECTORY:
        status = STATUS_NOT_SUPPORTED;
        Irp->IoStatus.Information = 0;
        break;
    default:
        status = STATUS_INVALID_DEVICE_REQUEST;
        Irp->IoStatus.Information = 0;
        break;
    }

    Irp->IoStatus.Status = status;
    IoCompleteRequest(Irp, IO_NO_INCREMENT);
    FsRtlExitFileSystem();
    ExReleaseRundownProtection(&vcb->VcbRundown);
    return status;
}

/* ===================== Lock Control, Flush, Read-Only Reject, Not Supported ===================== */

NTSTATUS
BtrfsDispatchLockControl(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    PIO_STACK_LOCATION irpSp = IoGetCurrentIrpStackLocation(Irp);
    PBTRFS_VCB vcb;
    PBTRFS_FCB fcb;
    NTSTATUS status;

    if (BTRFS_IS_NON_VOLUME_DEVICE(DeviceObject)) {
        Irp->IoStatus.Status = STATUS_INVALID_DEVICE_REQUEST;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_INVALID_DEVICE_REQUEST;
    }

    vcb = (PBTRFS_VCB)DeviceObject->DeviceExtension;
    fcb = (PBTRFS_FCB)irpSp->FileObject->FsContext;
    if (vcb == NULL || fcb == NULL || fcb->Header.NodeTypeCode != BTRFS_NODE_TYPE_FCB ||
        fcb->IsDirectory || fcb->IsVolumeFcb) {
        Irp->IoStatus.Status = STATUS_INVALID_PARAMETER;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_INVALID_PARAMETER;
    }

    if (!ExAcquireRundownProtection(&vcb->VcbRundown)) {
        Irp->IoStatus.Status = STATUS_VOLUME_DISMOUNTED;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_VOLUME_DISMOUNTED;
    }

    FsRtlEnterFileSystem();
    /* Keep FCB alive across FsRtlProcessFileLock (which completes the IRP itself) */
    BtrfsReferenceFcb(fcb);
    status = FsRtlProcessFileLock(&fcb->FileLock, Irp, NULL);

    ExAcquireResourceExclusiveLite(&fcb->MainResource, TRUE);
    fcb->Header.IsFastIoPossible = FsRtlAreThereCurrentFileLocks(&fcb->FileLock)
        ? FastIoIsQuestionable
        : FastIoIsPossible;
    ExReleaseResourceLite(&fcb->MainResource);

    BtrfsDereferenceFcb(fcb, FALSE);
    FsRtlExitFileSystem();
    ExReleaseRundownProtection(&vcb->VcbRundown);
    return status;
}

NTSTATUS
BtrfsDispatchFlush(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    UNREFERENCED_PARAMETER(DeviceObject);
    Irp->IoStatus.Status = STATUS_SUCCESS;
    Irp->IoStatus.Information = 0;
    IoCompleteRequest(Irp, IO_NO_INCREMENT);
    return STATUS_SUCCESS;
}

NTSTATUS
BtrfsDispatchReadOnlyReject(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    UNREFERENCED_PARAMETER(DeviceObject);
    Irp->IoStatus.Status = STATUS_MEDIA_WRITE_PROTECTED;
    Irp->IoStatus.Information = 0;
    IoCompleteRequest(Irp, IO_NO_INCREMENT);
    return STATUS_MEDIA_WRITE_PROTECTED;
}

NTSTATUS
BtrfsDispatchNotSupported(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    UNREFERENCED_PARAMETER(DeviceObject);
    Irp->IoStatus.Status = STATUS_INVALID_DEVICE_REQUEST;
    Irp->IoStatus.Information = 0;
    IoCompleteRequest(Irp, IO_NO_INCREMENT);
    return STATUS_INVALID_DEVICE_REQUEST;
}
