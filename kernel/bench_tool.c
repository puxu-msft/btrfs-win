#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <winioctl.h>
#include <bcrypt.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#define IOCTL_BTRFSKM_UNREGISTER \
    CTL_CODE(FILE_DEVICE_DISK_FILE_SYSTEM, 0x801, METHOD_BUFFERED, FILE_WRITE_DATA)
#define IOCTL_BTRFSKM_STATUS \
    CTL_CODE(FILE_DEVICE_DISK_FILE_SYSTEM, 0x802, METHOD_BUFFERED, FILE_READ_DATA)
#define IOCTL_BTRFSKM_SET_DEVDRV_MODE \
    CTL_CODE(FILE_DEVICE_DISK_FILE_SYSTEM, 0x803, METHOD_BUFFERED, FILE_WRITE_DATA)
#define IOCTL_BTRFSKM_GET_TELEMETRY \
    CTL_CODE(FILE_DEVICE_DISK_FILE_SYSTEM, 0x804, METHOD_BUFFERED, FILE_READ_DATA)

#define BTRFSKM_TELEMETRY_RING_CAP 64U

typedef struct _BTRFSKM_STATUS_INFO {
    ULONG Version;
    ULONG MountedVolumes;
    ULONG Registered;
    ULONG DeviceCount;
    ULONG ControlRefCount;
    ULONG ControlAttached;
    ULONG ExtraDevRefSum;
    ULONG ExtraDevAttached;
} BTRFSKM_STATUS_INFO;

typedef struct _BTRFSKM_DEVDRV_CONFIG {
    ULONG Mode;
    ULONG ReservedFlags;
    ULONG ResetTelemetry;
    ULONG Reserved;
} BTRFSKM_DEVDRV_CONFIG;

typedef struct _BTRFSKM_TELEMETRY_EVENT {
    ULONG Seq;
    ULONG Kind;
    ULONG Code;
    ULONG RequestorMode;
    ULONG Param1;
    ULONG Param2;
    ULONG Param3;
    LONG  Status;
} BTRFSKM_TELEMETRY_EVENT;

typedef struct _BTRFSKM_TELEMETRY_SNAPSHOT {
    ULONG DevDriveMode;
    ULONG LastMountedTrusted;
    ULONG QueryPersistentCount;
    ULONG SetPersistentCount;
    ULONG LastQueryFlagMask;
    ULONG LastQueryReturnedFlags;
    ULONG LastSetFlagMask;
    ULONG LastSetVolumeFlags;
    ULONG TotalEvents;
    ULONG ReturnedEvents;
    BTRFSKM_TELEMETRY_EVENT Events[BTRFSKM_TELEMETRY_RING_CAP];
} BTRFSKM_TELEMETRY_SNAPSHOT;

static double g_QpcFreq = 0.0;

static void InitTimer(void) {
    LARGE_INTEGER f;
    QueryPerformanceFrequency(&f);
    g_QpcFreq = (double)f.QuadPart;
}

static double NowSec(void) {
    LARGE_INTEGER t;
    QueryPerformanceCounter(&t);
    return (double)t.QuadPart / g_QpcFreq;
}

/* ===================== Driver Control Commands ===================== */

static int CmdStatus(void) {
    HANDLE h = CreateFileW(L"\\\\.\\BtrfsKm", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                           NULL, OPEN_EXISTING, 0, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        fprintf(stderr, "Open \\\\.\\BtrfsKm failed: err=%lu\n", GetLastError());
        return 1;
    }
    BTRFSKM_STATUS_INFO info = { 0 };
    DWORD ret = 0;
    BOOL ok = DeviceIoControl(h, IOCTL_BTRFSKM_STATUS, NULL, 0, &info, sizeof(info), &ret, NULL);
    DWORD err = GetLastError();
    CloseHandle(h);
    if (!ok) {
        fprintf(stderr, "IOCTL_BTRFSKM_STATUS failed: err=%lu\n", err);
        return 1;
    }
    printf("{\"version\":%lu,\"mountedVolumes\":%lu,\"registered\":%lu,\"deviceCount\":%lu,\"controlRef\":%lu,\"controlAttached\":%lu,\"extraRef\":%lu,\"extraAttached\":%lu}\n",
           info.Version, info.MountedVolumes, info.Registered,
           info.DeviceCount, info.ControlRefCount, info.ControlAttached,
           info.ExtraDevRefSum, info.ExtraDevAttached);
    return 0;
}

static int CmdUnregister(void) {
    HANDLE h = CreateFileW(L"\\\\.\\BtrfsKm", GENERIC_READ | GENERIC_WRITE,
                           FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        fprintf(stderr, "Open \\\\.\\BtrfsKm failed: err=%lu\n", GetLastError());
        return 1;
    }
    DWORD ret = 0;
    BOOL ok = DeviceIoControl(h, IOCTL_BTRFSKM_UNREGISTER, NULL, 0, NULL, 0, &ret, NULL);
    DWORD err = GetLastError();
    CloseHandle(h);
    if (!ok) {
        fprintf(stderr, "IOCTL_BTRFSKM_UNREGISTER failed: err=%lu\n", err);
        return 1;
    }
    printf("Unregistered BtrfsKm filesystem cleanly.\n");
    return 0;
}

static int CmdDismount(const wchar_t* driveLetter) {
    wchar_t devPath[32];
    swprintf(devPath, 32, L"\\\\.\\%c:", driveLetter[0]);
    HANDLE h = CreateFileW(devPath, GENERIC_READ | GENERIC_WRITE,
                           FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        fprintf(stderr, "Open %ls failed: err=%lu\n", devPath, GetLastError());
        return 1;
    }
    DWORD ret = 0;
    DeviceIoControl(h, FSCTL_LOCK_VOLUME, NULL, 0, NULL, 0, &ret, NULL);
    BOOL ok = DeviceIoControl(h, FSCTL_DISMOUNT_VOLUME, NULL, 0, NULL, 0, &ret, NULL);
    DWORD err = GetLastError();
    CloseHandle(h);
    if (!ok) {
        fprintf(stderr, "FSCTL_DISMOUNT_VOLUME on %ls failed: err=%lu\n", devPath, err);
        return 1;
    }
    printf("Dismounted %ls cleanly.\n", devPath);
    return 0;
}

/* ===================== SHA-256 & Functional Verification ===================== */

static int ComputeFileSha256(const wchar_t* path, uint64_t* outSize, char outHex[65]) {
    BCRYPT_ALG_HANDLE hAlg = NULL;
    BCRYPT_HASH_HANDLE hHash = NULL;
    BYTE hash[32];
    BYTE* buf = NULL;
    HANDLE hFile = INVALID_HANDLE_VALUE;
    int rc = -1;

    if (BCryptOpenAlgorithmProvider(&hAlg, BCRYPT_SHA256_ALGORITHM, NULL, 0) != 0) goto cleanup;
    if (BCryptCreateHash(hAlg, &hHash, NULL, 0, NULL, 0, 0) != 0) goto cleanup;

    hFile = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING,
                        FILE_ATTRIBUTE_NORMAL | FILE_FLAG_SEQUENTIAL_SCAN, NULL);
    if (hFile == INVALID_HANDLE_VALUE) goto cleanup;

    buf = (BYTE*)malloc(1024 * 1024);
    if (!buf) goto cleanup;

    uint64_t total = 0;
    for (;;) {
        DWORD got = 0;
        if (!ReadFile(hFile, buf, 1024 * 1024, &got, NULL)) goto cleanup;
        if (got == 0) break;
        if (BCryptHashData(hHash, buf, got, 0) != 0) goto cleanup;
        total += got;
    }
    if (BCryptFinishHash(hHash, hash, 32, 0) != 0) goto cleanup;

    static const char hex[] = "0123456789abcdef";
    for (int i = 0; i < 32; i++) {
        outHex[i * 2] = hex[(hash[i] >> 4) & 0xF];
        outHex[i * 2 + 1] = hex[hash[i] & 0xF];
    }
    outHex[64] = '\0';
    *outSize = total;
    rc = 0;

cleanup:
    if (buf) free(buf);
    if (hFile != INVALID_HANDLE_VALUE) CloseHandle(hFile);
    if (hHash) BCryptDestroyHash(hHash);
    if (hAlg) BCryptCloseAlgorithmProvider(hAlg, 0);
    return rc;
}

static void JoinPath(wchar_t* dst, size_t cap, const wchar_t* root, const char* relUtf8) {
    wchar_t relW[512];
    int n = MultiByteToWideChar(CP_UTF8, 0, relUtf8, -1, relW, 512);
    for (int i = 0; i < n; i++) {
        if (relW[i] == L'/') relW[i] = L'\\';
    }
    size_t rlen = wcslen(root);
    if (rlen > 0 && root[rlen - 1] == L'\\') {
        swprintf(dst, cap, L"%ls%ls", root, relW);
    } else {
        swprintf(dst, cap, L"%ls\\%ls", root, relW);
    }
}

static int CmdVerify(const wchar_t* root, const wchar_t* manifestPath) {
    /* Read manifest.json */
    HANDLE hM = CreateFileW(manifestPath, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
    if (hM == INVALID_HANDLE_VALUE) {
        fprintf(stderr, "Cannot open manifest %ls: err=%lu\n", manifestPath, GetLastError());
        return 1;
    }
    DWORD mSize = GetFileSize(hM, NULL);
    char* json = (char*)malloc(mSize + 1);
    DWORD got = 0;
    ReadFile(hM, json, mSize, &got, NULL);
    json[got] = '\0';
    CloseHandle(hM);

    int checked = 0, failed = 0;
    const char* p = json;
    while ((p = strstr(p, "\"path\"")) != NULL) {
        char rel[256] = { 0 };
        char expHash[65] = { 0 };
        uint64_t expSize = 0;

        const char* q1 = strchr(p + 6, '\"');
        if (!q1) break;
        const char* q2 = strchr(q1 + 1, '\"');
        if (!q2 || (q2 - q1 - 1) >= (int)sizeof(rel)) break;
        memcpy(rel, q1 + 1, q2 - q1 - 1);

        const char* sp = strstr(q2, "\"size\"");
        if (!sp) break;
        sp = strchr(sp + 6, ':');
        if (!sp) break;
        expSize = _strtoui64(sp + 1, NULL, 10);

        const char* hp = strstr(sp, "\"sha256\"");
        if (!hp) break;
        const char* h1 = strchr(hp + 8, '\"');
        const char* h2 = h1 ? strchr(h1 + 1, '\"') : NULL;
        if (!h2 || (h2 - h1 - 1) != 64) break;
        memcpy(expHash, h1 + 1, 64);
        expHash[64] = '\0';

        wchar_t fullPath[1024];
        JoinPath(fullPath, 1024, root, rel);

        uint64_t gotSize = 0;
        char gotHash[65] = { 0 };
        if (ComputeFileSha256(fullPath, &gotSize, gotHash) != 0) {
            fprintf(stderr, "FAIL read %s (err=%lu)\n", rel, GetLastError());
            failed++;
        } else if (gotSize != expSize || _stricmp(gotHash, expHash) != 0) {
            fprintf(stderr, "FAIL hash/size %s: got (%llu, %s) want (%llu, %s)\n",
                    rel, (unsigned long long)gotSize, gotHash, (unsigned long long)expSize, expHash);
            failed++;
        }
        checked++;
        p = h2 + 1;
    }
    free(json);

    /* Extra functional checks */
    int extraFailed = 0;

    /* 1. Case-insensitive path lookup */
    {
        wchar_t p1[1024], p2[1024];
        JoinPath(p1, 1024, root, "FUNC/CASETEST_MIXED.TXT");
        JoinPath(p2, 1024, root, "FUNC/NESTED/LEVEL1/LEVEL2/LEVEL3/DEEP.TXT");
        uint64_t sz1 = 0, sz2 = 0;
        char h1[65], h2[65];
        if (ComputeFileSha256(p1, &sz1, h1) != 0 || sz1 == 0) {
            fprintf(stderr, "FAIL case-insensitive CaseTest_MixEd.Txt\n");
            extraFailed++;
        }
        if (ComputeFileSha256(p2, &sz2, h2) != 0 || sz2 == 0) {
            fprintf(stderr, "FAIL case-insensitive deep nested file\n");
            extraFailed++;
        }
    }

    /* 2. Wildcard directory enumeration (many\file_049*.txt -> 10 files) */
    {
        wchar_t pat[1024];
        JoinPath(pat, 1024, root, "many/file_049*.txt");
        WIN32_FIND_DATAW fd;
        HANDLE hf = FindFirstFileW(pat, &fd);
        int wcCount = 0;
        if (hf != INVALID_HANDLE_VALUE) {
            do {
                wcCount++;
            } while (FindNextFileW(hf, &fd));
            FindClose(hf);
        }
        if (wcCount != 10) {
            fprintf(stderr, "FAIL wildcard many\\file_049*.txt count=%d want=10\n", wcCount);
            extraFailed++;
        }
    }

    /* 3. Sparse hole zero check: [4096, 524288) in func/sparse.bin must be all zeros */
    {
        wchar_t spPath[1024];
        JoinPath(spPath, 1024, root, "func/sparse.bin");
        HANDLE hf = CreateFileW(spPath, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, 0, NULL);
        if (hf == INVALID_HANDLE_VALUE) {
            fprintf(stderr, "FAIL open sparse.bin\n");
            extraFailed++;
        } else {
            LARGE_INTEGER off;
            off.QuadPart = 4096;
            SetFilePointerEx(hf, off, NULL, FILE_BEGIN);
            DWORD holeLen = 524288 - 4096;
            BYTE* buf = (BYTE*)malloc(holeLen);
            DWORD rd = 0;
            BOOL ok = ReadFile(hf, buf, holeLen, &rd, NULL);
            if (!ok || rd != holeLen) {
                fprintf(stderr, "FAIL read sparse hole rd=%lu\n", rd);
                extraFailed++;
            } else {
                for (DWORD i = 0; i < holeLen; i++) {
                    if (buf[i] != 0) {
                        fprintf(stderr, "FAIL sparse hole non-zero at %lu\n", i);
                        extraFailed++;
                        break;
                    }
                }
            }
            free(buf);
            CloseHandle(hf);
        }
    }

    /* 4. Read-only write protection check */
    {
        wchar_t roPath[1024];
        JoinPath(roPath, 1024, root, "func/write_should_fail.txt");
        HANDLE hf = CreateFileW(roPath, GENERIC_WRITE, 0, NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
        DWORD err = GetLastError();
        if (hf != INVALID_HANDLE_VALUE) {
            CloseHandle(hf);
            fprintf(stderr, "FAIL read-only write succeeded unexpectedly!\n");
            extraFailed++;
        } else if (err != ERROR_WRITE_PROTECT && err != ERROR_ACCESS_DENIED) {
            fprintf(stderr, "FAIL read-only expected ERROR_WRITE_PROTECT, got err=%lu\n", err);
            extraFailed++;
        }
    }

    /* 5. Volume filesystem name check */
    wchar_t volRoot[32];
    swprintf(volRoot, 32, L"%c:\\", root[0]);
    wchar_t volName[64] = { 0 }, fsName[64] = { 0 };
    DWORD serial = 0, maxComp = 0, fsFlags = 0;
    BOOL volOk = GetVolumeInformationW(volRoot, volName, 64, &serial, &maxComp, &fsFlags, fsName, 64);

    printf("{\"filesChecked\":%d,\"fileFailures\":%d,\"extraFailures\":%d,\"volumeOk\":%s,\"volumeLabel\":\"%ls\",\"driveFormat\":\"%ls\"}\n",
           checked, failed, extraFailed, volOk ? "true" : "false", volName, fsName);

    return (failed == 0 && extraFailed == 0) ? 0 : 1;
}

/* ===================== Benchmarks ===================== */

static double BenchSeqRead(const wchar_t* path, DWORD blockSize, BOOL noBuffering, int iters, uint64_t* outTotalBytes) {
    DWORD flags = noBuffering ? FILE_FLAG_NO_BUFFERING : FILE_FLAG_SEQUENTIAL_SCAN;
    BYTE* buf = (BYTE*)VirtualAlloc(NULL, blockSize, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    uint64_t totalBytes = 0;

    if (!noBuffering) {
        /* Warm up OS cache once before measuring hot cached read */
        HANDLE hw = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, flags, NULL);
        if (hw != INVALID_HANDLE_VALUE) {
            DWORD rd = 0;
            while (ReadFile(hw, buf, blockSize, &rd, NULL) && rd > 0) {}
            CloseHandle(hw);
        }
    }

    double t0 = NowSec();
    for (int it = 0; it < iters; it++) {
        HANDLE h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, flags, NULL);
        if (h == INVALID_HANDLE_VALUE) {
            fprintf(stderr, "BenchSeqRead open failed: err=%lu\n", GetLastError());
            VirtualFree(buf, 0, MEM_RELEASE);
            return -1.0;
        }
        DWORD rd = 0;
        while (ReadFile(h, buf, blockSize, &rd, NULL) && rd > 0) {
            totalBytes += rd;
        }
        CloseHandle(h);
    }
    double elapsed = NowSec() - t0;
    VirtualFree(buf, 0, MEM_RELEASE);
    *outTotalBytes = totalBytes;
    return ((double)totalBytes / (1024.0 * 1024.0)) / elapsed;
}

static double BenchRandom4K(const wchar_t* path, BOOL noBuffering, int ops, double* outAvgUs) {
    DWORD flags = noBuffering ? FILE_FLAG_NO_BUFFERING : FILE_FLAG_RANDOM_ACCESS;
    BYTE* buf = (BYTE*)VirtualAlloc(NULL, 4096, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);

    if (!noBuffering) {
        /* Warm entire 32 MiB file into Windows Cache Manager */
        BYTE* wbuf = (BYTE*)VirtualAlloc(NULL, 1024 * 1024, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
        HANDLE hw = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_FLAG_SEQUENTIAL_SCAN, NULL);
        if (hw != INVALID_HANDLE_VALUE) {
            DWORD rd = 0;
            while (ReadFile(hw, wbuf, 1024 * 1024, &rd, NULL) && rd > 0) {}
            CloseHandle(hw);
        }
        VirtualFree(wbuf, 0, MEM_RELEASE);
    }

    HANDLE h = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, flags, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        fprintf(stderr, "BenchRandom4K open failed: err=%lu\n", GetLastError());
        VirtualFree(buf, 0, MEM_RELEASE);
        return -1.0;
    }

    LARGE_INTEGER fsz;
    GetFileSizeEx(h, &fsz);
    uint64_t numBlocks = (uint64_t)fsz.QuadPart / 4096ULL;

    /* For cached read, issue 1 tiny read first so PrivateCacheMap is initialized, then all 4000 ops hit FastIoRead! */
    if (!noBuffering) {
        DWORD rd0 = 0;
        ReadFile(h, buf, 4096, &rd0, NULL);
    }

    uint64_t state = 0x123456789ABCDEF0ULL;
    double t0 = NowSec();
    for (int i = 0; i < ops; i++) {
        state ^= state >> 12;
        state ^= state << 25;
        state ^= state >> 27;
        uint64_t blk = (state * 0x2545F4914F6CDD1DULL) % numBlocks;

        OVERLAPPED ov;
        ZeroMemory(&ov, sizeof(ov));
        uint64_t off = blk * 4096ULL;
        ov.Offset = (DWORD)(off & 0xFFFFFFFFULL);
        ov.OffsetHigh = (DWORD)(off >> 32);

        DWORD rd = 0;
        if (!ReadFile(h, buf, 4096, &rd, &ov) || rd != 4096) {
            fprintf(stderr, "BenchRandom4K ReadFile failed at op=%d err=%lu rd=%lu\n", i, GetLastError(), rd);
            CloseHandle(h);
            VirtualFree(buf, 0, MEM_RELEASE);
            return -1.0;
        }
    }
    double elapsed = NowSec() - t0;
    CloseHandle(h);
    VirtualFree(buf, 0, MEM_RELEASE);
    *outAvgUs = (elapsed * 1e6) / (double)ops;
    return (double)ops / elapsed;
}

typedef struct _CONC_ARG {
    wchar_t path[1024];
    BOOL noBuffering;
    int iters;
    uint64_t bytesRead;
    int err;
} CONC_ARG;

static DWORD WINAPI ConcWorker(LPVOID param) {
    CONC_ARG* arg = (CONC_ARG*)param;
    DWORD flags = arg->noBuffering ? FILE_FLAG_NO_BUFFERING : FILE_FLAG_SEQUENTIAL_SCAN;
    DWORD blk = 256 * 1024;
    BYTE* buf = (BYTE*)VirtualAlloc(NULL, blk, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    uint64_t total = 0;

    for (int it = 0; it < arg->iters; it++) {
        HANDLE h = CreateFileW(arg->path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, flags, NULL);
        if (h == INVALID_HANDLE_VALUE) {
            arg->err = (int)GetLastError();
            break;
        }
        DWORD rd = 0;
        while (ReadFile(h, buf, blk, &rd, NULL) && rd > 0) {
            total += rd;
        }
        CloseHandle(h);
    }
    VirtualFree(buf, 0, MEM_RELEASE);
    arg->bytesRead = total;
    return 0;
}

static double BenchConcurrent4(const wchar_t* root, BOOL noBuffering, int iters) {
    CONC_ARG args[4];
    HANDLE threads[4];

    for (int i = 0; i < 4; i++) {
        char rel[64];
        snprintf(rel, sizeof(rel), "bench/conc_%d.bin", i);
        ZeroMemory(&args[i], sizeof(args[i]));
        JoinPath(args[i].path, 1024, root, rel);
        args[i].noBuffering = noBuffering;
        args[i].iters = iters;

        if (!noBuffering) {
            BYTE* wbuf = (BYTE*)VirtualAlloc(NULL, 1024 * 1024, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
            HANDLE hw = CreateFileW(args[i].path, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_FLAG_SEQUENTIAL_SCAN, NULL);
            if (hw != INVALID_HANDLE_VALUE) {
                DWORD rd = 0;
                while (ReadFile(hw, wbuf, 1024 * 1024, &rd, NULL) && rd > 0) {}
                CloseHandle(hw);
            }
            VirtualFree(wbuf, 0, MEM_RELEASE);
        }
    }

    double t0 = NowSec();
    for (int i = 0; i < 4; i++) {
        threads[i] = CreateThread(NULL, 0, ConcWorker, &args[i], 0, NULL);
    }
    WaitForMultipleObjects(4, threads, TRUE, INFINITE);
    double elapsed = NowSec() - t0;

    uint64_t totalBytes = 0;
    for (int i = 0; i < 4; i++) {
        CloseHandle(threads[i]);
        totalBytes += args[i].bytesRead;
    }
    return ((double)totalBytes / (1024.0 * 1024.0)) / elapsed;
}

static void BenchDirAndStat(const wchar_t* root, int iters,
                            double* outEnumMs, double* outEnumOps,
                            double* outStatMs, double* outStatOps,
                            int* outCount) {
    wchar_t dirPat[1024];
    JoinPath(dirPat, 1024, root, "many/*");

    wchar_t names[600][64];
    int count = 0;

    /* Measure directory enumeration */
    double t0 = NowSec();
    for (int it = 0; it < iters; it++) {
        WIN32_FIND_DATAW fd;
        HANDLE hf = FindFirstFileExW(dirPat, FindExInfoBasic, &fd, FindExSearchNameMatch, NULL, FIND_FIRST_EX_LARGE_FETCH);
        int c = 0;
        if (hf != INVALID_HANDLE_VALUE) {
            do {
                if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
                if (it == 0 && c < 600) {
                    wcsncpy_s(names[c], 64, fd.cFileName, _TRUNCATE);
                }
                c++;
            } while (FindNextFileW(hf, &fd));
            FindClose(hf);
        }
        count = c;
    }
    double enumElapsed = NowSec() - t0;

    /* Measure Stat (GetFileAttributesExW) across all 500 files */
    wchar_t baseDir[1024];
    JoinPath(baseDir, 1024, root, "many");

    double t1 = NowSec();
    for (int it = 0; it < iters; it++) {
        for (int i = 0; i < count; i++) {
            wchar_t fpath[1024];
            WIN32_FILE_ATTRIBUTE_DATA attr;
            swprintf(fpath, 1024, L"%ls\\%ls", baseDir, names[i]);
            GetFileAttributesExW(fpath, GetFileExInfoStandard, &attr);
        }
    }
    double statElapsed = NowSec() - t1;

    *outCount = count;
    *outEnumMs = (enumElapsed * 1000.0) / iters;
    *outEnumOps = ((double)count * iters) / enumElapsed;
    *outStatMs = (statElapsed * 1000.0) / iters;
    *outStatOps = ((double)count * iters) / statElapsed;
}

static int CmdBench(const wchar_t* root, const char* label) {
    wchar_t seqPath[1024];
    JoinPath(seqPath, 1024, root, "bench/seq32m.bin");

    uint64_t bytes = 0;
    double seqNoBufMBs = BenchSeqRead(seqPath, 1024 * 1024, TRUE, 3, &bytes);
    double seqCached1MBs = BenchSeqRead(seqPath, 1024 * 1024, FALSE, 5, &bytes);
    double seqCached64KMBs = BenchSeqRead(seqPath, 64 * 1024, FALSE, 5, &bytes);

    double randNoBufUs = 0.0, randCachedUs = 0.0;
    double randNoBufIops = BenchRandom4K(seqPath, TRUE, 4000, &randNoBufUs);
    double randCachedIops = BenchRandom4K(seqPath, FALSE, 4000, &randCachedUs);

    double enumColdMs = 0, enumColdOps = 0, statColdMs = 0, statColdOps = 0;
    double enumHotMs = 0, enumHotOps = 0, statHotMs = 0, statHotOps = 0;
    int dirCount = 0;
    BenchDirAndStat(root, 1, &enumColdMs, &enumColdOps, &statColdMs, &statColdOps, &dirCount);
    BenchDirAndStat(root, 5, &enumHotMs, &enumHotOps, &statHotMs, &statHotOps, &dirCount);

    double concNoBufMBs = BenchConcurrent4(root, TRUE, 2);
    double concCachedMBs = BenchConcurrent4(root, FALSE, 5);

    printf("{\n"
           "  \"label\": \"%s\",\n"
           "  \"seq32MiB_NoBuffering_1MiB_MBs\": %.2f,\n"
           "  \"seq32MiB_Cached_1MiB_MBs\": %.2f,\n"
           "  \"seq32MiB_Cached_64KiB_MBs\": %.2f,\n"
           "  \"rand4KiB_NoBuffering_IOPS\": %.1f,\n"
           "  \"rand4KiB_NoBuffering_AvgUs\": %.2f,\n"
           "  \"rand4KiB_CachedFastIo_IOPS\": %.1f,\n"
           "  \"rand4KiB_CachedFastIo_AvgUs\": %.2f,\n"
           "  \"dir500_Count\": %d,\n"
           "  \"dir500_Enum_First_Ms\": %.3f,\n"
           "  \"dir500_Enum_Hot_Ms\": %.3f,\n"
           "  \"dir500_Enum_Hot_EntriesPerSec\": %.1f,\n"
           "  \"dir500_Stat_First_Ms\": %.3f,\n"
           "  \"dir500_Stat_Hot_Ms\": %.3f,\n"
           "  \"dir500_Stat_Hot_OpsPerSec\": %.1f,\n"
           "  \"conc4x8MiB_NoBuffering_MBs\": %.2f,\n"
           "  \"conc4x8MiB_Cached_MBs\": %.2f\n"
           "}\n",
           label,
           seqNoBufMBs, seqCached1MBs, seqCached64KMBs,
           randNoBufIops, randNoBufUs,
           randCachedIops, randCachedUs,
           dirCount,
           enumColdMs, enumHotMs, enumHotOps,
           statColdMs, statHotMs, statHotOps,
           concNoBufMBs, concCachedMBs);
    return 0;
}

static int CmdRawBench(const wchar_t* devPath, uint64_t startOffsetBytes) {
    HANDLE h = CreateFileW(devPath, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                           NULL, OPEN_EXISTING, FILE_FLAG_NO_BUFFERING, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        fprintf(stderr, "Open raw %ls failed: err=%lu\n", devPath, GetLastError());
        return 1;
    }

    /* 32 MiB sequential 1 MiB read x 3 iters */
    DWORD blk = 1024 * 1024;
    BYTE* buf = (BYTE*)VirtualAlloc(NULL, blk, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    uint64_t totalSeq = 0;
    double t0 = NowSec();
    for (int it = 0; it < 3; it++) {
        for (int s = 0; s < 32; s++) {
            OVERLAPPED ov;
            ZeroMemory(&ov, sizeof(ov));
            uint64_t off = startOffsetBytes + (uint64_t)s * blk;
            ov.Offset = (DWORD)(off & 0xFFFFFFFFULL);
            ov.OffsetHigh = (DWORD)(off >> 32);
            DWORD rd = 0;
            if (!ReadFile(h, buf, blk, &rd, &ov) || rd != blk) {
                fprintf(stderr, "Raw seq read failed err=%lu\n", GetLastError());
                VirtualFree(buf, 0, MEM_RELEASE);
                CloseHandle(h);
                return 1;
            }
            totalSeq += rd;
        }
    }
    double seqMBs = ((double)totalSeq / (1024.0 * 1024.0)) / (NowSec() - t0);

    /* 4000 x 4 KiB random read across 32 MiB window */
    uint64_t state = 0x123456789ABCDEF0ULL;
    double t1 = NowSec();
    for (int i = 0; i < 4000; i++) {
        state ^= state >> 12;
        state ^= state << 25;
        state ^= state >> 27;
        uint64_t blkIdx = (state * 0x2545F4914F6CDD1DULL) % 8192ULL;
        OVERLAPPED ov;
        ZeroMemory(&ov, sizeof(ov));
        uint64_t off = startOffsetBytes + blkIdx * 4096ULL;
        ov.Offset = (DWORD)(off & 0xFFFFFFFFULL);
        ov.OffsetHigh = (DWORD)(off >> 32);
        DWORD rd = 0;
        if (!ReadFile(h, buf, 4096, &rd, &ov) || rd != 4096) {
            fprintf(stderr, "Raw rand4k failed err=%lu\n", GetLastError());
            VirtualFree(buf, 0, MEM_RELEASE);
            CloseHandle(h);
            return 1;
        }
    }
    double randSec = NowSec() - t1;
    double randIops = 4000.0 / randSec;
    double randUs = (randSec * 1e6) / 4000.0;

    VirtualFree(buf, 0, MEM_RELEASE);
    CloseHandle(h);
    printf("{\"device\":\"%ls\",\"seq32MiB_NoBuffering_1MiB_MBs\":%.2f,\"rand4KiB_NoBuffering_IOPS\":%.1f,\"rand4KiB_NoBuffering_AvgUs\":%.2f}\n",
           devPath, seqMBs, randIops, randUs);
    return 0;
}

static const char* DecodeFsctlName(ULONG code) {
    switch (code) {
    case FSCTL_LOCK_VOLUME:                   return "FSCTL_LOCK_VOLUME";
    case FSCTL_UNLOCK_VOLUME:                 return "FSCTL_UNLOCK_VOLUME";
    case FSCTL_DISMOUNT_VOLUME:               return "FSCTL_DISMOUNT_VOLUME";
    case FSCTL_IS_VOLUME_MOUNTED:             return "FSCTL_IS_VOLUME_MOUNTED";
    case FSCTL_IS_VOLUME_DIRTY:               return "FSCTL_IS_VOLUME_DIRTY";
    case FSCTL_ALLOW_EXTENDED_DASD_IO:        return "FSCTL_ALLOW_EXTENDED_DASD_IO";
    case FSCTL_QUERY_PERSISTENT_VOLUME_STATE: return "FSCTL_QUERY_PERSISTENT_VOLUME_STATE";
    case FSCTL_SET_PERSISTENT_VOLUME_STATE:   return "FSCTL_SET_PERSISTENT_VOLUME_STATE";
    case FSCTL_GET_RETRIEVAL_POINTERS:        return "FSCTL_GET_RETRIEVAL_POINTERS";
    case FSCTL_QUERY_USN_JOURNAL:             return "FSCTL_QUERY_USN_JOURNAL";
    case FSCTL_GET_REPARSE_POINT:             return "FSCTL_GET_REPARSE_POINT";
    case FSCTL_GET_OBJECT_ID:                 return "FSCTL_GET_OBJECT_ID";
    default:                                  return "FSCTL_OTHER";
    }
}

static const char* DecodeVolInfoClass(ULONG cls) {
    switch (cls) {
    case 1: return "FileFsVolumeInformation";
    case 2: return "FileFsLabelInformation";
    case 3: return "FileFsSizeInformation";
    case 4: return "FileFsDeviceInformation";
    case 5: return "FileFsAttributeInformation";
    case 6: return "FileFsControlInformation";
    case 7: return "FileFsFullSizeInformation";
    case 8: return "FileFsObjectIdInformation";
    case 9: return "FileFsDriverPathInformation";
    case 10: return "FileFsVolumeFlagsInformation";
    case 11: return "FileFsSectorSizeInformation";
    case 15: return "FileFsGuidInformation";
    default: return "FileFsOther";
    }
}

static int CmdSetDevDrv(ULONG mode, ULONG resetTelemetry) {
    HANDLE h = CreateFileW(L"\\\\.\\BtrfsKm", GENERIC_READ | GENERIC_WRITE,
                           FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        fprintf(stderr, "Open \\\\.\\BtrfsKm failed: err=%lu\n", GetLastError());
        return 1;
    }
    BTRFSKM_DEVDRV_CONFIG cfg = { mode, 0, resetTelemetry, 0 };
    DWORD ret = 0;
    BOOL ok = DeviceIoControl(h, IOCTL_BTRFSKM_SET_DEVDRV_MODE, &cfg, sizeof(cfg), NULL, 0, &ret, NULL);
    DWORD err = GetLastError();
    CloseHandle(h);
    if (!ok) {
        fprintf(stderr, "IOCTL_BTRFSKM_SET_DEVDRV_MODE failed: err=%lu\n", err);
        return 1;
    }
    printf("{\"setDevDriveMode\":%lu,\"resetTelemetry\":%lu}\n", mode, resetTelemetry);
    return 0;
}

static int CmdDiag(void) {
    HANDLE h = CreateFileW(L"\\\\.\\BtrfsKm", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                           NULL, OPEN_EXISTING, 0, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        fprintf(stderr, "Open \\\\.\\BtrfsKm failed: err=%lu\n", GetLastError());
        return 1;
    }
    BTRFSKM_TELEMETRY_SNAPSHOT snap;
    ZeroMemory(&snap, sizeof(snap));
    DWORD ret = 0;
    BOOL ok = DeviceIoControl(h, IOCTL_BTRFSKM_GET_TELEMETRY, NULL, 0, &snap, sizeof(snap), &ret, NULL);
    DWORD err = GetLastError();
    CloseHandle(h);
    if (!ok) {
        fprintf(stderr, "IOCTL_BTRFSKM_GET_TELEMETRY failed: err=%lu\n", err);
        return 1;
    }
    printf("SUMMARY: mode=%lu lastMountedTrusted=%lu queryPVS=%lu(lastMask=0x%08lX,lastRet=0x%08lX) setPVS=%lu(lastMask=0x%08lX,lastFlags=0x%08lX) totalEv=%lu\n",
           snap.DevDriveMode, snap.LastMountedTrusted,
           snap.QueryPersistentCount, snap.LastQueryFlagMask, snap.LastQueryReturnedFlags,
           snap.SetPersistentCount, snap.LastSetFlagMask, snap.LastSetVolumeFlags,
           snap.TotalEvents);

    ULONG count = snap.ReturnedEvents;
    if (count > BTRFSKM_TELEMETRY_RING_CAP) count = BTRFSKM_TELEMETRY_RING_CAP;
    ULONG startIdx = (snap.TotalEvents > BTRFSKM_TELEMETRY_RING_CAP)
        ? (snap.TotalEvents % BTRFSKM_TELEMETRY_RING_CAP) : 0U;
    for (ULONG i = 0; i < count; i++) {
        const BTRFSKM_TELEMETRY_EVENT* e = &snap.Events[(startIdx + i) % BTRFSKM_TELEMETRY_RING_CAP];
        const char* kindStr = (e->Kind == 1) ? "FSCTL" : (e->Kind == 2) ? "VOLINFO" : (e->Kind == 3) ? "MOUNT" : (e->Kind == 4) ? "DISMOUNT" : "OTHER";
        const char* codeName = (e->Kind == 1) ? DecodeFsctlName(e->Code) : (e->Kind == 2) ? DecodeVolInfoClass(e->Code) : "-";
        const char* modeStr = (e->RequestorMode == 0) ? "KM" : "UM";
        printf("  #%03lu %-8s %-3s 0x%08lX (%-36s) p1=0x%08lX p2=0x%08lX p3=0x%08lX st=0x%08lX\n",
               e->Seq, kindStr, modeStr, e->Code, codeName, e->Param1, e->Param2, e->Param3, (ULONG)e->Status);
    }
    return 0;
}

static int CmdQueryPvs(const wchar_t* driveLetter) {
    wchar_t rootPath[32];
    swprintf(rootPath, 32, L"%c:\\", driveLetter[0]);
    HANDLE h = CreateFileW(rootPath, FILE_READ_ATTRIBUTES | SYNCHRONIZE,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, NULL);
    if (h == INVALID_HANDLE_VALUE) {
        fprintf(stderr, "Open %ls failed: err=%lu\n", rootPath, GetLastError());
        return 1;
    }
    FILE_FS_PERSISTENT_VOLUME_INFORMATION pvi;
    ZeroMemory(&pvi, sizeof(pvi));
    pvi.FlagMask = 0x00006000UL;
    pvi.Version = 1;
    DWORD ret = 0;
    BOOL ok = DeviceIoControl(h, FSCTL_QUERY_PERSISTENT_VOLUME_STATE, &pvi, sizeof(pvi), &pvi, sizeof(pvi), &ret, NULL);
    DWORD err = GetLastError();
    CloseHandle(h);
    if (!ok) {
        fprintf(stderr, "FSCTL_QUERY_PERSISTENT_VOLUME_STATE failed: err=%lu\n", err);
        return 1;
    }
    printf("{\"drive\":\"%c:\",\"volumeFlags\":\"0x%08lX\",\"flagMask\":\"0x%08lX\",\"version\":%lu,\"bytes\":%lu}\n",
           (char)driveLetter[0], pvi.VolumeFlags, pvi.FlagMask, pvi.Version, ret);
    return 0;
}

static int CmdSmallFiles(const wchar_t* root, const char* label, int iters) {
    wchar_t dirPat[1024];
    JoinPath(dirPat, 1024, root, "many/*");

    wchar_t names[600][64];
    int count = 0;
    double tEnum0 = NowSec();
    for (int it = 0; it < iters; it++) {
        WIN32_FIND_DATAW fd;
        HANDLE hf = FindFirstFileExW(dirPat, FindExInfoBasic, &fd, FindExSearchNameMatch, NULL, FIND_FIRST_EX_LARGE_FETCH);
        int c = 0;
        if (hf != INVALID_HANDLE_VALUE) {
            do {
                if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
                if (it == 0 && c < 600) {
                    wcsncpy_s(names[c], 64, fd.cFileName, _TRUNCATE);
                }
                c++;
            } while (FindNextFileW(hf, &fd));
            FindClose(hf);
        }
        count = c;
    }
    double enumMs = ((NowSec() - tEnum0) * 1000.0) / iters;

    wchar_t baseDir[1024];
    JoinPath(baseDir, 1024, root, "many");

    /* 500 x GetFileAttributesExW */
    double tStat0 = NowSec();
    for (int it = 0; it < iters; it++) {
        for (int i = 0; i < count; i++) {
            wchar_t fp[1024];
            WIN32_FILE_ATTRIBUTE_DATA attr;
            swprintf(fp, 1024, L"%ls\\%ls", baseDir, names[i]);
            GetFileAttributesExW(fp, GetFileExInfoStandard, &attr);
        }
    }
    double statMs = ((NowSec() - tStat0) * 1000.0) / iters;

    /* 500 x CreateFileW + ReadFile + CloseHandle (cold first pass vs warm passes) */
    BYTE buf[16384];
    uint64_t bytesFirst = 0;
    double tOpenCold0 = NowSec();
    for (int i = 0; i < count; i++) {
        wchar_t fp[1024];
        swprintf(fp, 1024, L"%ls\\%ls", baseDir, names[i]);
        HANDLE hf = CreateFileW(fp, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
        if (hf != INVALID_HANDLE_VALUE) {
            DWORD rd = 0;
            while (ReadFile(hf, buf, sizeof(buf), &rd, NULL) && rd > 0) {
                bytesFirst += rd;
            }
            CloseHandle(hf);
        }
    }
    double openReadColdMs = (NowSec() - tOpenCold0) * 1000.0;

    uint64_t bytesHot = 0;
    double tOpenHot0 = NowSec();
    for (int it = 0; it < iters; it++) {
        for (int i = 0; i < count; i++) {
            wchar_t fp[1024];
            swprintf(fp, 1024, L"%ls\\%ls", baseDir, names[i]);
            HANDLE hf = CreateFileW(fp, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
            if (hf != INVALID_HANDLE_VALUE) {
                DWORD rd = 0;
                while (ReadFile(hf, buf, sizeof(buf), &rd, NULL) && rd > 0) {
                    bytesHot += rd;
                }
                CloseHandle(hf);
            }
        }
    }
    double openReadHotMs = ((NowSec() - tOpenHot0) * 1000.0) / iters;

    printf("{\n"
           "  \"label\": \"%s\",\n"
           "  \"count\": %d,\n"
           "  \"iters\": %d,\n"
           "  \"findFirstEnum_Ms\": %.3f,\n"
           "  \"findFirstEnum_EntriesPerSec\": %.1f,\n"
           "  \"stat_Ms\": %.3f,\n"
           "  \"stat_OpsPerSec\": %.1f,\n"
           "  \"openReadClose_First_Ms\": %.3f,\n"
           "  \"openReadClose_First_FilesPerSec\": %.1f,\n"
           "  \"openReadClose_Hot_Ms\": %.3f,\n"
           "  \"openReadClose_Hot_FilesPerSec\": %.1f,\n"
           "  \"bytesPerPass\": %llu\n"
           "}\n",
           label, count, iters,
           enumMs, (count * 1000.0) / enumMs,
           statMs, (count * 1000.0) / statMs,
           openReadColdMs, (count * 1000.0) / openReadColdMs,
           openReadHotMs, (count * 1000.0) / openReadHotMs,
           (unsigned long long)bytesFirst);
    return 0;
}

static int CmdSelfTest(const wchar_t* root) {
    int failures = 0;
    wchar_t seqPath[1024], inlinePath[1024], volDev[32];
    JoinPath(seqPath, 1024, root, "bench/seq32m.bin");
    JoinPath(inlinePath, 1024, root, "func/inline.txt");
    swprintf(volDev, 32, L"\\\\.\\%c:", root[0]);

    /* 1. Management IOCTL access-rights check (read-only handle must reject mutating IOCTLs) */
    {
        HANDLE hRo = CreateFileW(L"\\\\.\\BtrfsKm", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                 NULL, OPEN_EXISTING, 0, NULL);
        if (hRo == INVALID_HANDLE_VALUE) {
            fprintf(stderr, "SELFTEST FAIL: open \\\\.\\BtrfsKm RO err=%lu\n", GetLastError());
            failures++;
        } else {
            BTRFSKM_DEVDRV_CONFIG cfg = { 0, 0, 0, 0 };
            DWORD ret = 0;
            BOOL okSet = DeviceIoControl(hRo, IOCTL_BTRFSKM_SET_DEVDRV_MODE, &cfg, sizeof(cfg), NULL, 0, &ret, NULL);
            DWORD errSet = GetLastError();
            BOOL okUnreg = DeviceIoControl(hRo, IOCTL_BTRFSKM_UNREGISTER, NULL, 0, NULL, 0, &ret, NULL);
            DWORD errUnreg = GetLastError();
            BTRFSKM_STATUS_INFO stInfo = { 0 };
            BOOL okSt = DeviceIoControl(hRo, IOCTL_BTRFSKM_STATUS, NULL, 0, &stInfo, sizeof(stInfo), &ret, NULL);
            CloseHandle(hRo);
            if (okSet || errSet != ERROR_ACCESS_DENIED) {
                fprintf(stderr, "SELFTEST FAIL: RO handle SET_DEVDRV_MODE ok=%d err=%lu\n", okSet, errSet);
                failures++;
            }
            if (okUnreg || errUnreg != ERROR_ACCESS_DENIED) {
                fprintf(stderr, "SELFTEST FAIL: RO handle UNREGISTER ok=%d err=%lu\n", okUnreg, errUnreg);
                failures++;
            }
            if (!okSt) {
                fprintf(stderr, "SELFTEST FAIL: RO handle STATUS failed\n");
                failures++;
            }
        }
    }

    /* 2. Byte-range lock enforcement on both cached/FastIo reads and NO_BUFFERING direct reads */
    {
        HANDLE h1 = CreateFileW(seqPath, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
        HANDLE h2 = CreateFileW(seqPath, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
        HANDLE h3 = CreateFileW(seqPath, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_FLAG_NO_BUFFERING, NULL);
        BYTE* buf = (BYTE*)VirtualAlloc(NULL, 4096, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
        if (h1 == INVALID_HANDLE_VALUE || h2 == INVALID_HANDLE_VALUE || h3 == INVALID_HANDLE_VALUE || !buf) {
            fprintf(stderr, "SELFTEST FAIL: open seq32m handles err=%lu\n", GetLastError());
            failures++;
        } else {
            DWORD rd = 0;
            /* Warm cache so h2 hits FastIoRead path */
            ReadFile(h2, buf, 4096, &rd, NULL);

            OVERLAPPED lockOv;
            ZeroMemory(&lockOv, sizeof(lockOv));
            if (!LockFileEx(h1, LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY, 0, 4096, 0, &lockOv)) {
                fprintf(stderr, "SELFTEST FAIL: LockFileEx failed err=%lu\n", GetLastError());
                failures++;
            } else {
                /* Owner h1 must still read locked range */
                OVERLAPPED ov;
                ZeroMemory(&ov, sizeof(ov));
                if (!ReadFile(h1, buf, 4096, &rd, &ov) || rd != 4096) {
                    fprintf(stderr, "SELFTEST FAIL: owner h1 read failed err=%lu\n", GetLastError());
                    failures++;
                }
                /* Conflicting cached/FastIo read on h2 must fail with ERROR_LOCK_VIOLATION */
                ZeroMemory(&ov, sizeof(ov));
                BOOL ok2 = ReadFile(h2, buf, 4096, &rd, &ov);
                DWORD err2 = GetLastError();
                if (ok2 || err2 != ERROR_LOCK_VIOLATION) {
                    fprintf(stderr, "SELFTEST FAIL: cached h2 read not blocked by lock (ok=%d err=%lu)\n", ok2, err2);
                    failures++;
                }
                /* Conflicting NO_BUFFERING read on h3 must fail with ERROR_LOCK_VIOLATION */
                ZeroMemory(&ov, sizeof(ov));
                BOOL ok3 = ReadFile(h3, buf, 4096, &rd, &ov);
                DWORD err3 = GetLastError();
                if (ok3 || err3 != ERROR_LOCK_VIOLATION) {
                    fprintf(stderr, "SELFTEST FAIL: direct h3 read not blocked by lock (ok=%d err=%lu)\n", ok3, err3);
                    failures++;
                }
                /* Non-overlapping range [4096, 8192) on h2 must succeed */
                ZeroMemory(&ov, sizeof(ov));
                ov.Offset = 4096;
                if (!ReadFile(h2, buf, 4096, &rd, &ov) || rd != 4096) {
                    fprintf(stderr, "SELFTEST FAIL: non-overlapping h2 read failed err=%lu\n", GetLastError());
                    failures++;
                }
                UnlockFileEx(h1, 0, 4096, 0, &lockOv);
                /* After unlock, [0, 4096) on h2 must succeed again */
                ZeroMemory(&ov, sizeof(ov));
                if (!ReadFile(h2, buf, 4096, &rd, &ov) || rd != 4096) {
                    fprintf(stderr, "SELFTEST FAIL: post-unlock h2 read failed err=%lu\n", GetLastError());
                    failures++;
                }
            }
        }
        if (buf) VirtualFree(buf, 0, MEM_RELEASE);
        if (h1 != INVALID_HANDLE_VALUE) CloseHandle(h1);
        if (h2 != INVALID_HANDLE_VALUE) CloseHandle(h2);
        if (h3 != INVALID_HANDLE_VALUE) CloseHandle(h3);
    }

    /* 3. Exclusive FSCTL_LOCK_VOLUME / FSCTL_UNLOCK_VOLUME semantics */
    {
        HANDLE hFile = CreateFileW(inlinePath, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
        HANDLE hVol = CreateFileW(volDev, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
        if (hFile == INVALID_HANDLE_VALUE || hVol == INVALID_HANDLE_VALUE) {
            fprintf(stderr, "SELFTEST FAIL: open inline/vol for lock test err=%lu\n", GetLastError());
            failures++;
        } else {
            DWORD ret = 0;
            /* Must fail while hFile is open */
            BOOL okLockBusy = DeviceIoControl(hVol, FSCTL_LOCK_VOLUME, NULL, 0, NULL, 0, &ret, NULL);
            DWORD errBusy = GetLastError();
            if (okLockBusy || errBusy != ERROR_ACCESS_DENIED) {
                fprintf(stderr, "SELFTEST FAIL: FSCTL_LOCK_VOLUME succeeded while file open (ok=%d err=%lu)\n", okLockBusy, errBusy);
                failures++;
            }
            /* Unlock while unlocked must fail */
            BOOL okUnlockBad = DeviceIoControl(hVol, FSCTL_UNLOCK_VOLUME, NULL, 0, NULL, 0, &ret, NULL);
            if (okUnlockBad) {
                fprintf(stderr, "SELFTEST FAIL: FSCTL_UNLOCK_VOLUME succeeded when not locked\n");
                failures++;
            }
            CloseHandle(hFile);
            hFile = INVALID_HANDLE_VALUE;

            /* Now lock should succeed */
            BOOL okLock = DeviceIoControl(hVol, FSCTL_LOCK_VOLUME, NULL, 0, NULL, 0, &ret, NULL);
            DWORD errLock = GetLastError();
            if (!okLock) {
                fprintf(stderr, "SELFTEST FAIL: FSCTL_LOCK_VOLUME failed when volume idle (err=%lu)\n", errLock);
                failures++;
            } else {
                /* New open while volume is locked must fail with ERROR_ACCESS_DENIED */
                HANDLE hBlocked = CreateFileW(inlinePath, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
                DWORD errBlk = GetLastError();
                if (hBlocked != INVALID_HANDLE_VALUE || errBlk != ERROR_ACCESS_DENIED) {
                    fprintf(stderr, "SELFTEST FAIL: open succeeded during volume lock (h=%p err=%lu)\n", hBlocked, errBlk);
                    if (hBlocked != INVALID_HANDLE_VALUE) CloseHandle(hBlocked);
                    failures++;
                }
                /* Unlock by owner must succeed */
                if (!DeviceIoControl(hVol, FSCTL_UNLOCK_VOLUME, NULL, 0, NULL, 0, &ret, NULL)) {
                    fprintf(stderr, "SELFTEST FAIL: FSCTL_UNLOCK_VOLUME failed err=%lu\n", GetLastError());
                    failures++;
                }
                /* Post-unlock open must succeed */
                HANDLE hAfter = CreateFileW(inlinePath, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
                if (hAfter == INVALID_HANDLE_VALUE) {
                    fprintf(stderr, "SELFTEST FAIL: post-unlock open failed err=%lu\n", GetLastError());
                    failures++;
                } else {
                    CloseHandle(hAfter);
                }
            }
        }
        if (hFile != INVALID_HANDLE_VALUE) CloseHandle(hFile);
        if (hVol != INVALID_HANDLE_VALUE) CloseHandle(hVol);
    }

    /* 4. Streaming directory enumeration completeness (500 files + wildcard + exact match) */
    {
        wchar_t patAll[1024], patWc[1024], patExact[1024];
        JoinPath(patAll, 1024, root, "many/*");
        JoinPath(patWc, 1024, root, "many/file_049*.txt");
        JoinPath(patExact, 1024, root, "func/casetest_mixed.txt");

        WIN32_FIND_DATAW fd;
        int cAll = 0, cWc = 0, cEx = 0;
        HANDLE hf = FindFirstFileW(patAll, &fd);
        if (hf != INVALID_HANDLE_VALUE) {
            do {
                if (wcscmp(fd.cFileName, L".") != 0 && wcscmp(fd.cFileName, L"..") != 0) cAll++;
            } while (FindNextFileW(hf, &fd));
            FindClose(hf);
        }
        hf = FindFirstFileW(patWc, &fd);
        if (hf != INVALID_HANDLE_VALUE) {
            do { cWc++; } while (FindNextFileW(hf, &fd));
            FindClose(hf);
        }
        hf = FindFirstFileW(patExact, &fd);
        if (hf != INVALID_HANDLE_VALUE) {
            do { cEx++; } while (FindNextFileW(hf, &fd));
            FindClose(hf);
        }
        if (cAll != 500 || cWc != 10 || cEx != 1) {
            fprintf(stderr, "SELFTEST FAIL: dir stream counts all=%d(want 500) wc=%d(want 10) exact=%d(want 1)\n", cAll, cWc, cEx);
            failures++;
        }
    }

    printf("{\"selftestFailures\":%d}\n", failures);
    return (failures == 0) ? 0 : 1;
}

int wmain(int argc, wchar_t** argv) {
    InitTimer();
    if (argc < 2) {
        fprintf(stderr, "Usage: btrfs_bench <status|unregister|dismount X:|setdevdrv MODE [RESET]|diag|querypvs X:|verify ROOT MANIFEST|selftest ROOT|bench ROOT LABEL|smallfiles ROOT LABEL [ITERS]|rawbench \\\\.\\PhysicalDriveN OFFSET_MIB>\n");
        return 1;
    }
    if (wcscmp(argv[1], L"status") == 0) {
        return CmdStatus();
    }
    if (wcscmp(argv[1], L"unregister") == 0) {
        return CmdUnregister();
    }
    if (wcscmp(argv[1], L"dismount") == 0 && argc >= 3) {
        return CmdDismount(argv[2]);
    }
    if (wcscmp(argv[1], L"setdevdrv") == 0 && argc >= 3) {
        ULONG mode = wcstoul(argv[2], NULL, 10);
        ULONG reset = (argc >= 4) ? wcstoul(argv[3], NULL, 10) : 0;
        return CmdSetDevDrv(mode, reset);
    }
    if (wcscmp(argv[1], L"diag") == 0) {
        return CmdDiag();
    }
    if (wcscmp(argv[1], L"querypvs") == 0 && argc >= 3) {
        return CmdQueryPvs(argv[2]);
    }
    if (wcscmp(argv[1], L"verify") == 0 && argc >= 4) {
        return CmdVerify(argv[2], argv[3]);
    }
    if (wcscmp(argv[1], L"selftest") == 0 && argc >= 3) {
        return CmdSelfTest(argv[2]);
    }
    if (wcscmp(argv[1], L"bench") == 0 && argc >= 4) {
        char label[128] = { 0 };
        WideCharToMultiByte(CP_UTF8, 0, argv[3], -1, label, sizeof(label), NULL, NULL);
        return CmdBench(argv[2], label);
    }
    if (wcscmp(argv[1], L"smallfiles") == 0 && argc >= 4) {
        char label[128] = { 0 };
        int iters = (argc >= 5) ? _wtoi(argv[4]) : 5;
        if (iters < 1) iters = 1;
        WideCharToMultiByte(CP_UTF8, 0, argv[3], -1, label, sizeof(label), NULL, NULL);
        return CmdSmallFiles(argv[2], label, iters);
    }
    if (wcscmp(argv[1], L"rawbench") == 0 && argc >= 4) {
        uint64_t offMiB = _wcstoui64(argv[3], NULL, 10);
        return CmdRawBench(argv[2], offMiB * 1024ULL * 1024ULL);
    }
    fprintf(stderr, "Unknown command or missing args.\n");
    return 1;
}
