import { afterEach, describe, expect, it, vi } from "vitest";
import { ApiError, api, isVolumeMountedError } from "./client";

function mockJsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

describe("API v1 client", () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it("normalizes null arrays from Go/C# JSON payloads safely", async () => {
    const fetchMock = vi.spyOn(globalThis, "fetch").mockResolvedValueOnce(
      mockJsonResponse({
        controlPlane: "go",
        version: "1.27",
        listenAddr: "127.0.0.1:8787",
        winfspInstalled: true,
        winfspVersion: "2.0",
        freeDriveLetters: null,
        engines: [
          {
            name: "go",
            available: true,
            path: "btrfs-go.exe",
            sizeBytes: 12_000_000,
            backendsRaw: "CRC32C=PCLMULQDQ",
            activeIsa: null,
            supportsMkfs: true,
          },
        ],
      }),
    );

    const sys = await api.getSystem();
    expect(fetchMock).toHaveBeenCalledWith(
      "/api/v1/system",
      expect.objectContaining({ headers: expect.any(Headers) }),
    );
    expect(sys.freeDriveLetters).toEqual([]);
    expect(sys.engines[0].activeIsa).toEqual([]);
  });

  it("parses HTTP 409 VOLUME_MOUNTED errors into ApiError with isVolumeMounted=true", async () => {
    vi.spyOn(globalThis, "fetch").mockResolvedValueOnce(
      mockJsonResponse(
        { error: "volume is currently mounted on Z:", code: "VOLUME_MOUNTED" },
        409,
      ),
    );

    let caught: unknown;
    try {
      await api.runBalance("vol-1", { dusage: 50, engine: "go" });
    } catch (e) {
      caught = e;
    }

    expect(caught).toBeInstanceOf(ApiError);
    expect(isVolumeMountedError(caught)).toBe(true);
    expect((caught as ApiError).status).toBe(409);
    expect((caught as ApiError).code).toBe("VOLUME_MOUNTED");
  });

  it("sends multipart FormData with query params on file upload", async () => {
    const fetchMock = vi
      .spyOn(globalThis, "fetch")
      .mockResolvedValueOnce(mockJsonResponse({ ok: true }));

    const file = new File(["hello btrfs"], "notes.txt", { type: "text/plain" });
    await api.uploadFile(
      "vol-1",
      { path: "/docs/notes.txt", compress: "zstd", nocow: false, engine: "csharp" },
      file,
    );

    expect(fetchMock).toHaveBeenCalledTimes(1);
    const [url, init] = fetchMock.mock.calls[0];
    expect(url).toBe(
      "/api/v1/volumes/vol-1/files/upload?path=%2Fdocs%2Fnotes.txt&compress=zstd&nocow=false&engine=csharp",
    );
    expect(init?.method).toBe("POST");
    expect(init?.body).toBeInstanceOf(FormData);
  });

  it("calls subvol delete with DELETE JSON body and send/receive with exact contract paths", async () => {
    const fetchMock = vi
      .spyOn(globalThis, "fetch")
      .mockResolvedValueOnce(mockJsonResponse({ ok: true }))
      .mockResolvedValueOnce(
        mockJsonResponse({
          ok: true,
          outFile: "C:\\tmp\\snap.stream",
          sizeBytes: 4096,
          output: "sent",
        }),
      );

    await api.deleteSubvol("vol-1", { path: "@old", engine: "zig" });
    await api.sendSubvol("vol-1", {
      subvolPath: "snapshots/s1",
      proto: 2,
      compressed: true,
      outFile: "C:\\tmp\\snap.stream",
      engine: "go",
    });

    expect(fetchMock.mock.calls[0][0]).toBe("/api/v1/volumes/vol-1/subvols");
    expect(fetchMock.mock.calls[0][1]?.method).toBe("DELETE");
    expect(fetchMock.mock.calls[0][1]?.body).toBe(
      JSON.stringify({ path: "@old", engine: "zig" }),
    );
    expect(fetchMock.mock.calls[1][0]).toBe("/api/v1/volumes/vol-1/send");
  });

  it("fetches Defender status with null-safe array normalization and posts exclusions", async () => {
    const fetchMock = vi
      .spyOn(globalThis, "fetch")
      .mockResolvedValueOnce(
        mockJsonResponse({
          available: true,
          isAdmin: true,
          antivirusEnabled: true,
          realTimeProtectionEnabled: true,
          tamperProtected: false,
          canManage: true,
          exclusionPaths: null,
          exclusionProcesses: null,
        }),
      )
      .mockResolvedValueOnce(
        mockJsonResponse({
          ok: true,
          action: "add",
          kind: "path",
          target: "Z:\\",
          status: {
            available: true,
            isAdmin: true,
            antivirusEnabled: true,
            realTimeProtectionEnabled: true,
            tamperProtected: false,
            canManage: true,
            exclusionPaths: ["Z:\\"],
            exclusionProcesses: [],
          },
        }),
      );

    const status = await api.getDefenderStatus();
    expect(fetchMock.mock.calls[0][0]).toBe("/api/v1/defender/status");
    expect(status.exclusionPaths).toEqual([]);
    expect(status.exclusionProcesses).toEqual([]);

    const res = await api.updateDefenderExclusion({
      action: "add",
      kind: "path",
      target: "Z:\\",
      confirmed: true,
    });
    expect(fetchMock.mock.calls[1][0]).toBe("/api/v1/defender/exclusion");
    expect(fetchMock.mock.calls[1][1]?.method).toBe("POST");
    expect(fetchMock.mock.calls[1][1]?.body).toBe(
      JSON.stringify({
        action: "add",
        kind: "path",
        target: "Z:\\",
        confirmed: true,
      }),
    );
    expect(res.status.exclusionPaths).toEqual(["Z:\\"]);
  });

  it("preserves Defender error codes (CONFIRMATION_REQUIRED, UNSAFE_TARGET, ELEVATION_REQUIRED)", async () => {
    vi.spyOn(globalThis, "fetch")
      .mockResolvedValueOnce(
        mockJsonResponse(
          { error: "explicit confirmation required", code: "CONFIRMATION_REQUIRED" },
          400,
        ),
      )
      .mockResolvedValueOnce(
        mockJsonResponse(
          { error: "system root C:\\ cannot be excluded", code: "UNSAFE_TARGET" },
          400,
        ),
      )
      .mockResolvedValueOnce(
        mockJsonResponse(
          { error: "administrator privileges required", code: "ELEVATION_REQUIRED" },
          403,
        ),
      );

    await expect(
      api.updateDefenderExclusion({
        action: "add",
        kind: "path",
        target: "Z:\\",
        confirmed: false,
      }),
    ).rejects.toMatchObject({ status: 400, code: "CONFIRMATION_REQUIRED" });

    await expect(
      api.updateDefenderExclusion({
        action: "add",
        kind: "path",
        target: "C:\\",
        confirmed: true,
      }),
    ).rejects.toMatchObject({ status: 400, code: "UNSAFE_TARGET" });

    await expect(
      api.updateDefenderExclusion({
        action: "add",
        kind: "process",
        target: "btrfs-win-go.exe",
        confirmed: true,
      }),
    ).rejects.toMatchObject({ status: 403, code: "ELEVATION_REQUIRED" });
  });

  it("calls POST /api/v1/volumes/probe and normalizes null partitions safely", async () => {
    const fetchMock = vi
      .spyOn(globalThis, "fetch")
      .mockResolvedValueOnce(
        mockJsonResponse({
          scheme: "gpt",
          partitions: [
            {
              index: 1,
              startOffset: 1048576,
              length: 2 * 1024 ** 3,
              isBtrfs: true,
              name: "Linux filesystem",
              label: "GptBtrfs",
              fsid: "12345678-aaaa-bbbb-cccc-000000000001",
            },
          ],
        }),
      )
      .mockResolvedValueOnce(
        mockJsonResponse({
          scheme: "none",
          partitions: null,
        }),
      );

    const probed = await api.probeVolume("D:\\gpt.img");
    expect(fetchMock.mock.calls[0][0]).toBe("/api/v1/volumes/probe");
    expect(fetchMock.mock.calls[0][1]?.method).toBe("POST");
    expect(fetchMock.mock.calls[0][1]?.body).toBe(JSON.stringify({ path: "D:\\gpt.img" }));
    expect(probed.scheme).toBe("gpt");
    expect(probed.partitions).toHaveLength(1);
    expect(probed.partitions[0].isBtrfs).toBe(true);

    const raw = await api.probeVolume("D:\\raw.img");
    expect(raw.scheme).toBe("none");
    expect(raw.partitions).toEqual([]);
  });

  it("calls POST /api/v1/volumes/{id}/ops/check with repair and data flags", async () => {
    const fetchMock = vi.spyOn(globalThis, "fetch").mockResolvedValueOnce(
      mockJsonResponse({
        ok: true,
        output: "checked 128 tree blocks, 0 errors",
        durationMs: 320,
      }),
    );

    const res = await api.runCheck("vol-check", {
      repair: true,
      data: true,
      engine: "csharp",
    });
    expect(fetchMock.mock.calls[0][0]).toBe("/api/v1/volumes/vol-check/ops/check");
    expect(fetchMock.mock.calls[0][1]?.method).toBe("POST");
    expect(fetchMock.mock.calls[0][1]?.body).toBe(
      JSON.stringify({ repair: true, data: true, engine: "csharp" }),
    );
    expect(res.ok).toBe(true);
    expect(res.output).toContain("0 errors");
  });

  it("supports Phase 9 extended mount fields (uncPrefix, subvol, part, advanced flags)", async () => {
    const fetchMock = vi.spyOn(globalThis, "fetch").mockResolvedValueOnce(
      mockJsonResponse({
        mount: {
          id: "mnt-unc",
          volumeId: "vol-1",
          devices: ["\\\\.\\PhysicalDrive1"],
          mountPoint: "",
          uncPrefix: "\\btrfs\\physvol",
          subvol: "@",
          part: 2,
          hideDotFiles: false,
          caseSensitive: false,
          enableStreams: false,
          enableAcl: false,
          engine: "go",
          readOnly: false,
          sync: false,
          compress: "zstd",
          discard: true,
          volName: "PhysVol",
          pid: 7001,
          startedAt: "2026-12-06T00:00:00Z",
          status: "running",
          logs: null,
        },
      }),
    );

    const mnt = await api.createMount({
      volumeId: "vol-1",
      mountPoint: "",
      uncPrefix: "\\btrfs\\physvol",
      subvol: "@",
      part: 2,
      hideDotFiles: false,
      caseSensitive: false,
      enableStreams: false,
      enableAcl: false,
      engine: "go",
      readOnly: false,
      sync: false,
      compress: "zstd",
      discard: true,
    });

    expect(fetchMock.mock.calls[0][0]).toBe("/api/v1/mounts");
    const sent = JSON.parse(String(fetchMock.mock.calls[0][1]?.body));
    expect(sent).toMatchObject({
      uncPrefix: "\\btrfs\\physvol",
      subvol: "@",
      part: 2,
      hideDotFiles: false,
      caseSensitive: false,
      enableStreams: false,
      enableAcl: false,
    });
    expect(mnt.uncPrefix).toBe("\\btrfs\\physvol");
    expect(mnt.subvol).toBe("@");
    expect(mnt.part).toBe(2);
    expect(mnt.logs).toEqual([]);
  });

  it("propagates explicit subvolId & subvol across all file read/write/xattr/chattr/verity/reflink endpoints", async () => {
    const fetchMock = vi
      .spyOn(globalThis, "fetch")
      .mockImplementation(async () =>
        mockJsonResponse({ ok: true, path: "/", entries: [], xattrs: [], digest: "sha256:abc" }),
      );

    const sv = { subvolId: 256, subvol: "256" };
    await api.listFiles("vol-1", { path: "/src", ...sv, engine: "csharp" });
    await api.mkdir("vol-1", { path: "/src/new", ...sv, engine: "csharp" });
    await api.uploadFile(
      "vol-1",
      { path: "/src/a.txt", compress: "zstd", nocow: false, ...sv, engine: "csharp" },
      new File(["abc"], "a.txt"),
    );
    await api.deleteFile("vol-1", "/src/a.txt", "csharp", sv);
    await api.reflinkFile("vol-1", {
      srcPath: "/src/a.txt",
      dstPath: "/src/b.txt",
      ...sv,
      engine: "csharp",
    });
    await api.getXattrs("vol-1", "/src/a.txt", "csharp", sv);
    await api.setXattr("vol-1", {
      path: "/src/a.txt",
      name: "user.k",
      value: "v",
      ...sv,
      engine: "csharp",
    });
    await api.deleteXattr("vol-1", "/src/a.txt", "user.k", "csharp", sv);
    await api.setChattr("vol-1", { path: "/src/a.txt", flag: "+C", ...sv, engine: "csharp" });
    await api.enableVerity("vol-1", { path: "/src/a.txt", ...sv, engine: "csharp" });
    await api.measureVerity("vol-1", "/src/a.txt", "csharp", sv);

    // Check URL query propagation for GET/DELETE/upload endpoints
    expect(String(fetchMock.mock.calls[0][0])).toContain("subvol=256&subvolId=256");
    expect(String(fetchMock.mock.calls[2][0])).toContain("subvol=256&subvolId=256");
    expect(String(fetchMock.mock.calls[3][0])).toContain("subvol=256&subvolId=256");
    expect(String(fetchMock.mock.calls[5][0])).toContain("subvol=256&subvolId=256");
    expect(String(fetchMock.mock.calls[7][0])).toContain("subvol=256&subvolId=256");
    expect(String(fetchMock.mock.calls[10][0])).toContain("subvol=256&subvolId=256");

    // Check JSON body propagation for mkdir/reflink/setXattr/setChattr/enableVerity
    for (const idx of [1, 4, 6, 8, 9]) {
      const parsed = JSON.parse(String(fetchMock.mock.calls[idx][1]?.body));
      expect(parsed).toMatchObject({ subvol: "256", subvolId: 256 });
    }

    // Check content download URL
    expect(api.getFileContentUrl("vol-1", "/src/a.txt", "256", "csharp", 256)).toContain(
      "subvol=256&subvolId=256",
    );
  });

  it("parses structured mountId and canUnmount from 409 VOLUME_MOUNTED errors", async () => {
    vi.spyOn(globalThis, "fetch").mockResolvedValueOnce(
      mockJsonResponse(
        {
          error: "volume mounted by another session",
          code: "VOLUME_MOUNTED",
          mountId: "mnt-server-42",
          canUnmount: false,
          mountPoint: "Y:",
        },
        409,
      ),
    );

    let caught: unknown;
    try {
      await api.runCheck("vol-1", { repair: true, data: false });
    } catch (e) {
      caught = e;
    }

    expect(caught).toBeInstanceOf(ApiError);
    expect(isVolumeMountedError(caught)).toBe(true);
    expect((caught as ApiError).mountId).toBe("mnt-server-42");
    expect((caught as ApiError).canUnmount).toBe(false);
    expect((caught as ApiError).mountPoint).toBe("Y:");
  });

  it("normalizes deleteVolume partial failure payloads and probe scheme 'raw'", async () => {
    vi.spyOn(globalThis, "fetch")
      .mockResolvedValueOnce(
        mockJsonResponse({
          ok: false,
          deleted: true,
          filesDeleted: false,
          failedFiles: [{ path: "D:\\locked.img", error: "sharing violation" }],
        }),
      )
      .mockResolvedValueOnce(
        mockJsonResponse({
          scheme: "raw",
          partitions: [
            {
              index: 0,
              startOffset: 0,
              length: 4 * 1024 ** 3,
              isBtrfs: true,
              label: "BareBtrfs",
            },
          ],
        }),
      );

    const del = await api.deleteVolume("vol-1", true);
    expect(del.ok).toBe(false);
    expect(del.deleted).toBe(true);
    expect(del.filesDeleted).toBe(false);
    expect(del.failedFiles).toEqual([
      { path: "D:\\locked.img", error: "sharing violation" },
    ]);

    const raw = await api.probeVolume("D:\\bare.img");
    expect(raw.scheme).toBe("raw");
    expect(raw.partitions[0].index).toBe(0);
    expect(raw.partitions[0].isBtrfs).toBe(true);
  });
});
