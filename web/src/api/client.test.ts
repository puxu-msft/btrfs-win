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
});
