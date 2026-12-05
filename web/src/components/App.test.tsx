import { afterEach, describe, expect, it, vi } from "vitest";
import { render, screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { App } from "../App";
import { CreateVolumeWizard } from "./wizard/CreateVolumeWizard";
import type { SystemInfo } from "../api/types";

const MOCK_SYSTEM: SystemInfo = {
  controlPlane: "csharp",
  version: "11.0-aot",
  listenAddr: "127.0.0.1:8787",
  winfspInstalled: true,
  winfspVersion: "2.0.23075",
  freeDriveLetters: ["Z:", "Y:"],
  engines: [
    {
      name: "go",
      available: true,
      path: "F:\\bin\\btrfs-go.exe",
      sizeBytes: 14_000_000,
      backendsRaw: "Codec=ZSTD-AVX2 Hash=CRC32C-SSE4.2",
      activeIsa: ["AVX2", "SSE4.2", "PCLMULQDQ"],
      supportsMkfs: true,
    },
    {
      name: "csharp",
      available: true,
      path: "F:\\bin\\btrfs-cs.exe",
      sizeBytes: 8_500_000,
      backendsRaw: "Codec=ZSTD-Native Hash=SHA-NI",
      activeIsa: ["AVX2", "SHA-NI"],
      supportsMkfs: true,
    },
    {
      name: "zig",
      available: true,
      path: "F:\\bin\\btrfs-zig.exe",
      sizeBytes: 1_900_000,
      backendsRaw: "Codec=ZigSIMD Hash=BLAKE2-AVX2",
      activeIsa: ["AVX2"],
      supportsMkfs: false,
    },
  ],
};

function jsonRes(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

describe("Console UI key workflows", () => {
  afterEach(() => {
    vi.restoreAllMocks();
    window.history.pushState({}, "", "/");
  });

  it("renders Overview with control plane identity, active ISA badges, mounts, and volumes", async () => {
    vi.spyOn(globalThis, "fetch").mockImplementation(async (input) => {
      const url = String(input);
      if (url === "/api/v1/system") return jsonRes(MOCK_SYSTEM);
      if (url === "/api/v1/volumes") {
        return jsonRes({
          volumes: [
            {
              id: "vol-dev",
              name: "devdrive-main",
              kind: "raid",
              devices: ["D:\\d1.img", "D:\\d2.img"],
              label: "DevDriveRaid1",
              fsid: "11111111-2222-3333-4444-555555555555",
              totalBytes: 8 * 1024 ** 3,
              bytesUsed: 2 * 1024 ** 3,
              csumType: "crc32c",
              dataProfiles: ["raid1"],
              metaProfiles: ["raid1"],
              subvolCount: 3,
              mounted: true,
              mountId: "mnt-1",
              mountPoint: "Z:",
              mountEngine: "zig",
            },
          ],
        });
      }
      if (url === "/api/v1/mounts") {
        return jsonRes({
          mounts: [
            {
              id: "mnt-1",
              volumeId: "vol-dev",
              devices: ["D:\\d1.img", "D:\\d2.img"],
              mountPoint: "Z:",
              engine: "zig",
              readOnly: false,
              sync: false,
              compress: "zstd",
              discard: true,
              volName: "DevDriveRaid1",
              pid: 4242,
              startedAt: new Date().toISOString(),
              status: "running",
              logs: ["WinFsp mounted Z: via Zig engine"],
            },
          ],
        });
      }
      if (url === "/api/v1/jobs") return jsonRes({ jobs: [] });
      return jsonRes({});
    });

    render(<App />);

    expect(await screen.findByText("C# .NET 11 NativeAOT")).toBeInTheDocument();
    expect(screen.getAllByText("DevDriveRaid1").length).toBeGreaterThan(0);
    expect(screen.getAllByText("AVX2").length).toBeGreaterThan(0);
    expect(screen.getByText(/PID 4242/)).toBeInTheDocument();
  });

  it("enforces physical disk system lock and label secondary confirmation in CreateVolumeWizard", async () => {
    const user = userEvent.setup();
    const onCreate = vi.fn().mockResolvedValue(undefined);

    vi.spyOn(globalThis, "fetch").mockImplementation(async (input) => {
      if (String(input) === "/api/v1/disks") {
        return jsonRes({
          disks: [
            {
              number: 0,
              devicePath: "\\\\.\\PhysicalDrive0",
              friendlyName: "Samsung NVMe System",
              busType: "NVMe",
              sizeBytes: 1024 ** 4,
              isSystem: true,
              isBoot: true,
              partitions: [],
            },
            {
              number: 1,
              devicePath: "\\\\.\\PhysicalDrive1",
              friendlyName: "Crucial Scratch NVMe",
              busType: "NVMe",
              sizeBytes: 500 * 1024 ** 3,
              isSystem: false,
              isBoot: false,
              partitions: [],
            },
          ],
        });
      }
      return jsonRes({});
    });

    render(
      <CreateVolumeWizard
        system={MOCK_SYSTEM}
        preferredEngine="go"
        onCreate={onCreate}
        onCancel={() => {}}
      />,
    );

    // Switch to physical disk carrier
    await user.click(screen.getByText("实体物理磁盘 / 分区"));

    // Wait for disks list
    expect(await screen.findByText(/Samsung NVMe System/)).toBeInTheDocument();
    expect(screen.getByText(/Crucial Scratch NVMe/)).toBeInTheDocument();

    // System disk checkbox must be disabled; non-system disk checkbox must be enabled
    const checkboxes = screen.getAllByRole("checkbox");
    const sysDiskBox = checkboxes.find((el) => (el as HTMLInputElement).disabled);
    expect(sysDiskBox).toBeDefined();

    await user.click(screen.getByText(/Crucial Scratch NVMe/));
    await user.click(screen.getByRole("button", { name: /格式化所选物理盘并创建 Btrfs 卷/ }));

    // Confirmation dialog opens with confirm button disabled until exact label is typed
    const confirmBtn = await screen.findByRole("button", { name: "确认永久格式化并构建 Btrfs" });
    expect(confirmBtn).toBeDisabled();

    const confirmInput = screen.getByPlaceholderText("输入 DevDriveBtrfs");
    await user.type(confirmInput, "DevDriveBtrfs");
    expect(confirmBtn).toBeEnabled();

    await user.click(confirmBtn);
    await waitFor(() => {
      expect(onCreate).toHaveBeenCalledWith(
        expect.objectContaining({
          kind: "physical",
          paths: ["\\\\.\\PhysicalDrive1"],
          label: "DevDriveBtrfs",
        }),
      );
    });
  });

  it("intercepts HTTP 409 VOLUME_MOUNTED and executes one-click unmount-and-retry", async () => {
    const user = userEvent.setup();
    window.history.pushState({}, "", "/volumes/vol-dev/maintenance");

    let mounted = true;
    let balanceAttempts = 0;

    vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
      const url = String(input);
      const method = init?.method ?? "GET";

      if (url === "/api/v1/system") return jsonRes(MOCK_SYSTEM);
      if (url === "/api/v1/volumes") {
        return jsonRes({
          volumes: [
            {
              id: "vol-dev",
              name: "devdrive-main",
              kind: "image",
              devices: ["D:\\d1.img"],
              label: "DevDriveSingle",
              fsid: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
              totalBytes: 4 * 1024 ** 3,
              bytesUsed: 1 * 1024 ** 3,
              csumType: "crc32c",
              dataProfiles: ["single"],
              metaProfiles: ["dup"],
              subvolCount: 1,
              mounted,
              mountId: mounted ? "mnt-9" : undefined,
              mountPoint: mounted ? "Z:" : undefined,
              mountEngine: mounted ? "go" : undefined,
            },
          ],
        });
      }
      if (url === "/api/v1/mounts" && method === "GET") {
        return jsonRes({
          mounts: mounted
            ? [
                {
                  id: "mnt-9",
                  volumeId: "vol-dev",
                  devices: ["D:\\d1.img"],
                  mountPoint: "Z:",
                  engine: "go",
                  readOnly: false,
                  sync: false,
                  compress: "zstd",
                  discard: true,
                  volName: "DevDriveSingle",
                  pid: 9999,
                  startedAt: new Date().toISOString(),
                  status: "running",
                  logs: [],
                },
              ]
            : [],
        });
      }
      if (url === "/api/v1/mounts/mnt-9" && method === "DELETE") {
        mounted = false;
        return jsonRes({ ok: true });
      }
      if (url.startsWith("/api/v1/volumes/vol-dev/inspect")) {
        return jsonRes({
          superblock: {
            label: "DevDriveSingle",
            fsid: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
            generation: 12,
            csumType: "crc32c",
            sectorSize: 4096,
            nodeSize: 16384,
            totalBytes: 4 * 1024 ** 3,
            bytesUsed: 1 * 1024 ** 3,
            numDevices: 1,
            incompatFlags: "0x161",
            compatRoFlags: "0x1",
            features: ["free-space-tree", "no-holes"],
          },
          devices: [{ devId: 1, uuid: "dev-1", totalBytes: 4 * 1024 ** 3, bytesUsed: 1 * 1024 ** 3, path: "D:\\d1.img" }],
          chunks: [],
          blockGroups: [],
          subvols: [],
          defaultSubvolId: 5,
        });
      }
      if (url === "/api/v1/volumes/vol-dev/ops/balance" && method === "POST") {
        balanceAttempts += 1;
        if (mounted) {
          return jsonRes(
            { error: "volume vol-dev is mounted on Z:", code: "VOLUME_MOUNTED" },
            409,
          );
        }
        return jsonRes({ ok: true, output: "balanced 2 chunks", durationMs: 145 });
      }
      if (url === "/api/v1/jobs") return jsonRes({ jobs: [] });
      return jsonRes({});
    });

    render(<App />);

    const balanceBtn = await screen.findByRole("button", { name: "执行 Balance" });
    await user.click(balanceBtn);

    // 409 modal should appear with one-click unmount & retry
    const retryBtn = await screen.findByRole("button", { name: "一键卸载并立即重试" });
    await user.click(retryBtn);

    expect(await screen.findByText(/balanced 2 chunks/)).toBeInTheDocument();
    expect(balanceAttempts).toBe(2);
    expect(mounted).toBe(false);
  });

  it("never auto-modifies Defender exclusions on load; requires risk confirmation for add (confirmed: true) and supports remove", async () => {
    const user = userEvent.setup();
    let exclusionPaths: string[] = [];
    let exclusionProcesses: string[] = [];
    const exclusionCalls: Array<Record<string, unknown>> = [];

    const currentStatus = () => ({
      available: true,
      isAdmin: true,
      antivirusEnabled: true,
      realTimeProtectionEnabled: true,
      tamperProtected: false,
      canManage: true,
      exclusionPaths: [...exclusionPaths],
      exclusionProcesses: [...exclusionProcesses],
    });

    vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
      const url = String(input);
      const method = init?.method ?? "GET";
      if (url === "/api/v1/system") return jsonRes(MOCK_SYSTEM);
      if (url === "/api/v1/volumes") {
        return jsonRes({
          volumes: [
            {
              id: "vol-dev",
              name: "devdrive-main",
              kind: "vhdx",
              devices: ["D:\\vols\\dev.vhdx"],
              label: "DevDriveVHDX",
              fsid: "11111111-2222-3333-4444-555555555555",
              totalBytes: 8 * 1024 ** 3,
              bytesUsed: 1 * 1024 ** 3,
              csumType: "crc32c",
              dataProfiles: ["single"],
              metaProfiles: ["dup"],
              subvolCount: 1,
              mounted: true,
              mountId: "mnt-1",
              mountPoint: "Z:",
              mountEngine: "go",
            },
          ],
        });
      }
      if (url === "/api/v1/mounts") {
        return jsonRes({
          mounts: [
            {
              id: "mnt-1",
              volumeId: "vol-dev",
              devices: ["D:\\vols\\dev.vhdx"],
              mountPoint: "Z:",
              engine: "go",
              readOnly: false,
              sync: false,
              compress: "zstd",
              discard: true,
              volName: "DevDriveVHDX",
              pid: 5150,
              startedAt: new Date().toISOString(),
              status: "running",
              logs: [],
            },
          ],
        });
      }
      if (url === "/api/v1/jobs") return jsonRes({ jobs: [] });
      if (url === "/api/v1/defender/status") return jsonRes(currentStatus());
      if (url === "/api/v1/defender/exclusion" && method === "POST") {
        const body = JSON.parse(String(init?.body ?? "{}")) as {
          action: "add" | "remove";
          kind: "path" | "process";
          target: string;
          confirmed: boolean;
        };
        exclusionCalls.push(body);
        if (body.kind === "path") {
          if (body.action === "add") {
            exclusionPaths = [...exclusionPaths, body.target];
          } else {
            exclusionPaths = exclusionPaths.filter((p) => p !== body.target);
          }
        } else if (body.action === "add") {
          exclusionProcesses = [...exclusionProcesses, body.target];
        } else {
          exclusionProcesses = exclusionProcesses.filter((p) => p !== body.target);
        }
        return jsonRes({
          ok: true,
          action: body.action,
          kind: body.kind,
          target: body.target,
          status: currentStatus(),
        });
      }
      return jsonRes({});
    });

    render(<App />);

    // Panel renders with mount drive Z:\ and never calls POST /api/v1/defender/exclusion by default
    expect(
      await screen.findByText("性能与安全策略（Windows Defender，默认关闭）"),
    ).toBeInTheDocument();
    expect(await screen.findByText("Z:\\")).toBeInTheDocument();
    expect(screen.getByText("Defender 扫描中")).toBeInTheDocument();
    expect(exclusionCalls).toHaveLength(0);

    // Click "按需添加排除" on first candidate (active mount Z:\): must open risk confirmation first, no POST yet
    const addButtons = screen.getAllByRole("button", { name: "按需添加排除" });
    await user.click(addButtons[0]);
    expect(
      await screen.findByText("风险确认：按需添加 Windows Defender 排除"),
    ).toBeInTheDocument();
    expect(exclusionCalls).toHaveLength(0);

    // Confirm explicitly -> sends confirmed: true
    await user.click(
      screen.getByRole("button", { name: "我了解风险，确认添加排除" }),
    );
    await waitFor(() => {
      expect(exclusionCalls).toEqual([
        { action: "add", kind: "path", target: "Z:\\", confirmed: true },
      ]);
    });

    // Both policy list & active mount card badge reflect excluded state
    expect(await screen.findByText("已按需排除")).toBeInTheDocument();
    expect(screen.getByText("Defender 已排除")).toBeInTheDocument();

    // Click "撤销排除" -> sends action: "remove" and restores default scanning badge
    await user.click(screen.getByRole("button", { name: "撤销排除" }));
    await waitFor(() => {
      expect(exclusionCalls).toHaveLength(2);
      expect(exclusionCalls[1]).toEqual({
        action: "remove",
        kind: "path",
        target: "Z:\\",
        confirmed: true,
      });
    });
    expect(await screen.findByText("Defender 扫描中")).toBeInTheDocument();
  });

  it("disables Defender exclusion mutations and shows elevation guidance when non-admin", async () => {
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockImplementation(async (input) => {
      const url = String(input);
      if (url === "/api/v1/system") return jsonRes(MOCK_SYSTEM);
      if (url === "/api/v1/volumes") return jsonRes({ volumes: [] });
      if (url === "/api/v1/mounts") {
        return jsonRes({
          mounts: [
            {
              id: "mnt-2",
              volumeId: "vol-ro",
              devices: ["D:\\vols\\ro.img"],
              mountPoint: "Y:",
              engine: "go",
              readOnly: false,
              sync: false,
              compress: "none",
              discard: false,
              volName: "ReadOnlyDemo",
              pid: 2222,
              startedAt: new Date().toISOString(),
              status: "running",
              logs: [],
            },
          ],
        });
      }
      if (url === "/api/v1/jobs") return jsonRes({ jobs: [] });
      if (url === "/api/v1/defender/status") {
        return jsonRes({
          available: true,
          isAdmin: false,
          antivirusEnabled: true,
          realTimeProtectionEnabled: true,
          tamperProtected: true,
          canManage: false,
          exclusionPaths: ["Y:\\"],
          exclusionProcesses: [],
        });
      }
      return jsonRes({});
    });

    render(<App />);

    expect(
      await screen.findByText("需要管理员权限才可变更排除策略"),
    ).toBeInTheDocument();
    expect(screen.getByText("非管理员（只读）")).toBeInTheDocument();

    // All add/remove buttons & custom inputs must be disabled
    const removeBtn = screen.getByRole("button", { name: "撤销排除" });
    expect(removeBtn).toBeDisabled();
    for (const btn of screen.getAllByRole("button", { name: "按需添加排除" })) {
      expect(btn).toBeDisabled();
    }
    expect(screen.getByLabelText("自定义排除目标")).toBeDisabled();

    // Verify no POST to /api/v1/defender/exclusion was ever sent
    const postCalls = fetchSpy.mock.calls.filter(
      ([u, init]) => String(u) === "/api/v1/defender/exclusion" && init?.method === "POST",
    );
    expect(postCalls).toHaveLength(0);
  });
});
