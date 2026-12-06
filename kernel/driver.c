#include "btrfskm.h"

PDRIVER_OBJECT          g_DriverObject = NULL;
PDEVICE_OBJECT          g_ControlDevice = NULL;
PDEVICE_OBJECT          g_FsDevice = NULL;
FAST_MUTEX              g_GlobalLock;
LIST_ENTRY              g_VcbList;
ULONG                   g_MountedVolumeCount = 0;
BOOLEAN                 g_FsRegistered = FALSE;
ULONG                   g_DevDriveMode = BTRFSKM_DEVDRV_MODE_OFF;
CACHE_MANAGER_CALLBACKS g_CacheManagerCallbacks;
FAST_IO_DISPATCH        g_FastIoDispatch;

/* Dedicated device class GUID for \Device\BtrfsKm SDDL enforcement */
static const GUID GUID_BTRFSKM_CONTROL_CLASS =
    { 0x8a7d3e14, 0x4c91, 0x4b52, { 0x9f, 0x2a, 0x71, 0x3b, 0x6c, 0x0e, 0x5d, 0x41 } };

/* Telemetry ring buffer (guarded by g_TelemetryLock) */
static FAST_MUTEX                 g_TelemetryLock;
static BTRFSKM_TELEMETRY_SNAPSHOT g_Telemetry;

BOOLEAN
BtrfsCallerIsAdminOrSystem(
    _In_ PIRP Irp
    )
{
    SECURITY_SUBJECT_CONTEXT subjectContext;
    PACCESS_TOKEN token;
    BOOLEAN isAdmin = FALSE;

    if (Irp->RequestorMode == KernelMode) {
        return TRUE;
    }

    SeCaptureSubjectContext(&subjectContext);
    SeLockSubjectContext(&subjectContext);
    token = SeQuerySubjectContextToken(&subjectContext);
    if (token != NULL) {
        isAdmin = SeTokenIsAdmin(token);
    }
    SeUnlockSubjectContext(&subjectContext);
    SeReleaseSubjectContext(&subjectContext);
    return isAdmin;
}

VOID
BtrfsRecordTelemetry(
    _In_ ULONG    Kind,
    _In_ ULONG    Code,
    _In_ ULONG    RequestorMode,
    _In_ ULONG    Param1,
    _In_ ULONG    Param2,
    _In_ ULONG    Param3,
    _In_ NTSTATUS Status
    )
{
    ULONG slot;
    PBTRFSKM_TELEMETRY_EVENT ev;

    ExAcquireFastMutex(&g_TelemetryLock);
    g_Telemetry.TotalEvents++;
    slot = (g_Telemetry.TotalEvents - 1U) % BTRFSKM_TELEMETRY_RING_CAP;
    ev = &g_Telemetry.Events[slot];
    ev->Seq = g_Telemetry.TotalEvents;
    ev->Kind = Kind;
    ev->Code = Code;
    ev->RequestorMode = RequestorMode;
    ev->Param1 = Param1;
    ev->Param2 = Param2;
    ev->Param3 = Param3;
    ev->Status = (LONG)Status;
    if (g_Telemetry.ReturnedEvents < BTRFSKM_TELEMETRY_RING_CAP) {
        g_Telemetry.ReturnedEvents++;
    }
    ExReleaseFastMutex(&g_TelemetryLock);
}

static VOID
BtrfsLoadRegistryDevDriveMode(
    _In_opt_ PUNICODE_STRING RegistryPath
    )
{
    UNICODE_STRING paramsPath;
    OBJECT_ATTRIBUTES oa;
    HANDLE hKey = NULL;
    WCHAR pathBuf[260];
    UNICODE_STRING valueName;
    UCHAR infoBuf[sizeof(KEY_VALUE_PARTIAL_INFORMATION) + sizeof(ULONG)];
    ULONG resLen = 0;
    NTSTATUS st;

    g_DevDriveMode = BTRFSKM_DEVDRV_MODE_OFF;

    if (RegistryPath == NULL || RegistryPath->Length == 0 || RegistryPath->Buffer == NULL) {
        return;
    }

    RtlInitEmptyUnicodeString(&paramsPath, pathBuf, sizeof(pathBuf));
    st = RtlUnicodeStringCopy(&paramsPath, RegistryPath);
    if (!NT_SUCCESS(st)) {
        return;
    }
    st = RtlUnicodeStringCatString(&paramsPath, L"\\Parameters");
    if (!NT_SUCCESS(st)) {
        return;
    }

    InitializeObjectAttributes(&oa, &paramsPath, OBJ_CASE_INSENSITIVE | OBJ_KERNEL_HANDLE, NULL, NULL);
    st = ZwOpenKey(&hKey, KEY_READ, &oa);
    if (!NT_SUCCESS(st)) {
        return;
    }

    RtlInitUnicodeString(&valueName, L"DevDriveMode");
    st = ZwQueryValueKey(hKey, &valueName, KeyValuePartialInformation, infoBuf, sizeof(infoBuf), &resLen);
    if (NT_SUCCESS(st)) {
        PKEY_VALUE_PARTIAL_INFORMATION kv = (PKEY_VALUE_PARTIAL_INFORMATION)infoBuf;
        if (kv->Type == REG_DWORD && kv->DataLength == sizeof(ULONG)) {
            ULONG val = 0;
            RtlCopyMemory(&val, kv->Data, sizeof(ULONG));
            if (val <= BTRFSKM_DEVDRV_MODE_REFS_ATTR) {
                g_DevDriveMode = val;
            }
        }
    }

    ZwClose(hKey);
}

static VOID
BtrfsFormatGuidLowerW(
    _In_ const GUID* Guid,
    _Out_writes_(39) WCHAR OutBuf[39]
    )
{
    static const WCHAR hex[] = L"0123456789abcdef";
    UCHAR bytes[16];
    ULONG pos = 0;

    bytes[0]  = (UCHAR)((Guid->Data1 >> 24) & 0xFF);
    bytes[1]  = (UCHAR)((Guid->Data1 >> 16) & 0xFF);
    bytes[2]  = (UCHAR)((Guid->Data1 >> 8) & 0xFF);
    bytes[3]  = (UCHAR)(Guid->Data1 & 0xFF);
    bytes[4]  = (UCHAR)((Guid->Data2 >> 8) & 0xFF);
    bytes[5]  = (UCHAR)(Guid->Data2 & 0xFF);
    bytes[6]  = (UCHAR)((Guid->Data3 >> 8) & 0xFF);
    bytes[7]  = (UCHAR)(Guid->Data3 & 0xFF);
    RtlCopyMemory(&bytes[8], Guid->Data4, 8);

    OutBuf[pos++] = L'{';
    for (ULONG i = 0; i < 16; i++) {
        if (i == 4 || i == 6 || i == 8 || i == 10) {
            OutBuf[pos++] = L'-';
        }
        OutBuf[pos++] = hex[(bytes[i] >> 4) & 0xF];
        OutBuf[pos++] = hex[bytes[i] & 0xF];
    }
    OutBuf[pos++] = L'}';
    OutBuf[pos] = L'\0';
}

/*
 * Persist/update HKLM\SYSTEM\CurrentControlSet\Control\FileSystemVolumes\{<VolumeGuid>}
 * with FsGuid (16-byte Btrfs FSID) and FsFlags so FltMgr (FsRtlOpenFileSystemRegistryKeyFromFsGuid)
 * and fsutil devdrv (query / setFiltersAllowed / trust / untrust) resolve per-volume machine state.
 * Only invoked when experimental DevDrive mode is explicitly enabled (DevDriveMode != 0).
 */
static NTSTATUS
BtrfsSyncFileSystemVolumeStateKey(
    _In_ const GUID*  VolumeGuid,
    _In_ const UCHAR  FsGuidBytes[16],
    _In_ BOOLEAN      Trusted
    )
{
    static const WCHAR parentPathStr[] =
        L"\\Registry\\Machine\\System\\CurrentControlSet\\Control\\FileSystemVolumes";
    UNICODE_STRING parentPath;
    UNICODE_STRING volPath;
    UNICODE_STRING valFsGuid;
    UNICODE_STRING valFsFlags;
    OBJECT_ATTRIBUTES oa;
    HANDLE hParent = NULL;
    HANDLE hVol = NULL;
    WCHAR volPathBuf[180];
    WCHAR guidStr[39];
    ULONG fsFlags = Trusted ? PERSISTENT_VOLUME_STATE_TRUSTED_VOLUME : 0UL;
    NTSTATUS st;

    RtlInitUnicodeString(&parentPath, parentPathStr);
    InitializeObjectAttributes(&oa, &parentPath, OBJ_CASE_INSENSITIVE | OBJ_KERNEL_HANDLE, NULL, NULL);
    st = ZwCreateKey(&hParent, KEY_WRITE | KEY_CREATE_SUB_KEY, &oa, 0, NULL, REG_OPTION_NON_VOLATILE, NULL);
    if (!NT_SUCCESS(st)) {
        return st;
    }
    ZwClose(hParent);

    BtrfsFormatGuidLowerW(VolumeGuid, guidStr);
    RtlInitEmptyUnicodeString(&volPath, volPathBuf, sizeof(volPathBuf));
    st = RtlUnicodeStringCatString(&volPath, parentPathStr);
    if (NT_SUCCESS(st)) {
        st = RtlUnicodeStringCatString(&volPath, L"\\");
    }
    if (NT_SUCCESS(st)) {
        st = RtlUnicodeStringCatString(&volPath, guidStr);
    }
    if (!NT_SUCCESS(st)) {
        return st;
    }

    InitializeObjectAttributes(&oa, &volPath, OBJ_CASE_INSENSITIVE | OBJ_KERNEL_HANDLE, NULL, NULL);
    st = ZwCreateKey(&hVol, KEY_READ | KEY_WRITE, &oa, 0, NULL, REG_OPTION_NON_VOLATILE, NULL);
    if (!NT_SUCCESS(st)) {
        return st;
    }

    RtlInitUnicodeString(&valFsGuid, L"FsGuid");
    st = ZwSetValueKey(hVol, &valFsGuid, 0, REG_BINARY, (PVOID)FsGuidBytes, 16);
    if (NT_SUCCESS(st)) {
        RtlInitUnicodeString(&valFsFlags, L"FsFlags");
        st = ZwSetValueKey(hVol, &valFsFlags, 0, REG_DWORD, &fsFlags, sizeof(fsFlags));
    }

    ZwClose(hVol);
    return st;
}

/*
 * Read per-volume DevDrive trust strictly bound to (VolumeGuid, FsGuid).
 * Fails closed (IsTrusted = FALSE) on missing key, read error, or FsGuid mismatch.
 */
static NTSTATUS
BtrfsQueryVolumeTrustFromRegistry(
    _In_  const GUID* VolumeGuid,
    _In_reads_bytes_(16) const UCHAR FsGuidBytes[16],
    _Out_ PBOOLEAN    IsTrusted
    )
{
    static const WCHAR parentPathStr[] =
        L"\\Registry\\Machine\\System\\CurrentControlSet\\Control\\FileSystemVolumes";
    UNICODE_STRING volPath;
    UNICODE_STRING valName;
    OBJECT_ATTRIBUTES oa;
    HANDLE hVol = NULL;
    WCHAR volPathBuf[180];
    WCHAR guidStr[39];
    UCHAR infoBuf[sizeof(KEY_VALUE_PARTIAL_INFORMATION) + 16];
    ULONG resLen = 0;
    PKEY_VALUE_PARTIAL_INFORMATION kv;
    ULONG fsFlags = 0;
    NTSTATUS st;

    *IsTrusted = FALSE;

    BtrfsFormatGuidLowerW(VolumeGuid, guidStr);
    RtlInitEmptyUnicodeString(&volPath, volPathBuf, sizeof(volPathBuf));
    st = RtlUnicodeStringCatString(&volPath, parentPathStr);
    if (NT_SUCCESS(st)) {
        st = RtlUnicodeStringCatString(&volPath, L"\\");
    }
    if (NT_SUCCESS(st)) {
        st = RtlUnicodeStringCatString(&volPath, guidStr);
    }
    if (!NT_SUCCESS(st)) {
        return st;
    }

    InitializeObjectAttributes(&oa, &volPath, OBJ_CASE_INSENSITIVE | OBJ_KERNEL_HANDLE, NULL, NULL);
    st = ZwOpenKey(&hVol, KEY_READ, &oa);
    if (!NT_SUCCESS(st)) {
        return st;
    }

    RtlInitUnicodeString(&valName, L"FsGuid");
    st = ZwQueryValueKey(hVol, &valName, KeyValuePartialInformation, infoBuf, sizeof(infoBuf), &resLen);
    if (!NT_SUCCESS(st)) {
        ZwClose(hVol);
        return st;
    }
    kv = (PKEY_VALUE_PARTIAL_INFORMATION)infoBuf;
    if (kv->Type != REG_BINARY || kv->DataLength != 16U ||
        RtlCompareMemory(kv->Data, FsGuidBytes, 16) != 16) {
        ZwClose(hVol);
        return STATUS_WRONG_VOLUME;
    }

    RtlInitUnicodeString(&valName, L"FsFlags");
    st = ZwQueryValueKey(hVol, &valName, KeyValuePartialInformation, infoBuf, sizeof(infoBuf), &resLen);
    if (NT_SUCCESS(st)) {
        kv = (PKEY_VALUE_PARTIAL_INFORMATION)infoBuf;
        if (kv->Type == REG_DWORD && kv->DataLength == sizeof(ULONG)) {
            RtlCopyMemory(&fsFlags, kv->Data, sizeof(ULONG));
            if ((fsFlags & PERSISTENT_VOLUME_STATE_TRUSTED_VOLUME) != 0) {
                *IsTrusted = TRUE;
            }
        }
    }

    ZwClose(hVol);
    return st;
}

static VOID
BtrfsDriverUnload(
    _In_ PDRIVER_OBJECT DriverObject
    )
{
    UNICODE_STRING symLink;

    UNREFERENCED_PARAMETER(DriverObject);

    if (g_FsDevice != NULL) {
        if (g_FsRegistered) {
            IoUnregisterFileSystem(g_FsDevice);
            g_FsRegistered = FALSE;
        }
        IoDeleteDevice(g_FsDevice);
        g_FsDevice = NULL;
    }

    if (g_ControlDevice != NULL) {
        RtlInitUnicodeString(&symLink, BTRFSKM_SYMLINK_NAME);
        IoDeleteSymbolicLink(&symLink);
        IoDeleteDevice(g_ControlDevice);
        g_ControlDevice = NULL;
    }
}

/* ===================== Mount & File System Control ===================== */

static NTSTATUS
BtrfsMountVolume(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    PIO_STACK_LOCATION irpSp = IoGetCurrentIrpStackLocation(Irp);
    PDEVICE_OBJECT targetDevice = irpSp->Parameters.MountVolume.DeviceObject;
    PVPB vpb = irpSp->Parameters.MountVolume.Vpb;
    ULONGLONG diskSize = 0;
    ULONG bytesPerSector = 512;
    PDEVICE_OBJECT vdo = NULL;
    PBTRFS_VCB vcb = NULL;
    ULONGLONG rootBytenr = 0, rootDirId = 0;
    BTRFS_INODE_ITEM rootInode;
    UNICODE_STRING volPath, rootPath;
    NTSTATUS status;
    ULONG i;

    UNREFERENCED_PARAMETER(DeviceObject);

    if (targetDevice == NULL || vpb == NULL) {
        return STATUS_INVALID_PARAMETER;
    }

    status = BtrfsQueryDiskGeometry(targetDevice, &diskSize, &bytesPerSector);
    if (!NT_SUCCESS(status)) {
        return STATUS_UNRECOGNIZED_VOLUME;
    }
    if (diskSize < BTRFS_SUPER_OFFSET_0 + BTRFS_SUPER_SIZE) {
        return STATUS_UNRECOGNIZED_VOLUME;
    }

    /* Unified superblock probe (same validation rules as mount, supports backup SB) */
    status = BtrfsProbeSuperblockDevice(targetDevice, bytesPerSector, diskSize);
    if (!NT_SUCCESS(status)) {
        return (status == STATUS_NOT_SUPPORTED) ? STATUS_UNRECOGNIZED_VOLUME : status;
    }

    status = IoCreateDevice(
        g_DriverObject,
        sizeof(BTRFS_VCB),
        NULL,
        FILE_DEVICE_DISK_FILE_SYSTEM,
        0,
        FALSE,
        &vdo);
    if (!NT_SUCCESS(status)) {
        return status;
    }

    if (targetDevice->AlignmentRequirement > vdo->AlignmentRequirement) {
        vdo->AlignmentRequirement = targetDevice->AlignmentRequirement;
    }
    vdo->StackSize = (CCHAR)(targetDevice->StackSize + 1);
    vdo->Flags |= DO_DIRECT_IO;

    vcb = (PBTRFS_VCB)vdo->DeviceExtension;
    RtlZeroMemory(vcb, sizeof(BTRFS_VCB));
    vcb->NodeTypeCode = BTRFS_NODE_TYPE_VCB;
    vcb->NodeByteSize = sizeof(BTRFS_VCB);
    InitializeListHead(&vcb->GlobalListLink);
    vcb->VolumeDeviceObject = vdo;
    vcb->TargetDeviceObject = targetDevice;
    vcb->RealDeviceObject = vpb->RealDevice;
    vcb->Vpb = vpb;
    vcb->DiskSize = diskSize;
    vcb->DeviceSectorSize = bytesPerSector;

    ExInitializeResourceLite(&vcb->VcbResource);
    ExInitializeRundownProtection(&vcb->VcbRundown);
    KeInitializeEvent(&vcb->RundownCompletedEvent, NotificationEvent, FALSE);
    ExInitializeFastMutex(&vcb->FcbTableLock);
    InitializeListHead(&vcb->FcbList);
    for (i = 0; i < BTRFS_FCB_HASH_BUCKETS; i++) {
        InitializeListHead(&vcb->FcbHashBuckets[i]);
    }

    status = BtrfsMountParseVolume(vcb);
    if (!NT_SUCCESS(status)) {
        BtrfsFreeVolumeEngine(vcb);
        ExDeleteResourceLite(&vcb->VcbResource);
        IoDeleteDevice(vdo);
        return (status == STATUS_NOT_SUPPORTED) ? STATUS_UNRECOGNIZED_VOLUME : status;
    }

    /* Keep DEVICE_OBJECT.SectorSize (USHORT) non-zero even for 64 KiB Btrfs sectorsize */
    vdo->SectorSize = (vcb->SectorSize <= 32768U) ? (USHORT)vcb->SectorSize : (USHORT)vcb->DeviceSectorSize;

    /* Prepare special Volume FCB (for DASD opens) and Root Directory FCB */
    status = BtrfsGetSubvolRoot(vcb, vcb->DefaultSubvolId, &rootBytenr, &rootDirId);
    if (NT_SUCCESS(status)) {
        status = BtrfsReadInode(vcb, vcb->DefaultSubvolId, rootDirId, &rootInode);
    }
    if (!NT_SUCCESS(status)) {
        BtrfsFreeVolumeEngine(vcb);
        ExDeleteResourceLite(&vcb->VcbResource);
        IoDeleteDevice(vdo);
        return STATUS_UNRECOGNIZED_VOLUME;
    }

    RtlInitUnicodeString(&volPath, L"");
    RtlInitUnicodeString(&rootPath, L"\\");

    vcb->VolumeFcb = BtrfsCreateSpecialFcb(vcb, TRUE, 0, 0, NULL, &volPath);
    vcb->RootFcb = BtrfsCreateSpecialFcb(vcb, FALSE, vcb->DefaultSubvolId, rootDirId, &rootInode, &rootPath);
    if (vcb->VolumeFcb == NULL || vcb->RootFcb == NULL) {
        /* Force immediate cleanup (no external requests have arrived yet) */
        vcb->Dismounted = TRUE;
        BtrfsTryCleanupVcb(vcb);
        return STATUS_INSUFFICIENT_RESOURCES;
    }

    /* Populate VPB (I/O Manager sets VPB_MOUNTED upon STATUS_SUCCESS) */
    vpb->DeviceObject = vdo;
    vpb->SerialNumber = vcb->SerialNumber;
    if (vcb->VolumeLabel.Length > 0 && vcb->VolumeLabel.Buffer != NULL) {
        USHORT copyBytes = vcb->VolumeLabel.Length;
        if (copyBytes > sizeof(vpb->VolumeLabel)) {
            copyBytes = sizeof(vpb->VolumeLabel);
        }
        vpb->VolumeLabelLength = copyBytes;
        RtlCopyMemory(vpb->VolumeLabel, vcb->VolumeLabel.Buffer, copyBytes);
    } else {
        vpb->VolumeLabelLength = 0;
    }

    /* Query MountMgr Volume GUID before exposing the VCB */
    {
        NTSTATUS guidSt = IoVolumeDeviceToGuid(vcb->RealDeviceObject, &vcb->VolumeGuid);
        if (!NT_SUCCESS(guidSt) && vcb->TargetDeviceObject != vcb->RealDeviceObject) {
            guidSt = IoVolumeDeviceToGuid(vcb->TargetDeviceObject, &vcb->VolumeGuid);
        }
        vcb->HasVolumeGuid = NT_SUCCESS(guidSt);
    }

    /*
     * Per-volume DevDrive state: global g_DevDriveMode only enables the opt-in
     * experiment (default OFF); trust is queried strictly per (VolumeGuid, FsGuid)
     * and fails closed to untrusted on any error or mismatch.
     */
    {
        ULONG devMode;
        BOOLEAN volTrusted = FALSE;

        ExAcquireFastMutex(&g_GlobalLock);
        devMode = g_DevDriveMode;
        ExReleaseFastMutex(&g_GlobalLock);

        vcb->DevDriveMode = devMode;
        if (devMode != BTRFSKM_DEVDRV_MODE_OFF) {
            vcb->PersistentVolumeFlags =
                PERSISTENT_VOLUME_STATE_DEV_VOLUME |
                PERSISTENT_VOLUME_STATE_SHORT_NAME_CREATION_DISABLED;
            if (vcb->HasVolumeGuid) {
                (VOID)BtrfsQueryVolumeTrustFromRegistry(&vcb->VolumeGuid, vcb->Fsid, &volTrusted);
                if (volTrusted) {
                    vcb->PersistentVolumeFlags |= PERSISTENT_VOLUME_STATE_TRUSTED_VOLUME;
                }
            }
        } else {
            vcb->PersistentVolumeFlags = 0;
        }

        ExAcquireFastMutex(&g_TelemetryLock);
        g_Telemetry.LastMountedTrusted = volTrusted ? 1U : 0U;
        ExReleaseFastMutex(&g_TelemetryLock);

        ExAcquireFastMutex(&g_GlobalLock);
        InsertTailList(&g_VcbList, &vcb->GlobalListLink);
        g_MountedVolumeCount++;
        ExReleaseFastMutex(&g_GlobalLock);
    }

    /*
     * Hand off persistent volume flags + VolumeGuid + FsGuid in the 0x2C-byte
     * IRP_MN_MOUNT_VOLUME SystemBuffer when DevDrive experiment mode is active.
     */
    {
        ULONG mountOutLen = *(const ULONG*)((const UCHAR*)irpSp + 0x18);
        ULONG filledInfo = 0;

        if (vcb->DevDriveMode != BTRFSKM_DEVDRV_MODE_OFF &&
            vcb->HasVolumeGuid &&
            Irp->AssociatedIrp.SystemBuffer != NULL &&
            mountOutLen >= sizeof(BTRFS_MOUNT_VOLUME_OUTPUT)) {
            PBTRFS_MOUNT_VOLUME_OUTPUT out = (PBTRFS_MOUNT_VOLUME_OUTPUT)Irp->AssociatedIrp.SystemBuffer;
            RtlZeroMemory(out, sizeof(*out));
            out->Reserved = 0;
            out->ValidFlagsMask =
                PERSISTENT_VOLUME_STATE_SHORT_NAME_CREATION_DISABLED |
                PERSISTENT_VOLUME_STATE_DEV_VOLUME |
                PERSISTENT_VOLUME_STATE_TRUSTED_VOLUME;
            out->PersistentVolumeFlags = vcb->PersistentVolumeFlags;
            out->VolumeGuid = vcb->VolumeGuid;
            RtlCopyMemory(&out->FsGuid, vcb->Fsid, 16);
            Irp->IoStatus.Information = sizeof(BTRFS_MOUNT_VOLUME_OUTPUT);
            filledInfo = sizeof(BTRFS_MOUNT_VOLUME_OUTPUT);
        }

        BtrfsRecordTelemetry(
            BTRFSKM_EVT_MOUNT,
            vcb->DevDriveMode,
            (ULONG)Irp->RequestorMode,
            vcb->PersistentVolumeFlags,
            (mountOutLen & 0xFFFFU) | ((Irp->AssociatedIrp.SystemBuffer != NULL ? 1U : 0U) << 16) | ((vcb->HasVolumeGuid ? 1U : 0U) << 17),
            filledInfo,
            STATUS_SUCCESS);
    }

    ClearFlag(vdo->Flags, DO_DEVICE_INITIALIZING);
    return STATUS_SUCCESS;
}

static NTSTATUS
BtrfsVerifyVolume(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    PBTRFS_VCB vcb = (PBTRFS_VCB)DeviceObject->DeviceExtension;
    NTSTATUS status;

    UNREFERENCED_PARAMETER(Irp);

    if (BTRFS_IS_NON_VOLUME_DEVICE(DeviceObject) || vcb == NULL) {
        return STATUS_INVALID_DEVICE_REQUEST;
    }
    if (!ExAcquireRundownProtection(&vcb->VcbRundown)) {
        return STATUS_WRONG_VOLUME;
    }
    if (vcb->Dismounted) {
        ExReleaseRundownProtection(&vcb->VcbRundown);
        return STATUS_WRONG_VOLUME;
    }

    status = BtrfsVerifySuperblockStillMatches(vcb);
    if (NT_SUCCESS(status)) {
        ClearFlag(vcb->RealDeviceObject->Flags, DO_VERIFY_VOLUME);
        ExReleaseRundownProtection(&vcb->VcbRundown);
    } else {
        vcb->Dismounted = TRUE;
        (VOID)BtrfsPurgeAllVolumeCaches(vcb);
        ExReleaseRundownProtection(&vcb->VcbRundown);
        BtrfsWaitVcbRundown(vcb);
        BtrfsTryCleanupVcb(vcb);
    }
    return status;
}

static NTSTATUS
BtrfsUserFsRequest(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    PIO_STACK_LOCATION irpSp = IoGetCurrentIrpStackLocation(Irp);
    ULONG fsctl = irpSp->Parameters.FileSystemControl.FsControlCode;
    ULONG inLen = irpSp->Parameters.FileSystemControl.InputBufferLength;
    ULONG outLen = irpSp->Parameters.FileSystemControl.OutputBufferLength;
    PFILE_OBJECT fileObject = irpSp->FileObject;
    PBTRFS_VCB vcb = (PBTRFS_VCB)DeviceObject->DeviceExtension;
    NTSTATUS status = STATUS_INVALID_DEVICE_REQUEST;
    ULONG p1 = inLen;
    ULONG p2 = outLen;
    ULONG p3 = 0;

    if (BTRFS_IS_NON_VOLUME_DEVICE(DeviceObject) || vcb == NULL) {
        return STATUS_INVALID_DEVICE_REQUEST;
    }

    /* FSCTL_DISMOUNT_VOLUME initiates rundown itself; handle outside VcbRundown acquisition */
    if (fsctl == FSCTL_DISMOUNT_VOLUME) {
        if (fileObject == NULL || fileObject->FsContext != vcb->VolumeFcb) {
            status = STATUS_INVALID_PARAMETER;
            BtrfsRecordTelemetry(BTRFSKM_EVT_DISMOUNT, fsctl, (ULONG)Irp->RequestorMode, 0, 0, 0, status);
            return status;
        }
        if (!BtrfsCallerIsAdminOrSystem(Irp)) {
            status = STATUS_ACCESS_DENIED;
            BtrfsRecordTelemetry(BTRFSKM_EVT_DISMOUNT, fsctl, (ULONG)Irp->RequestorMode, 0, 0, 0, status);
            return status;
        }
        vcb->Dismounted = TRUE;
        BtrfsWaitVcbRundown(vcb);
        (VOID)BtrfsPurgeAllVolumeCaches(vcb);
        if (vcb->Vpb != NULL) {
            KIRQL oldIrql;
            IoAcquireVpbSpinLock(&oldIrql);
            vcb->Vpb->Flags &= ~VPB_MOUNTED;
            IoReleaseVpbSpinLock(oldIrql);
        }
        BtrfsRecordTelemetry(BTRFSKM_EVT_DISMOUNT, fsctl, (ULONG)Irp->RequestorMode, vcb->DevDriveMode, vcb->PersistentVolumeFlags, 0, STATUS_SUCCESS);
        return STATUS_SUCCESS;
    }

    if (!ExAcquireRundownProtection(&vcb->VcbRundown)) {
        return STATUS_VOLUME_DISMOUNTED;
    }
    if (vcb->Dismounted) {
        ExReleaseRundownProtection(&vcb->VcbRundown);
        return STATUS_VOLUME_DISMOUNTED;
    }

    switch (fsctl) {
    case FSCTL_IS_VOLUME_MOUNTED:
        status = vcb->Dismounted ? STATUS_VOLUME_DISMOUNTED : STATUS_SUCCESS;
        break;

    case FSCTL_LOCK_VOLUME:
        if (fileObject == NULL || fileObject->FsContext != vcb->VolumeFcb) {
            status = STATUS_INVALID_PARAMETER;
            break;
        }
        /*
         * Drain deferred Cache Manager uninitializations / read-ahead outside
         * VcbResource so Cc worker callbacks can never deadlock on VCB/FCB locks.
         */
        if (InterlockedCompareExchange(&vcb->OpenHandleCount, 0, 0) == 1) {
            (VOID)BtrfsPurgeAllVolumeCaches(vcb);
            CcWaitForCurrentLazyWriterActivity();
        }
        ExAcquireResourceExclusiveLite(&vcb->VcbResource, TRUE);
        p1 = (ULONG)InterlockedCompareExchange(&vcb->OpenHandleCount, 0, 0);
        if (vcb->VolumeLocked) {
            p2 = 0x10U;
            status = STATUS_ACCESS_DENIED;
        } else if (InterlockedCompareExchange(&vcb->OpenHandleCount, 0, 0) > 1) {
            p2 = 0x20U;
            status = STATUS_ACCESS_DENIED;
        } else {
            BOOLEAN allPurged = BtrfsPurgeAllVolumeCaches(vcb);
            BOOLEAN anyOtherOpen = FALSE;
            PLIST_ENTRY link;

            ExAcquireFastMutex(&vcb->FcbTableLock);
            for (link = vcb->FcbList.Flink; link != &vcb->FcbList; link = link->Flink) {
                PBTRFS_FCB fcb = CONTAINING_RECORD(link, BTRFS_FCB, VcbListLink);
                if (fcb == vcb->VolumeFcb) {
                    if (InterlockedCompareExchange(&fcb->OpenCount, 0, 0) > 1) {
                        anyOtherOpen = TRUE;
                        break;
                    }
                } else {
                    if (InterlockedCompareExchange(&fcb->OpenCount, 0, 0) > 0 ||
                        fcb->SectionObjectPointers.DataSectionObject != NULL ||
                        fcb->SectionObjectPointers.ImageSectionObject != NULL) {
                        anyOtherOpen = TRUE;
                        break;
                    }
                }
            }
            ExReleaseFastMutex(&vcb->FcbTableLock);

            p2 = (allPurged ? 1U : 0U) | (anyOtherOpen ? 2U : 0U);
            p3 = (ULONG)InterlockedCompareExchange(&vcb->OpenHandleCount, 0, 0);

            if (!allPurged || anyOtherOpen || InterlockedCompareExchange(&vcb->OpenHandleCount, 0, 0) != 1) {
                status = STATUS_ACCESS_DENIED;
            } else {
                vcb->VolumeLocked = TRUE;
                vcb->LockFileObject = fileObject;
                status = STATUS_SUCCESS;
            }
        }
        ExReleaseResourceLite(&vcb->VcbResource);
        break;

    case FSCTL_UNLOCK_VOLUME:
        if (fileObject == NULL || fileObject->FsContext != vcb->VolumeFcb) {
            status = STATUS_INVALID_PARAMETER;
            break;
        }
        ExAcquireResourceExclusiveLite(&vcb->VcbResource, TRUE);
        if (!vcb->VolumeLocked || vcb->LockFileObject != fileObject) {
            status = STATUS_NOT_LOCKED;
        } else {
            vcb->VolumeLocked = FALSE;
            vcb->LockFileObject = NULL;
            status = STATUS_SUCCESS;
        }
        ExReleaseResourceLite(&vcb->VcbResource);
        break;

    case FSCTL_ALLOW_EXTENDED_DASD_IO:
        status = (fileObject != NULL && fileObject->FsContext == vcb->VolumeFcb)
            ? STATUS_SUCCESS
            : STATUS_INVALID_PARAMETER;
        break;

    case FSCTL_IS_VOLUME_DIRTY:
        if (outLen < sizeof(ULONG) || Irp->AssociatedIrp.SystemBuffer == NULL) {
            status = STATUS_BUFFER_TOO_SMALL;
        } else {
            *(PULONG)Irp->AssociatedIrp.SystemBuffer = 0;
            Irp->IoStatus.Information = sizeof(ULONG);
            status = STATUS_SUCCESS;
        }
        break;

    case FSCTL_QUERY_PERSISTENT_VOLUME_STATE:
        {
            FILE_FS_PERSISTENT_VOLUME_INFORMATION inInfo;
            RtlZeroMemory(&inInfo, sizeof(inInfo));

            if (inLen >= sizeof(FILE_FS_PERSISTENT_VOLUME_INFORMATION) &&
                Irp->AssociatedIrp.SystemBuffer != NULL) {
                RtlCopyMemory(&inInfo, Irp->AssociatedIrp.SystemBuffer, sizeof(inInfo));
                p1 = inInfo.FlagMask;
                p2 = inInfo.VolumeFlags;
                p3 = (inInfo.Version << 16) | (inInfo.Reserved & 0xFFFFU);
            }

            ExAcquireFastMutex(&g_TelemetryLock);
            g_Telemetry.QueryPersistentCount++;
            g_Telemetry.LastQueryFlagMask = inInfo.FlagMask;
            ExReleaseFastMutex(&g_TelemetryLock);

            if (vcb->DevDriveMode == BTRFSKM_DEVDRV_MODE_OFF) {
                status = STATUS_INVALID_DEVICE_REQUEST;
            } else if (inLen < sizeof(FILE_FS_PERSISTENT_VOLUME_INFORMATION) ||
                       Irp->AssociatedIrp.SystemBuffer == NULL) {
                status = STATUS_INVALID_PARAMETER;
            } else if (outLen < sizeof(FILE_FS_PERSISTENT_VOLUME_INFORMATION)) {
                status = STATUS_BUFFER_TOO_SMALL;
            } else if (inInfo.Version != 1U || inInfo.Reserved != 0U) {
                status = STATUS_INVALID_PARAMETER;
            } else {
                PFILE_FS_PERSISTENT_VOLUME_INFORMATION outInfo =
                    (PFILE_FS_PERSISTENT_VOLUME_INFORMATION)Irp->AssociatedIrp.SystemBuffer;
                ULONG curFlags;

                ExAcquireResourceSharedLite(&vcb->VcbResource, TRUE);
                curFlags = vcb->PersistentVolumeFlags;
                ExReleaseResourceLite(&vcb->VcbResource);

                outInfo->VolumeFlags = curFlags & inInfo.FlagMask;
                outInfo->FlagMask = inInfo.FlagMask;
                outInfo->Version = 1U;
                outInfo->Reserved = 0U;
                p3 = outInfo->VolumeFlags;

                ExAcquireFastMutex(&g_TelemetryLock);
                g_Telemetry.LastQueryReturnedFlags = outInfo->VolumeFlags;
                ExReleaseFastMutex(&g_TelemetryLock);

                Irp->IoStatus.Information = sizeof(FILE_FS_PERSISTENT_VOLUME_INFORMATION);
                status = STATUS_SUCCESS;
            }
        }
        break;

    case FSCTL_SET_PERSISTENT_VOLUME_STATE:
        {
            FILE_FS_PERSISTENT_VOLUME_INFORMATION inInfo;
            RtlZeroMemory(&inInfo, sizeof(inInfo));

            if (inLen >= sizeof(FILE_FS_PERSISTENT_VOLUME_INFORMATION) &&
                Irp->AssociatedIrp.SystemBuffer != NULL) {
                RtlCopyMemory(&inInfo, Irp->AssociatedIrp.SystemBuffer, sizeof(inInfo));
                p1 = inInfo.FlagMask;
                p2 = inInfo.VolumeFlags;
                p3 = (inInfo.Version << 16) | (inInfo.Reserved & 0xFFFFU);
            }

            ExAcquireFastMutex(&g_TelemetryLock);
            g_Telemetry.SetPersistentCount++;
            g_Telemetry.LastSetFlagMask = inInfo.FlagMask;
            g_Telemetry.LastSetVolumeFlags = inInfo.VolumeFlags;
            ExReleaseFastMutex(&g_TelemetryLock);

            if (vcb->DevDriveMode == BTRFSKM_DEVDRV_MODE_OFF) {
                status = STATUS_INVALID_DEVICE_REQUEST;
            } else if (!BtrfsCallerIsAdminOrSystem(Irp)) {
                status = STATUS_ACCESS_DENIED;
            } else if (inLen < sizeof(FILE_FS_PERSISTENT_VOLUME_INFORMATION) ||
                       Irp->AssociatedIrp.SystemBuffer == NULL ||
                       inInfo.Version != 1U ||
                       inInfo.Reserved != 0U) {
                status = STATUS_INVALID_PARAMETER;
            } else if ((inInfo.FlagMask & PERSISTENT_VOLUME_STATE_DEV_VOLUME) != 0) {
                /* DEV_VOLUME is read-only per Windows spec (format-time only) */
                status = STATUS_INVALID_PARAMETER;
            } else {
                BOOLEAN changeTrust = BooleanFlagOn(inInfo.FlagMask, PERSISTENT_VOLUME_STATE_TRUSTED_VOLUME);
                BOOLEAN wantTrusted = BooleanFlagOn(inInfo.VolumeFlags, PERSISTENT_VOLUME_STATE_TRUSTED_VOLUME);
                ULONG writableMask = inInfo.FlagMask &
                    (PERSISTENT_VOLUME_STATE_TRUSTED_VOLUME |
                     PERSISTENT_VOLUME_STATE_SHORT_NAME_CREATION_DISABLED);

                ExAcquireResourceExclusiveLite(&vcb->VcbResource, TRUE);

                if (changeTrust) {
                    if (!vcb->HasVolumeGuid) {
                        status = STATUS_INVALID_DEVICE_STATE;
                    } else {
                        status = BtrfsSyncFileSystemVolumeStateKey(&vcb->VolumeGuid, vcb->Fsid, wantTrusted);
                    }
                } else {
                    status = STATUS_SUCCESS;
                }

                if (NT_SUCCESS(status)) {
                    vcb->PersistentVolumeFlags =
                        (vcb->PersistentVolumeFlags & ~writableMask) |
                        (inInfo.VolumeFlags & writableMask);
                    p3 = vcb->PersistentVolumeFlags;
                    Irp->IoStatus.Information = 0;
                } else {
                    /* Persistence failed: leave trust state unmodified (fail closed) */
                    p3 = vcb->PersistentVolumeFlags;
                    Irp->IoStatus.Information = 0;
                }

                ExReleaseResourceLite(&vcb->VcbResource);
            }
        }
        break;

    case FSCTL_GET_RETRIEVAL_POINTERS:
    case FSCTL_QUERY_USN_JOURNAL:
    case FSCTL_GET_REPARSE_POINT:
    case FSCTL_GET_OBJECT_ID:
        status = STATUS_INVALID_DEVICE_REQUEST;
        break;

    default:
        status = STATUS_INVALID_DEVICE_REQUEST;
        break;
    }

    BtrfsRecordTelemetry(BTRFSKM_EVT_FSCTL, fsctl, (ULONG)Irp->RequestorMode, p1, p2, p3, status);
    ExReleaseRundownProtection(&vcb->VcbRundown);
    return status;
}

NTSTATUS
BtrfsDispatchFsControl(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    PIO_STACK_LOCATION irpSp = IoGetCurrentIrpStackLocation(Irp);
    NTSTATUS status;

    FsRtlEnterFileSystem();

    switch (irpSp->MinorFunction) {
    case IRP_MN_MOUNT_VOLUME:
        status = BtrfsMountVolume(DeviceObject, Irp);
        break;
    case IRP_MN_VERIFY_VOLUME:
        status = BtrfsVerifyVolume(DeviceObject, Irp);
        break;
    case IRP_MN_USER_FS_REQUEST:
        status = BtrfsUserFsRequest(DeviceObject, Irp);
        break;
    default:
        status = STATUS_INVALID_DEVICE_REQUEST;
        break;
    }

    Irp->IoStatus.Status = status;
    IoCompleteRequest(Irp, IO_NO_INCREMENT);

    FsRtlExitFileSystem();
    return status;
}

/* ===================== Device Control (CDO Unregister + VDO Pass-Through) ===================== */

static NTSTATUS
BtrfsVdoPassThroughCompletion(
    _In_ PDEVICE_OBJECT DeviceObject,
    _In_ PIRP           Irp,
    _In_ PVOID          Context
    )
{
    PBTRFS_VCB vcb = (PBTRFS_VCB)Context;
    UNREFERENCED_PARAMETER(DeviceObject);

    if (Irp->PendingReturned) {
        IoMarkIrpPending(Irp);
    }
    if (vcb != NULL) {
        ExReleaseRundownProtection(&vcb->VcbRundown);
    }
    return STATUS_CONTINUE_COMPLETION;
}

NTSTATUS
BtrfsDispatchDeviceControl(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    PIO_STACK_LOCATION irpSp = IoGetCurrentIrpStackLocation(Irp);
    ULONG ioctl = irpSp->Parameters.DeviceIoControl.IoControlCode;

    if (DeviceObject == g_ControlDevice) {
        NTSTATUS status = STATUS_INVALID_DEVICE_REQUEST;
        Irp->IoStatus.Information = 0;

        /* Enforce SYSTEM/Administrator privilege boundary on every control IOCTL */
        if (!BtrfsCallerIsAdminOrSystem(Irp)) {
            status = STATUS_ACCESS_DENIED;
        } else if (ioctl == IOCTL_BTRFSKM_STATUS) {
            status = IoValidateDeviceIoControlAccess(Irp, FILE_READ_DATA);
            if (!NT_SUCCESS(status)) {
                /* status carries STATUS_ACCESS_DENIED */
            } else if (irpSp->Parameters.DeviceIoControl.OutputBufferLength >= sizeof(BTRFSKM_STATUS_INFO) &&
                       Irp->AssociatedIrp.SystemBuffer != NULL) {
                PBTRFSKM_STATUS_INFO info = (PBTRFSKM_STATUS_INFO)Irp->AssociatedIrp.SystemBuffer;
                PDEVICE_OBJECT dev;
                RtlZeroMemory(info, sizeof(*info));
                ExAcquireFastMutex(&g_GlobalLock);
                info->Version = 1;
                info->MountedVolumes = g_MountedVolumeCount;
                info->Registered = g_FsRegistered ? 1U : 0U;
                for (dev = g_DriverObject->DeviceObject; dev != NULL; dev = dev->NextDevice) {
                    info->DeviceCount++;
                    if (dev == g_ControlDevice) {
                        info->ControlRefCount = dev->ReferenceCount;
                        info->ControlAttached = (dev->AttachedDevice != NULL) ? 1U : 0U;
                    } else {
                        info->ExtraDevRefSum += dev->ReferenceCount;
                        if (dev->AttachedDevice != NULL) {
                            info->ExtraDevAttached++;
                        }
                    }
                }
                ExReleaseFastMutex(&g_GlobalLock);
                Irp->IoStatus.Information = sizeof(BTRFSKM_STATUS_INFO);
                status = STATUS_SUCCESS;
            } else {
                status = STATUS_BUFFER_TOO_SMALL;
            }
        } else if (ioctl == IOCTL_BTRFSKM_UNREGISTER) {
            status = IoValidateDeviceIoControlAccess(Irp, FILE_WRITE_DATA);
            if (NT_SUCCESS(status)) {
                PDEVICE_OBJECT fsDevToDelete = NULL;
                ExAcquireFastMutex(&g_GlobalLock);
                if (g_MountedVolumeCount == 0 && g_FsRegistered && g_FsDevice != NULL) {
                    g_FsRegistered = FALSE;
                    fsDevToDelete = g_FsDevice;
                    g_FsDevice = NULL;
                    status = STATUS_SUCCESS;
                } else if (!g_FsRegistered) {
                    status = STATUS_SUCCESS;
                } else {
                    status = STATUS_DEVICE_BUSY;
                }
                ExReleaseFastMutex(&g_GlobalLock);

                if (fsDevToDelete != NULL) {
                    IoUnregisterFileSystem(fsDevToDelete);
                    IoDeleteDevice(fsDevToDelete);
                }
            }
        } else if (ioctl == IOCTL_BTRFSKM_SET_DEVDRV_MODE) {
            status = IoValidateDeviceIoControlAccess(Irp, FILE_WRITE_DATA);
            if (NT_SUCCESS(status)) {
                if (irpSp->Parameters.DeviceIoControl.InputBufferLength >= sizeof(BTRFSKM_DEVDRV_CONFIG) &&
                    Irp->AssociatedIrp.SystemBuffer != NULL) {
                    PBTRFSKM_DEVDRV_CONFIG cfg = (PBTRFSKM_DEVDRV_CONFIG)Irp->AssociatedIrp.SystemBuffer;
                    if (cfg->Mode > BTRFSKM_DEVDRV_MODE_REFS_ATTR || cfg->ReservedFlags != 0U || cfg->Reserved != 0U) {
                        status = STATUS_INVALID_PARAMETER;
                    } else {
                        ExAcquireFastMutex(&g_GlobalLock);
                        g_DevDriveMode = cfg->Mode;
                        ExReleaseFastMutex(&g_GlobalLock);

                        if (cfg->ResetTelemetry != 0) {
                            ExAcquireFastMutex(&g_TelemetryLock);
                            RtlZeroMemory(&g_Telemetry, sizeof(g_Telemetry));
                            ExReleaseFastMutex(&g_TelemetryLock);
                        }
                        status = STATUS_SUCCESS;
                    }
                } else {
                    status = STATUS_INVALID_PARAMETER;
                }
            }
        } else if (ioctl == IOCTL_BTRFSKM_GET_TELEMETRY) {
            status = IoValidateDeviceIoControlAccess(Irp, FILE_READ_DATA);
            if (NT_SUCCESS(status)) {
                if (irpSp->Parameters.DeviceIoControl.OutputBufferLength >= sizeof(BTRFSKM_TELEMETRY_SNAPSHOT) &&
                    Irp->AssociatedIrp.SystemBuffer != NULL) {
                    PBTRFSKM_TELEMETRY_SNAPSHOT outSnap = (PBTRFSKM_TELEMETRY_SNAPSHOT)Irp->AssociatedIrp.SystemBuffer;
                    ExAcquireFastMutex(&g_TelemetryLock);
                    RtlCopyMemory(outSnap, &g_Telemetry, sizeof(BTRFSKM_TELEMETRY_SNAPSHOT));
                    ExReleaseFastMutex(&g_TelemetryLock);

                    ExAcquireFastMutex(&g_GlobalLock);
                    outSnap->DevDriveMode = g_DevDriveMode;
                    ExReleaseFastMutex(&g_GlobalLock);

                    Irp->IoStatus.Information = sizeof(BTRFSKM_TELEMETRY_SNAPSHOT);
                    status = STATUS_SUCCESS;
                } else {
                    status = STATUS_BUFFER_TOO_SMALL;
                }
            }
        }

        Irp->IoStatus.Status = status;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return status;
    }

    if (DeviceObject == g_FsDevice) {
        Irp->IoStatus.Status = STATUS_INVALID_DEVICE_REQUEST;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_INVALID_DEVICE_REQUEST;
    }

    /* Volume Device Object: pass storage/disk/volume IOCTLs down under VCB rundown protection */
    {
        PBTRFS_VCB vcb = (PBTRFS_VCB)DeviceObject->DeviceExtension;
        if (vcb == NULL || vcb->TargetDeviceObject == NULL) {
            Irp->IoStatus.Status = STATUS_INVALID_DEVICE_REQUEST;
            Irp->IoStatus.Information = 0;
            IoCompleteRequest(Irp, IO_NO_INCREMENT);
            return STATUS_INVALID_DEVICE_REQUEST;
        }
        if (!ExAcquireRundownProtection(&vcb->VcbRundown)) {
            Irp->IoStatus.Status = STATUS_VOLUME_DISMOUNTED;
            Irp->IoStatus.Information = 0;
            IoCompleteRequest(Irp, IO_NO_INCREMENT);
            return STATUS_VOLUME_DISMOUNTED;
        }
        IoCopyCurrentIrpStackLocationToNext(Irp);
        IoSetCompletionRoutine(Irp, BtrfsVdoPassThroughCompletion, vcb, TRUE, TRUE, TRUE);
        return IoCallDriver(vcb->TargetDeviceObject, Irp);
    }
}

/* ===================== PnP & Shutdown ===================== */

static NTSTATUS
BtrfsPnpSyncCompletion(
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

NTSTATUS
BtrfsDispatchPnp(
    _In_ PDEVICE_OBJECT DeviceObject,
    _Inout_ PIRP        Irp
    )
{
    PIO_STACK_LOCATION irpSp = IoGetCurrentIrpStackLocation(Irp);
    UCHAR minorFunction = irpSp->MinorFunction;
    PBTRFS_VCB vcb;
    PDEVICE_OBJECT target;

    if (DeviceObject == g_ControlDevice || DeviceObject == g_FsDevice) {
        Irp->IoStatus.Status = STATUS_INVALID_DEVICE_REQUEST;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_INVALID_DEVICE_REQUEST;
    }

    vcb = (PBTRFS_VCB)DeviceObject->DeviceExtension;
    if (vcb == NULL || vcb->TargetDeviceObject == NULL) {
        Irp->IoStatus.Status = STATUS_INVALID_DEVICE_REQUEST;
        Irp->IoStatus.Information = 0;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);
        return STATUS_INVALID_DEVICE_REQUEST;
    }
    target = vcb->TargetDeviceObject;

    FsRtlEnterFileSystem();

    if (minorFunction == IRP_MN_REMOVE_DEVICE ||
        minorFunction == IRP_MN_SURPRISE_REMOVAL) {
        KEVENT doneEvent;
        NTSTATUS st;

        /* Stop all new requests and drain in-flight IRPs/FastIo before removing */
        vcb->Dismounted = TRUE;
        BtrfsWaitVcbRundown(vcb);
        (VOID)BtrfsPurgeAllVolumeCaches(vcb);
        if (vcb->Vpb != NULL) {
            KIRQL oldIrql;
            IoAcquireVpbSpinLock(&oldIrql);
            vcb->Vpb->Flags &= ~VPB_MOUNTED;
            IoReleaseVpbSpinLock(oldIrql);
        }

        /* Forward synchronously so we retain explicit IRP ownership until completion */
        KeInitializeEvent(&doneEvent, NotificationEvent, FALSE);
        IoCopyCurrentIrpStackLocationToNext(Irp);
        IoSetCompletionRoutine(Irp, BtrfsPnpSyncCompletion, &doneEvent, TRUE, TRUE, TRUE);

        st = IoCallDriver(target, Irp);
        if (st == STATUS_PENDING) {
            KeWaitForSingleObject(&doneEvent, Executive, KernelMode, FALSE, NULL);
            st = Irp->IoStatus.Status;
        }

        /* Complete IRP before attempting VCB / VDO destruction; never touch Irp afterwards */
        Irp->IoStatus.Status = st;
        IoCompleteRequest(Irp, IO_NO_INCREMENT);

        BtrfsTryCleanupVcb(vcb);
        FsRtlExitFileSystem();
        return st;
    }

    if (minorFunction == IRP_MN_QUERY_REMOVE_DEVICE) {
        (VOID)BtrfsPurgeAllVolumeCaches(vcb);
    }

    /* Pass through without touching Irp or irpSp after IoCallDriver */
    IoSkipCurrentIrpStackLocation(Irp);
    {
        NTSTATUS st = IoCallDriver(target, Irp);
        FsRtlExitFileSystem();
        return st;
    }
}

NTSTATUS
BtrfsDispatchShutdown(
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

/* ===================== DriverEntry ===================== */

NTSTATUS
DriverEntry(
    _In_ PDRIVER_OBJECT  DriverObject,
    _In_ PUNICODE_STRING RegistryPath
    )
{
    UNICODE_STRING devName;
    UNICODE_STRING fsDevName;
    UNICODE_STRING symLink;
    NTSTATUS status;
    ULONG i;

    g_DriverObject = DriverObject;
    ExInitializeFastMutex(&g_GlobalLock);
    ExInitializeFastMutex(&g_TelemetryLock);
    RtlZeroMemory(&g_Telemetry, sizeof(g_Telemetry));
    InitializeListHead(&g_VcbList);
    g_MountedVolumeCount = 0;
    g_FsRegistered = FALSE;

    BtrfsLoadRegistryDevDriveMode(RegistryPath);
    BtrfsCrc32cInit();
    BtrfsInitFastIoAndCacheCallbacks();

    /* Privileged management control device restricted to SYSTEM and Administrators */
    RtlInitUnicodeString(&devName, BTRFSKM_DEVICE_NAME);
    status = IoCreateDeviceSecure(
        DriverObject,
        0,
        &devName,
        FILE_DEVICE_UNKNOWN,
        FILE_DEVICE_SECURE_OPEN,
        FALSE,
        &SDDL_DEVOBJ_SYS_ALL_ADM_ALL,
        &GUID_BTRFSKM_CONTROL_CLASS,
        &g_ControlDevice);
    if (!NT_SUCCESS(status)) {
        return status;
    }

    RtlInitUnicodeString(&symLink, BTRFSKM_SYMLINK_NAME);
    status = IoCreateSymbolicLink(&symLink, &devName);
    if (!NT_SUCCESS(status)) {
        IoDeleteDevice(g_ControlDevice);
        g_ControlDevice = NULL;
        return status;
    }

    /* Dedicated filesystem CDO registered with IoRegisterFileSystem */
    RtlInitUnicodeString(&fsDevName, BTRFSKM_FS_DEV_NAME);
    status = IoCreateDevice(
        DriverObject,
        0,
        &fsDevName,
        FILE_DEVICE_DISK_FILE_SYSTEM,
        0,
        FALSE,
        &g_FsDevice);
    if (!NT_SUCCESS(status)) {
        IoDeleteSymbolicLink(&symLink);
        IoDeleteDevice(g_ControlDevice);
        g_ControlDevice = NULL;
        return status;
    }

    for (i = 0; i <= IRP_MJ_MAXIMUM_FUNCTION; i++) {
        DriverObject->MajorFunction[i] = BtrfsDispatchNotSupported;
    }

    DriverObject->MajorFunction[IRP_MJ_CREATE]                   = BtrfsDispatchCreate;
    DriverObject->MajorFunction[IRP_MJ_CLEANUP]                  = BtrfsDispatchCleanup;
    DriverObject->MajorFunction[IRP_MJ_CLOSE]                    = BtrfsDispatchClose;
    DriverObject->MajorFunction[IRP_MJ_READ]                     = BtrfsDispatchRead;
    DriverObject->MajorFunction[IRP_MJ_WRITE]                    = BtrfsDispatchReadOnlyReject;
    DriverObject->MajorFunction[IRP_MJ_QUERY_INFORMATION]        = BtrfsDispatchQueryInfo;
    DriverObject->MajorFunction[IRP_MJ_SET_INFORMATION]          = BtrfsDispatchSetInfo;
    DriverObject->MajorFunction[IRP_MJ_QUERY_VOLUME_INFORMATION] = BtrfsDispatchQueryVolumeInfo;
    DriverObject->MajorFunction[IRP_MJ_SET_VOLUME_INFORMATION]   = BtrfsDispatchReadOnlyReject;
    DriverObject->MajorFunction[IRP_MJ_DIRECTORY_CONTROL]        = BtrfsDispatchDirectoryControl;
    DriverObject->MajorFunction[IRP_MJ_FILE_SYSTEM_CONTROL]      = BtrfsDispatchFsControl;
    DriverObject->MajorFunction[IRP_MJ_DEVICE_CONTROL]           = BtrfsDispatchDeviceControl;
    DriverObject->MajorFunction[IRP_MJ_LOCK_CONTROL]             = BtrfsDispatchLockControl;
    DriverObject->MajorFunction[IRP_MJ_FLUSH_BUFFERS]            = BtrfsDispatchFlush;
    DriverObject->MajorFunction[IRP_MJ_SHUTDOWN]                 = BtrfsDispatchShutdown;
    DriverObject->MajorFunction[IRP_MJ_PNP]                      = BtrfsDispatchPnp;

    DriverObject->FastIoDispatch = &g_FastIoDispatch;
    DriverObject->DriverUnload = BtrfsDriverUnload;

    ClearFlag(g_ControlDevice->Flags, DO_DEVICE_INITIALIZING);
    ClearFlag(g_FsDevice->Flags, DO_DEVICE_INITIALIZING);

    IoRegisterFileSystem(g_FsDevice);
    g_FsRegistered = TRUE;

    return STATUS_SUCCESS;
}
