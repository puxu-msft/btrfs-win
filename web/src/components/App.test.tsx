import { afterEach, describe, expect, it, vi } from "vitest";
import { render, screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { App } from "../App";
import { CreateVolumeWizard } from "./wizard/CreateVolumeWizard";
import { MountModal } from "./overview/MountModal";
import { RegisterVolumeModal } from "./overview/RegisterVolumeModal";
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

  it("keeps MountModal advanced flags false by default and submits UNC share + subvol + part cleanly", async () => {
    const user = userEvent.setup();
    const onSubmit = vi.fn().mockResolvedValue(undefined);

    vi.spyOn(globalThis, "fetch").mockImplementation(async (input) => {
      const url = String(input);
      if (url.startsWith("/api/v1/volumes/vol-phys/subvols")) {
        return jsonRes({
          defaultSubvolId: 5,
          subvols: [
            {
              id: 256,
              parentId: 5,
              path: "@work",
              generation: 10,
              readOnly: false,
              uuid: "uuid-256",
              isDefault: false,
            },
          ],
        });
      }
      return jsonRes({});
    });

    render(
      <MountModal
        open
        volume={{
          id: "vol-phys",
          name: "phys-vol",
          kind: "physical",
          devices: ["\\\\.\\PhysicalDrive2"],
          label: "MyPhysVol",
          fsid: "fsid-1",
          totalBytes: 100 * 1024 ** 3,
          bytesUsed: 10 * 1024 ** 3,
          csumType: "crc32c",
          dataProfiles: ["single"],
          metaProfiles: ["dup"],
          subvolCount: 2,
          mounted: false,
        }}
        freeDriveLetters={["Z:", "Y:"]}
        engines={MOCK_SYSTEM.engines}
        defaultEngine="go"
        onClose={() => {}}
        onSubmit={onSubmit}
      />,
    );

    // Wait for subvols to populate and switch to UNC network share mode
    expect(await screen.findByLabelText("选择挂载子卷")).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: /UNC 网络共享/ }));

    // Fill custom UNC prefix, pick subvol @work, specify part 2
    const uncInput = screen.getByLabelText("UNC 共享前缀");
    await user.clear(uncInput);
    await user.type(uncInput, "myshare");

    await user.selectOptions(screen.getByLabelText("选择挂载子卷"), "@work");
    await user.type(screen.getByLabelText("目标分区号"), "2");

    // Expand advanced options to verify defaults: ADS streams enabled by default, others unchecked
    await user.click(screen.getByRole("button", { name: /高级挂载选项/ }));
    expect(screen.getByLabelText(/隐藏点文件/)).not.toBeChecked();
    expect(screen.getByLabelText(/大小写敏感/)).not.toBeChecked();
    expect(screen.getByLabelText(/NTFS 备用数据流 ADS/)).toBeChecked();
    expect(screen.getByLabelText(/持久安全描述符 ACL/)).not.toBeChecked();

    await user.click(screen.getByRole("button", { name: /立即挂载/ }));

    await waitFor(() => {
      expect(onSubmit).toHaveBeenCalledWith(
        expect.objectContaining({
          volumeId: "vol-phys",
          mountPoint: "",
          uncPrefix: "\\btrfs\\myshare",
          subvol: "@work",
          part: 2,
          hideDotFiles: false,
          caseSensitive: false,
          enableStreams: true,
          enableAcl: false,
        }),
      );
    });
  });

  it("displays UNC share badge and subvol tag on Overview active mount card", async () => {
    vi.spyOn(globalThis, "fetch").mockImplementation(async (input) => {
      const url = String(input);
      if (url === "/api/v1/system") return jsonRes(MOCK_SYSTEM);
      if (url === "/api/v1/volumes") return jsonRes({ volumes: [] });
      if (url === "/api/v1/mounts") {
        return jsonRes({
          mounts: [
            {
              id: "mnt-unc-1",
              volumeId: "vol-unc",
              devices: ["\\\\.\\PhysicalDrive2"],
              mountPoint: "",
              uncPrefix: "\\btrfs\\myvol",
              subvol: "@",
              part: 2,
              engine: "csharp",
              readOnly: false,
              sync: false,
              compress: "zstd",
              discard: true,
              volName: "UncPhysVol",
              pid: 8888,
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
          available: false,
          isAdmin: false,
          antivirusEnabled: false,
          realTimeProtectionEnabled: false,
          tamperProtected: false,
          canManage: false,
          exclusionPaths: [],
          exclusionProcesses: [],
        });
      }
      return jsonRes({});
    });

    render(<App />);

    expect(await screen.findByText("UncPhysVol")).toBeInTheDocument();
    expect(screen.getAllByText("\\\\btrfs\\myvol").length).toBeGreaterThan(0);
    expect(screen.getByText("subvol=@")).toBeInTheDocument();
    expect(screen.getByText("part #2")).toBeInTheDocument();
  });

  it("probes MBR/GPT partitions via POST /api/v1/volumes/probe inside RegisterVolumeModal", async () => {
    const user = userEvent.setup();
    const fetchSpy = vi.spyOn(globalThis, "fetch").mockImplementation(async (input) => {
      if (String(input) === "/api/v1/volumes/probe") {
        return jsonRes({
          scheme: "gpt",
          partitions: [
            {
              index: 1,
              startOffset: 1048576,
              length: 100 * 1024 ** 2,
              isBtrfs: false,
              name: "EFI System",
            },
            {
              index: 2,
              startOffset: 105906176,
              length: 8 * 1024 ** 3,
              isBtrfs: true,
              name: "BtrfsData",
              label: "GptDevDrive",
              fsid: "99999999-aaaa-bbbb-cccc-dddddddddddd",
            },
          ],
        });
      }
      return jsonRes({});
    });

    render(
      <RegisterVolumeModal open onClose={() => {}} onSubmit={vi.fn().mockResolvedValue(undefined)} />,
    );

    await user.click(screen.getByRole("button", { name: "手动登记单盘 / 多盘" }));
    const devInput = screen.getByPlaceholderText(/PhysicalDrive2/);
    await user.type(devInput, "D:\\gpt-disk.img");

    await user.click(screen.getByRole("button", { name: "探测 MBR/GPT 分区" }));

    expect(await screen.findByText("GPT 分区表")).toBeInTheDocument();
    expect(screen.getByText("Btrfs")).toBeInTheDocument();
    expect(screen.getByText("GptDevDrive")).toBeInTheDocument();
    expect(screen.getByText("0x6500000")).toBeInTheDocument();
    expect(fetchSpy).toHaveBeenCalledWith(
      "/api/v1/volumes/probe",
      expect.objectContaining({
        method: "POST",
        body: JSON.stringify({ path: "D:\\gpt-disk.img" }),
      }),
    );
  });

  it("runs Offline Check (-data & -repair with confirm) and handles HTTP 409 VOLUME_MOUNTED retry", async () => {
    const user = userEvent.setup();
    window.history.pushState({}, "", "/volumes/vol-check/maintenance");

    let mounted = true;
    const checkBodies: Array<Record<string, unknown>> = [];

    vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
      const url = String(input);
      const method = init?.method ?? "GET";

      if (url === "/api/v1/system") return jsonRes(MOCK_SYSTEM);
      if (url === "/api/v1/volumes") {
        return jsonRes({
          volumes: [
            {
              id: "vol-check",
              name: "check-vol",
              kind: "image",
              devices: ["D:\\check.img"],
              label: "CheckVol",
              fsid: "11111111-1111-1111-1111-111111111111",
              totalBytes: 4 * 1024 ** 3,
              bytesUsed: 1 * 1024 ** 3,
              csumType: "crc32c",
              dataProfiles: ["single"],
              metaProfiles: ["dup"],
              subvolCount: 1,
              mounted,
              mountId: mounted ? "mnt-chk" : undefined,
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
                  id: "mnt-chk",
                  volumeId: "vol-check",
                  devices: ["D:\\check.img"],
                  mountPoint: "Z:",
                  engine: "go",
                  readOnly: false,
                  sync: false,
                  compress: "zstd",
                  discard: true,
                  volName: "CheckVol",
                  pid: 6060,
                  startedAt: new Date().toISOString(),
                  status: "running",
                  logs: [],
                },
              ]
            : [],
        });
      }
      if (url === "/api/v1/mounts/mnt-chk" && method === "DELETE") {
        mounted = false;
        return jsonRes({ ok: true });
      }
      if (url.startsWith("/api/v1/volumes/vol-check/inspect")) {
        return jsonRes({
          superblock: {
            label: "CheckVol",
            fsid: "11111111-1111-1111-1111-111111111111",
            generation: 5,
            csumType: "crc32c",
            sectorSize: 4096,
            nodeSize: 16384,
            totalBytes: 4 * 1024 ** 3,
            bytesUsed: 1 * 1024 ** 3,
            numDevices: 1,
            incompatFlags: "0x161",
            compatRoFlags: "0x1",
            features: ["free-space-tree"],
          },
          devices: [
            {
              devId: 1,
              uuid: "dev-1",
              totalBytes: 4 * 1024 ** 3,
              bytesUsed: 1 * 1024 ** 3,
              path: "D:\\check.img",
            },
          ],
          chunks: [],
          blockGroups: [],
          subvols: [],
          defaultSubvolId: 5,
        });
      }
      if (url === "/api/v1/volumes/vol-check/ops/check" && method === "POST") {
        const body = JSON.parse(String(init?.body ?? "{}")) as {
          repair: boolean;
          data: boolean;
          engine?: string;
        };
        checkBodies.push(body);
        if (body.repair && mounted) {
          return jsonRes(
            { error: "volume vol-check is mounted on Z:", code: "VOLUME_MOUNTED" },
            409,
          );
        }
        return jsonRes({
          ok: true,
          output: body.repair
            ? "offline check repair complete: 1 superblock mirror restored"
            : "offline check read-only complete: 0 errors",
          durationMs: 210,
        });
      }
      if (url === "/api/v1/jobs") return jsonRes({ jobs: [] });
      return jsonRes({});
    });

    render(<App />);

    // Enable -data checkbox and run read-only deep check
    const dataCheckbox = await screen.findByLabelText(/校验全盘数据扇区/);
    await user.click(dataCheckbox);
    await user.click(screen.getByRole("button", { name: "只读深度体检" }));

    expect(
      await screen.findByText(/offline check read-only complete: 0 errors/),
    ).toBeInTheDocument();
    expect(checkBodies[0]).toEqual({ repair: false, data: true, engine: "go" });

    // Click repair button -> requires secondary confirmation dialog -> hits 409 -> one-click unmount & retry
    await user.click(screen.getByRole("button", { name: "体检并轻量修复 (-repair)" }));
    const confirmRepairBtn = await screen.findByRole("button", {
      name: "确认执行离线轻量修复",
    });
    await user.click(confirmRepairBtn);

    const retryBtn = await screen.findByRole("button", {
      name: "一键卸载并立即重试",
    });
    await user.click(retryBtn);

    expect(
      await screen.findByText(/1 superblock mirror restored/),
    ).toBeInTheDocument();
    expect(checkBodies).toHaveLength(3);
    expect(checkBodies[2]).toEqual({ repair: true, data: true, engine: "go" });
    expect(mounted).toBe(false);
  });

  it("propagates selected non-default subvolId to file write/delete/verity operations and shows volume+subvol+path confirmations", async () => {
    const user = userEvent.setup();
    window.history.pushState({}, "", "/volumes/vol-sv/files");

    const requests: Array<{ url: string; method: string; body?: unknown }> = [];

    vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
      const url = String(input);
      const method = init?.method ?? "GET";
      requests.push({
        url,
        method,
        body:
          typeof init?.body === "string"
            ? JSON.parse(init.body)
            : init?.body instanceof FormData
              ? "FormData"
              : undefined,
      });

      if (url === "/api/v1/system") return jsonRes(MOCK_SYSTEM);
      if (url === "/api/v1/volumes") {
        return jsonRes({
          volumes: [
            {
              id: "vol-sv",
              name: "subvol-demo",
              kind: "image",
              devices: ["D:\\sv.img"],
              label: "SubvolDemoVol",
              fsid: "22222222-2222-2222-2222-222222222222",
              totalBytes: 4 * 1024 ** 3,
              bytesUsed: 1 * 1024 ** 3,
              csumType: "crc32c",
              dataProfiles: ["single"],
              metaProfiles: ["dup"],
              subvolCount: 2,
              mounted: false,
            },
          ],
        });
      }
      if (url === "/api/v1/mounts") return jsonRes({ mounts: [] });
      if (url === "/api/v1/jobs") return jsonRes({ jobs: [] });
      if (url.startsWith("/api/v1/volumes/vol-sv/inspect")) {
        return jsonRes({
          superblock: {
            label: "SubvolDemoVol",
            fsid: "22222222-2222-2222-2222-222222222222",
            generation: 9,
            csumType: "crc32c",
            sectorSize: 4096,
            nodeSize: 16384,
            totalBytes: 4 * 1024 ** 3,
            bytesUsed: 1 * 1024 ** 3,
            numDevices: 1,
            incompatFlags: "0x161",
            compatRoFlags: "0x1",
            features: ["free-space-tree"],
          },
          devices: [{ devId: 1, uuid: "d1", totalBytes: 4 * 1024 ** 3, bytesUsed: 1 * 1024 ** 3, path: "D:\\sv.img" }],
          chunks: [],
          blockGroups: [],
          subvols: [
            { id: 5, parentId: 5, path: "/", generation: 1, readOnly: false, uuid: "u-5", isDefault: true },
            { id: 256, parentId: 5, path: "@work", generation: 8, readOnly: false, uuid: "u-256", isDefault: false },
          ],
          defaultSubvolId: 5,
        });
      }
      if (url.startsWith("/api/v1/volumes/vol-sv/files/xattr") && method === "GET") {
        return jsonRes({ xattrs: [] });
      }
      if (url.startsWith("/api/v1/volumes/vol-sv/files/verity/enable") && method === "POST") {
        return jsonRes({ digest: "sha256:deadbeef" });
      }
      if (url.startsWith("/api/v1/volumes/vol-sv/files") && method === "GET") {
        return jsonRes({
          path: "/",
          entries: [
            {
              name: "app.conf",
              path: "/app.conf",
              type: "file",
              size: 128,
              mode: "0644",
              mtime: "2026-12-06T00:00:00Z",
              ino: 301,
              nlink: 1,
              isSubvol: false,
              flags: "",
              verity: false,
            },
          ],
        });
      }
      return jsonRes({ ok: true });
    });

    render(<App />);

    // Select non-default subvolume #256 (@work)
    const subvolSelect = await screen.findByLabelText("选择目标子卷");
    await user.selectOptions(subvolSelect, "256");

    // Verify listFiles received subvol=256&subvolId=256
    await waitFor(() => {
      expect(
        requests.some(
          (r) => r.method === "GET" && r.url.includes("/files?") && r.url.includes("subvolId=256"),
        ),
      ).toBe(true);
    });

    // Select app.conf -> click enable fs-verity -> confirm dialog must show volume + subvol + path
    await user.click(await screen.findByText("app.conf"));
    await user.click(await screen.findByRole("button", { name: "一键开启 fs-verity" }));
    expect(await screen.findByText(/卷：SubvolDemoVol/)).toBeInTheDocument();
    expect(screen.getByText(/子卷：#256 \(@work\)/)).toBeInTheDocument();
    expect(screen.getByText(/路径：\/app\.conf/)).toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: "确认永久开启 fs-verity" }));
    await waitFor(() => {
      expect(
        requests.some(
          (r) =>
            r.method === "POST" &&
            r.url.includes("/files/verity/enable") &&
            (r.body as Record<string, unknown>)?.subvolId === 256,
        ),
      ).toBe(true);
    });

    // Click delete file -> confirm dialog must show volume + subvol + path -> DELETE includes subvolId=256
    await user.click(screen.getByTitle("删除"));
    expect(await screen.findByText(/确认删除：app\.conf/)).toBeInTheDocument();
    expect(screen.getByText(/卷：SubvolDemoVol/)).toBeInTheDocument();
    expect(screen.getByText(/子卷：#256 \(@work\)/)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: "确认删除" }));

    await waitFor(() => {
      expect(
        requests.some(
          (r) =>
            r.method === "DELETE" &&
            r.url.includes("/files?") &&
            r.url.includes("subvolId=256"),
        ),
      ).toBe(true);
    });
  });

  it("resolves live mountId from 409 response & /api/v1/mounts instead of stale cached mount ID", async () => {
    const user = userEvent.setup();
    window.history.pushState({}, "", "/volumes/vol-stale/maintenance");

    let liveMountId: string | null = "mnt-fresh-2";
    const unmountedIds: string[] = [];

    vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
      const url = String(input);
      const method = init?.method ?? "GET";

      if (url === "/api/v1/system") return jsonRes(MOCK_SYSTEM);
      if (url === "/api/v1/volumes") {
        return jsonRes({
          volumes: [
            {
              id: "vol-stale",
              name: "stale-vol",
              kind: "image",
              devices: ["D:\\stale.img"],
              label: "StaleVol",
              fsid: "33333333-3333-3333-3333-333333333333",
              totalBytes: 4 * 1024 ** 3,
              bytesUsed: 1 * 1024 ** 3,
              csumType: "crc32c",
              dataProfiles: ["single"],
              metaProfiles: ["dup"],
              subvolCount: 1,
              mounted: Boolean(liveMountId),
              mountId: "mnt-stale-1", // intentionally stale initial volume summary
              mountPoint: "Z:",
              mountEngine: "go",
            },
          ],
        });
      }
      if (url === "/api/v1/mounts" && method === "GET") {
        return jsonRes({
          mounts: liveMountId
            ? [
                {
                  id: liveMountId,
                  volumeId: "vol-stale",
                  devices: ["D:\\stale.img"],
                  mountPoint: "Y:",
                  engine: "csharp",
                  readOnly: false,
                  sync: false,
                  compress: "zstd",
                  discard: true,
                  volName: "StaleVol",
                  pid: 7777,
                  startedAt: new Date().toISOString(),
                  status: "running",
                  logs: [],
                },
              ]
            : [],
        });
      }
      if (url.startsWith("/api/v1/mounts/") && method === "DELETE") {
        const id = url.split("/").pop() ?? "";
        unmountedIds.push(id);
        if (id === liveMountId) {
          liveMountId = null;
          return jsonRes({ ok: true });
        }
        return jsonRes({ error: "mount not found", code: "NOT_FOUND" }, 404);
      }
      if (url.startsWith("/api/v1/volumes/vol-stale/inspect")) {
        return jsonRes({
          superblock: {
            label: "StaleVol",
            fsid: "33333333-3333-3333-3333-333333333333",
            generation: 4,
            csumType: "crc32c",
            sectorSize: 4096,
            nodeSize: 16384,
            totalBytes: 4 * 1024 ** 3,
            bytesUsed: 1 * 1024 ** 3,
            numDevices: 1,
            incompatFlags: "0x161",
            compatRoFlags: "0x1",
            features: [],
          },
          devices: [{ devId: 1, uuid: "d1", totalBytes: 4 * 1024 ** 3, bytesUsed: 1 * 1024 ** 3, path: "D:\\stale.img" }],
          chunks: [],
          blockGroups: [],
          subvols: [],
          defaultSubvolId: 5,
        });
      }
      if (url === "/api/v1/volumes/vol-stale/ops/discard" && method === "POST") {
        if (liveMountId) {
          return jsonRes(
            {
              error: "volume mounted on Y:",
              code: "VOLUME_MOUNTED",
              mountId: liveMountId,
              canUnmount: true,
              mountPoint: "Y:",
            },
            409,
          );
        }
        return jsonRes({ ok: true, output: "discarded 128 MiB", durationMs: 95 });
      }
      if (url === "/api/v1/jobs") return jsonRes({ jobs: [] });
      return jsonRes({});
    });

    render(<App />);

    await user.click(await screen.findByRole("button", { name: "执行 Discard / TRIM" }));
    const retryBtn = await screen.findByRole("button", { name: "一键卸载并立即重试" });
    await waitFor(() => expect(retryBtn).toBeEnabled());
    await user.click(retryBtn);

    expect(await screen.findByText(/discarded 128 MiB/)).toBeInTheDocument();
    expect(unmountedIds).toEqual(["mnt-fresh-2"]);
    expect(unmountedIds).not.toContain("mnt-stale-1");
  });

  it("shows warning toast with failed file details on deleteVolume partial file deletion failure", async () => {
    const user = userEvent.setup();

    vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
      const url = String(input);
      const method = init?.method ?? "GET";
      if (url === "/api/v1/system") return jsonRes(MOCK_SYSTEM);
      if (url === "/api/v1/volumes") {
        return jsonRes({
          volumes: [
            {
              id: "vol-del",
              name: "del-vol",
              kind: "image",
              devices: ["D:\\locked.img"],
              label: "DelVol",
              fsid: "44444444-4444-4444-4444-444444444444",
              totalBytes: 2 * 1024 ** 3,
              bytesUsed: 0,
              csumType: "crc32c",
              dataProfiles: ["single"],
              metaProfiles: ["dup"],
              subvolCount: 1,
              mounted: false,
            },
          ],
        });
      }
      if (url === "/api/v1/mounts") return jsonRes({ mounts: [] });
      if (url === "/api/v1/jobs") return jsonRes({ jobs: [] });
      if (url === "/api/v1/defender/status") {
        return jsonRes({
          available: false,
          isAdmin: false,
          antivirusEnabled: false,
          realTimeProtectionEnabled: false,
          tamperProtected: false,
          canManage: false,
          exclusionPaths: [],
          exclusionProcesses: [],
        });
      }
      if (url.startsWith("/api/v1/volumes/vol-del") && method === "DELETE") {
        return jsonRes({
          ok: false,
          deleted: true,
          filesDeleted: false,
          failedFiles: [{ path: "D:\\locked.img", error: "file in use by another process" }],
        });
      }
      return jsonRes({});
    });

    render(<App />);

    await user.click(await screen.findByLabelText("移除卷 DelVol"));
    await user.click(await screen.findByLabelText(/同时从磁盘永久删除底层/));
    await user.type(screen.getByPlaceholderText("输入 DelVol"), "DelVol");
    await user.click(screen.getByRole("button", { name: "确认删除镜像文件" }));

    const toastTitle = await screen.findByText(/部分底层镜像删除失败/);
    expect(toastTitle.closest("[data-toast-tone]")).toHaveAttribute("data-toast-tone", "warn");
    expect(screen.getByText(/file in use by another process/)).toBeInTheDocument();
  });

  it("treats HTTP 200 ops/check & ops/scrub with ok=false as warning/error rather than success", async () => {
    const user = userEvent.setup();
    window.history.pushState({}, "", "/volumes/vol-err/maintenance");

    vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
      const url = String(input);
      const method = init?.method ?? "GET";
      if (url === "/api/v1/system") return jsonRes(MOCK_SYSTEM);
      if (url === "/api/v1/volumes") return jsonRes({ volumes: [] });
      if (url === "/api/v1/mounts") return jsonRes({ mounts: [] });
      if (url === "/api/v1/jobs") return jsonRes({ jobs: [] });
      if (url.startsWith("/api/v1/volumes/vol-err/inspect")) {
        return jsonRes({
          superblock: {
            label: "CorruptVol",
            fsid: "55555555-5555-5555-5555-555555555555",
            generation: 2,
            csumType: "crc32c",
            sectorSize: 4096,
            nodeSize: 16384,
            totalBytes: 2 * 1024 ** 3,
            bytesUsed: 1 * 1024 ** 3,
            numDevices: 1,
            incompatFlags: "0x161",
            compatRoFlags: "0x1",
            features: [],
          },
          devices: [{ devId: 1, uuid: "d1", totalBytes: 2 * 1024 ** 3, bytesUsed: 1 * 1024 ** 3, path: "D:\\bad.img" }],
          chunks: [],
          blockGroups: [],
          subvols: [],
          defaultSubvolId: 5,
        });
      }
      if (url === "/api/v1/volumes/vol-err/ops/check" && method === "POST") {
        return jsonRes({
          ok: false,
          output: "ERROR: csum mismatch on logical 13631488",
          durationMs: 140,
          errors: 2,
        });
      }
      return jsonRes({});
    });

    render(<App />);

    await user.click(await screen.findByRole("button", { name: "只读深度体检" }));

    const toastHeading = await screen.findByText(/只读深度体检 \(Offline Check\)发现异常/);
    expect(toastHeading.closest("[data-toast-tone]")).toHaveAttribute("data-toast-tone", "warn");
    expect(screen.getByText("发现异常 / 未通过")).toBeInTheDocument();
    expect(screen.getByText("errors=2")).toBeInTheDocument();
  });

  it("renders scheme 'raw' in probe modal and readOnlyForced + reason on mount card & workspace", async () => {
    const user = userEvent.setup();
    vi.spyOn(globalThis, "fetch").mockImplementation(async (input) => {
      const url = String(input);
      if (url === "/api/v1/system") return jsonRes(MOCK_SYSTEM);
      if (url === "/api/v1/volumes") {
        return jsonRes({
          volumes: [
            {
              id: "vol-ro-forced",
              name: "forced-ro-vol",
              kind: "image",
              devices: ["D:\\bare.img"],
              label: "ForcedRoVol",
              fsid: "66666666-6666-6666-6666-666666666666",
              totalBytes: 4 * 1024 ** 3,
              bytesUsed: 512 * 1024 ** 2,
              csumType: "crc32c",
              dataProfiles: ["raid5"],
              metaProfiles: ["raid1"],
              subvolCount: 1,
              mounted: true,
              mountId: "mnt-ro-f",
              mountPoint: "X:",
              mountEngine: "csharp",
            },
          ],
        });
      }
      if (url === "/api/v1/mounts") {
        return jsonRes({
          mounts: [
            {
              id: "mnt-ro-f",
              volumeId: "vol-ro-forced",
              devices: ["D:\\bare.img"],
              mountPoint: "X:",
              engine: "csharp",
              readOnly: false,
              readOnlyForced: true,
              readOnlyReason: "RAID56 data profile requires read-only fallback",
              sync: false,
              compress: "none",
              discard: false,
              volName: "ForcedRoVol",
              pid: 3131,
              startedAt: new Date().toISOString(),
              status: "running",
              logs: [],
            },
          ],
        });
      }
      if (url === "/api/v1/volumes/probe") {
        return jsonRes({
          scheme: "raw",
          partitions: [
            {
              index: 0,
              startOffset: 0,
              length: 4 * 1024 ** 3,
              isBtrfs: true,
              label: "ForcedRoVol",
            },
          ],
        });
      }
      if (url === "/api/v1/jobs") return jsonRes({ jobs: [] });
      if (url === "/api/v1/defender/status") {
        return jsonRes({
          available: false,
          isAdmin: false,
          antivirusEnabled: false,
          realTimeProtectionEnabled: false,
          tamperProtected: false,
          canManage: false,
          exclusionPaths: [],
          exclusionProcesses: [],
        });
      }
      return jsonRes({});
    });

    render(<App />);

    // Mount card must clearly show Forced Read-Only and degradation reason (never RW)
    expect(await screen.findByText("强制只读")).toBeInTheDocument();
    expect(
      screen.getByText(/RAID56 data profile requires read-only fallback/),
    ).toBeInTheDocument();

    // Probe partitions modal on volume must render scheme="raw" consistently
    await user.click(screen.getByRole("button", { name: "探测分区" }));
    expect(await screen.findByText("裸盘 Btrfs (RAW)")).toBeInTheDocument();
    expect(screen.getByText("整盘 (RAW)")).toBeInTheDocument();
  });

  it("handles CreateVolumeWizard partial success when volume is created but autoMount fails", async () => {
    const user = userEvent.setup();
    window.history.pushState({}, "", "/create");

    let created = false;
    vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
      const url = String(input);
      const method = init?.method ?? "GET";
      if (url === "/api/v1/system") return jsonRes(MOCK_SYSTEM);
      if (url === "/api/v1/volumes") {
        return jsonRes({
          volumes: created
            ? [
                {
                  id: "vol-partial",
                  name: "devdrive-01",
                  kind: "image",
                  devices: ["C:\\BtrfsVolumes\\devdrive-01.img"],
                  label: "DevDriveBtrfs",
                  fsid: "77777777-7777-7777-7777-777777777777",
                  totalBytes: 1024 ** 3,
                  bytesUsed: 16 * 1024 ** 2,
                  csumType: "crc32c",
                  dataProfiles: ["single"],
                  metaProfiles: ["dup"],
                  subvolCount: 1,
                  mounted: false,
                },
              ]
            : [],
        });
      }
      if (url === "/api/v1/mounts") return jsonRes({ mounts: [] });
      if (url === "/api/v1/jobs") return jsonRes({ jobs: [] });
      if (url === "/api/v1/volumes/create" && method === "POST") {
        created = true;
        return jsonRes(
          { error: "drive letter Z: is already in use", code: "AUTO_MOUNT_FAILED" },
          500,
        );
      }
      return jsonRes({});
    });

    render(<App />);

    const submitBtn = await screen.findByRole("button", { name: /创建卷并挂载到/ });
    await user.click(submitBtn);

    // Partial success warning banner & warn toast both appear, and newly created volume is refreshed into sidebar
    expect(
      await screen.findByText(/卷「DevDriveBtrfs」已创建成功，但自动挂载失败/),
    ).toBeInTheDocument();
    const partialToast = screen.getByText(/卷 DevDriveBtrfs 已创建成功，但自动挂载失败/);
    expect(partialToast.closest("[data-toast-tone]")).toHaveAttribute("data-toast-tone", "warn");
    expect(screen.getAllByText(/drive letter Z: is already in use/).length).toBeGreaterThan(0);
    expect(await screen.findByText("进入新卷工作台")).toBeInTheDocument();
    expect(screen.getByText("已登记卷 (1)")).toBeInTheDocument();
  });

  it("aborts 409 retry when unmount fails rather than proceeding with unsafe offline mutation", async () => {
    const user = userEvent.setup();
    window.history.pushState({}, "", "/volumes/vol-lock/maintenance");

    let discardCalls = 0;
    vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
      const url = String(input);
      const method = init?.method ?? "GET";
      if (url === "/api/v1/system") return jsonRes(MOCK_SYSTEM);
      if (url === "/api/v1/volumes") return jsonRes({ volumes: [] });
      if (url === "/api/v1/mounts" && method === "GET") {
        return jsonRes({
          mounts: [
            {
              id: "mnt-busy",
              volumeId: "vol-lock",
              devices: ["D:\\busy.img"],
              mountPoint: "Z:",
              engine: "go",
              readOnly: false,
              sync: false,
              compress: "none",
              discard: false,
              volName: "BusyVol",
              pid: 4321,
              startedAt: new Date().toISOString(),
              status: "running",
              logs: [],
            },
          ],
        });
      }
      if (url === "/api/v1/mounts/mnt-busy" && method === "DELETE") {
        return jsonRes({ error: "unmount flush failed: open handle on Z:" }, 500);
      }
      if (url.startsWith("/api/v1/volumes/vol-lock/inspect")) {
        return jsonRes({
          superblock: {
            label: "BusyVol",
            fsid: "88888888-8888-8888-8888-888888888888",
            generation: 3,
            csumType: "crc32c",
            sectorSize: 4096,
            nodeSize: 16384,
            totalBytes: 2 * 1024 ** 3,
            bytesUsed: 0,
            numDevices: 1,
            incompatFlags: "0x161",
            compatRoFlags: "0x1",
            features: [],
          },
          devices: [{ devId: 1, uuid: "d1", totalBytes: 2 * 1024 ** 3, bytesUsed: 0, path: "D:\\busy.img" }],
          chunks: [],
          blockGroups: [],
          subvols: [],
          defaultSubvolId: 5,
        });
      }
      if (url === "/api/v1/volumes/vol-lock/ops/discard" && method === "POST") {
        discardCalls += 1;
        return jsonRes(
          {
            error: "volume mounted on Z:",
            code: "VOLUME_MOUNTED",
            mountId: "mnt-busy",
            canUnmount: true,
          },
          409,
        );
      }
      if (url === "/api/v1/jobs") return jsonRes({ jobs: [] });
      return jsonRes({});
    });

    render(<App />);

    await user.click(await screen.findByRole("button", { name: "执行 Discard / TRIM" }));
    const retryBtn = await screen.findByRole("button", { name: "一键卸载并立即重试" });
    await waitFor(() => expect(retryBtn).toBeEnabled());
    await user.click(retryBtn);

    expect(
      await screen.findByText(/卸载 Z: 失败，已中止重试/),
    ).toBeInTheDocument();
    // Crucial: discard must NOT be retried a second time after failed unmount
    expect(discardCalls).toBe(1);
  });

  it("displays live online maintenance status on mounted volume and supports cancel & online balance", async () => {
    const user = userEvent.setup();
    window.history.pushState({}, "", "/volumes/vol-online/maintenance");

    let cancelCalls = 0;
    let maintState: "running" | "cancelled" | "completed" = "running";

    vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
      const url = String(input);
      const method = init?.method ?? "GET";

      if (url === "/api/v1/system") return jsonRes(MOCK_SYSTEM);
      if (url === "/api/v1/volumes") {
        return jsonRes({
          volumes: [
            {
              id: "vol-online",
              name: "online-vol",
              kind: "image",
              devices: ["D:\\online.img"],
              label: "OnlineVol",
              fsid: "11111111-2222-3333-4444-555555555555",
              totalBytes: 4 * 1024 ** 3,
              bytesUsed: 1 * 1024 ** 3,
              csumType: "crc32c",
              dataProfiles: ["dup"],
              metaProfiles: ["dup"],
              subvolCount: 1,
              mounted: true,
              mountId: "mnt-online",
              mountPoint: "Y:",
              mountEngine: "go",
            },
          ],
        });
      }
      if (url === "/api/v1/mounts" && method === "GET") {
        return jsonRes({
          mounts: [
            {
              id: "mnt-online",
              volumeId: "vol-online",
              devices: ["D:\\online.img"],
              mountPoint: "Y:",
              controlPipe: "btrfs-win-ctrl-Y",
              engine: "go",
              readOnly: false,
              sync: false,
              compress: "none",
              discard: false,
              volName: "OnlineVol",
              pid: 4321,
              startedAt: new Date().toISOString(),
              status: "mounted",
              logs: [],
            },
          ],
        });
      }
      if (url.startsWith("/api/v1/volumes/vol-online/inspect")) {
        return jsonRes({
          superblock: {
            label: "OnlineVol",
            fsid: "11111111-2222-3333-4444-555555555555",
            generation: 5,
            csumType: "crc32c",
            sectorSize: 4096,
            nodeSize: 16384,
            totalBytes: 4 * 1024 ** 3,
            bytesUsed: 1 * 1024 ** 3,
            numDevices: 1,
            incompatFlags: "0x161",
            compatRoFlags: "0x1",
            features: ["free-space-tree"],
          },
          devices: [{ devId: 1, uuid: "d1", totalBytes: 4 * 1024 ** 3, bytesUsed: 1 * 1024 ** 3, path: "D:\\online.img" }],
          chunks: [],
          blockGroups: [],
          subvols: [],
          defaultSubvolId: 5,
        });
      }
      if (url.startsWith("/api/v1/volumes/vol-online/ops/maintenance") && method === "GET") {
        return jsonRes({
          taskId: "maint-7",
          type: "balance",
          state: maintState,
          online: true,
          readOnly: false,
          cancelRequested: maintState === "cancelled",
          durationMs: 320,
          totalChunks: 4,
          chunksLeft: maintState === "running" ? 2 : 0,
          progressPct: maintState === "running" ? 50 : 100,
          bytesProcessed: 0,
          summary: maintState === "completed" ? "balance: data_chunks=2 meta_chunks=0 extents_moved=8 chunks_removed=2" : "",
        });
      }
      if (url === "/api/v1/volumes/vol-online/ops/maintenance/cancel" && method === "POST") {
        cancelCalls += 1;
        maintState = "cancelled";
        return jsonRes({
          taskId: "maint-7",
          type: "balance",
          state: "cancelled",
          online: true,
          readOnly: false,
          cancelRequested: true,
          durationMs: 350,
          totalChunks: 4,
          chunksLeft: 2,
          progressPct: 50,
          bytesProcessed: 0,
        });
      }
      if (url === "/api/v1/volumes/vol-online/ops/balance" && method === "POST") {
        maintState = "completed";
        return jsonRes({
          ok: true,
          online: true,
          output: "balance: data_chunks=2 meta_chunks=0 extents_moved=8 chunks_removed=2",
          durationMs: 180,
          maintenance: {
            taskId: "maint-8",
            type: "balance",
            state: "completed",
            online: true,
            readOnly: false,
            durationMs: 180,
            totalChunks: 2,
            chunksLeft: 0,
            progressPct: 100,
            bytesProcessed: 0,
            summary: "balance: data_chunks=2 meta_chunks=0 extents_moved=8 chunks_removed=2",
          },
        });
      }
      if (url === "/api/v1/jobs") return jsonRes({ jobs: [] });
      return jsonRes({});
    });

    render(<App />);

    // Live running task card & cancel button should render automatically for mounted volume.
    expect(await screen.findByText("在线维护任务状态")).toBeInTheDocument();
    const cancelBtn = await screen.findByRole("button", { name: "取消维护" });
    await user.click(cancelBtn);
    expect(cancelCalls).toBe(1);

    // Executing Balance on mounted volume runs online and renders the 在线执行 badge & output.
    await user.click(await screen.findByRole("button", { name: "执行 Balance" }));
    expect(await screen.findByText("在线执行")).toBeInTheDocument();
    expect(await screen.findAllByText(/data_chunks=2/)).not.toHaveLength(0);
  });
});
