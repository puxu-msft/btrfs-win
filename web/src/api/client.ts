import type {
  ApiErrorPayload,
  ChattrFlag,
  CheckOpRequest,
  CreateVolumeRequest,
  CreateVolumeResponse,
  DefenderExclusionRequest,
  DefenderExclusionResponse,
  DefenderStatus,
  DeleteVolumeFileFailure,
  DeleteVolumeRawResponse,
  DeleteVolumeResult,
  EngineName,
  FileEntry,
  JobRecord,
  MaintenanceStatus,
  MountInfo,
  MountRequest,
  OpResult,
  PartitionScheme,
  PhysicalDisk,
  ProbeVolumeResponse,
  QuotaInfo,
  ReceiveRequest,
  ReceiveResponse,
  RegisterVolumeRequest,
  SendRequest,
  SendResponse,
  SubvolTarget,
  SubvolumeInfo,
  SystemInfo,
  VolumeInspect,
  VolumeSummary,
  XattrEntry,
} from "./types";

export interface ApiErrorExtras {
  mountId?: string;
  canUnmount?: boolean;
  mountPoint?: string;
  volume?: VolumeSummary;
}

export class ApiError extends Error {
  readonly status: number;
  readonly code?: string;
  readonly mountId?: string;
  readonly canUnmount?: boolean;
  readonly mountPoint?: string;
  readonly volume?: VolumeSummary;

  constructor(
    message: string,
    status: number,
    code?: string,
    extras?: ApiErrorExtras,
  ) {
    super(message);
    this.name = "ApiError";
    this.status = status;
    this.code = code;
    this.mountId = extras?.mountId;
    this.canUnmount = extras?.canUnmount;
    this.mountPoint = extras?.mountPoint;
    this.volume = extras?.volume;
  }

  get isVolumeMounted(): boolean {
    return this.status === 409 && this.code === "VOLUME_MOUNTED";
  }
}

export function isVolumeMountedError(err: unknown): err is ApiError {
  return err instanceof ApiError && err.isVolumeMounted;
}

function buildQuery(params: Record<string, string | number | boolean | undefined | null>): string {
  const sp = new URLSearchParams();
  for (const [k, v] of Object.entries(params)) {
    if (v !== undefined && v !== null && v !== "") {
      sp.set(k, String(v));
    }
  }
  const qs = sp.toString();
  return qs ? `?${qs}` : "";
}

function extractMountIdFromMessage(message: string): string | undefined {
  const match = message.match(/\bmountId=([^\s,;)"']+)/i);
  return match?.[1] || undefined;
}

async function parseErrorResponse(res: Response): Promise<ApiError> {
  const ct = res.headers.get("content-type") ?? "";
  if (ct.includes("application/json")) {
    try {
      const data = (await res.json()) as Partial<ApiErrorPayload>;
      if (data && typeof data.error === "string") {
        const mountId =
          typeof data.mountId === "string" && data.mountId.trim() !== ""
            ? data.mountId.trim()
            : data.code === "VOLUME_MOUNTED"
              ? extractMountIdFromMessage(data.error)
              : undefined;
        return new ApiError(data.error, res.status, data.code, {
          mountId,
          canUnmount:
            typeof data.canUnmount === "boolean" ? data.canUnmount : undefined,
          mountPoint:
            typeof data.mountPoint === "string" && data.mountPoint.trim() !== ""
              ? data.mountPoint.trim()
              : undefined,
          volume: data.volume ? normalizeVolume(data.volume) : undefined,
        });
      }
    } catch {
      // fall through to text
    }
  }
  try {
    const text = (await res.text()).trim();
    return new ApiError(text || `HTTP ${res.status} ${res.statusText}`, res.status);
  } catch {
    return new ApiError(`HTTP ${res.status} ${res.statusText}`, res.status);
  }
}

async function requestJson<T>(url: string, init?: RequestInit): Promise<T> {
  const headers = new Headers(init?.headers);
  if (init?.body && !(init.body instanceof FormData) && !headers.has("Content-Type")) {
    headers.set("Content-Type", "application/json");
  }
  const res = await fetch(url, { ...init, headers });
  if (!res.ok) {
    throw await parseErrorResponse(res);
  }
  if (res.status === 204) {
    return {} as T;
  }
  return (await res.json()) as T;
}

function normalizeVolume(v: VolumeSummary): VolumeSummary {
  return {
    ...v,
    devices: v.devices ?? [],
    dataProfiles: v.dataProfiles ?? [],
    metaProfiles: v.metaProfiles ?? [],
  };
}

function normalizeMount(m: MountInfo): MountInfo {
  return {
    ...m,
    devices: m.devices ?? [],
    logs: m.logs ?? [],
  };
}

function normalizeDefenderStatus(s: DefenderStatus): DefenderStatus {
  return {
    ...s,
    exclusionPaths: s.exclusionPaths ?? [],
    exclusionProcesses: s.exclusionProcesses ?? [],
  };
}

function normalizeFailedFiles(
  raw: DeleteVolumeRawResponse["failedFiles"],
): DeleteVolumeFileFailure[] {
  if (!raw) return [];
  if (Array.isArray(raw)) {
    return raw
      .map((item) => {
        if (typeof item === "string") {
          return { path: item, error: "删除失败" };
        }
        if (item && typeof item === "object") {
          return {
            path: String(item.path ?? ""),
            error: String(item.error ?? "删除失败"),
          };
        }
        return null;
      })
      .filter((x): x is DeleteVolumeFileFailure => Boolean(x && x.path));
  }
  if (typeof raw === "object") {
    return Object.entries(raw).map(([path, error]) => ({
      path,
      error: String(error || "删除失败"),
    }));
  }
  return [];
}

function normalizeSubvolParams(
  target?: SubvolTarget,
): { subvol?: string; subvolId?: number } {
  if (!target) return {};
  const subvolId =
    typeof target.subvolId === "number" && Number.isFinite(target.subvolId) && target.subvolId > 0
      ? target.subvolId
      : undefined;
  const subvol =
    target.subvol !== undefined && target.subvol !== ""
      ? target.subvol
      : subvolId !== undefined
        ? String(subvolId)
        : undefined;
  return { subvol, subvolId };
}

function normalizeScheme(raw: unknown): PartitionScheme {
  if (raw === "gpt" || raw === "mbr" || raw === "raw" || raw === "none") {
    return raw;
  }
  return "none";
}

export const api = {
  async getSystem(): Promise<SystemInfo> {
    const res = await requestJson<
      SystemInfo & { winFspInstalled?: boolean; winFspVersion?: string }
    >("/api/v1/system");
    return {
      ...res,
      winfspInstalled: res.winfspInstalled ?? res.winFspInstalled ?? false,
      winfspVersion: res.winfspVersion ?? res.winFspVersion ?? "",
      freeDriveLetters: res.freeDriveLetters ?? [],
      engines: (res.engines ?? []).map((e) => ({
        ...e,
        activeIsa: e.activeIsa ?? [],
      })),
    };
  },

  async getDisks(): Promise<PhysicalDisk[]> {
    const res = await requestJson<{ disks?: PhysicalDisk[] | null }>("/api/v1/disks");
    return (res.disks ?? []).map((d) => ({
      ...d,
      partitions: d.partitions ?? [],
    }));
  },

  async getVolumes(): Promise<VolumeSummary[]> {
    const res = await requestJson<{ volumes?: VolumeSummary[] | null }>("/api/v1/volumes");
    return (res.volumes ?? []).map(normalizeVolume);
  },

  async registerVolumes(body: RegisterVolumeRequest): Promise<VolumeSummary[]> {
    const res = await requestJson<{ volumes?: VolumeSummary[] | null }>("/api/v1/volumes/register", {
      method: "POST",
      body: JSON.stringify(body),
    });
    return (res.volumes ?? []).map(normalizeVolume);
  },

  async probeVolume(path: string): Promise<ProbeVolumeResponse> {
    const res = await requestJson<{
      scheme?: unknown;
      partitions?: ProbeVolumeResponse["partitions"] | null;
    }>("/api/v1/volumes/probe", {
      method: "POST",
      body: JSON.stringify({ path }),
    });
    return {
      scheme: normalizeScheme(res.scheme),
      partitions: res.partitions ?? [],
    };
  },

  async deleteVolume(id: string, deleteFiles = false): Promise<DeleteVolumeResult> {
    const res = await requestJson<DeleteVolumeRawResponse>(
      `/api/v1/volumes/${encodeURIComponent(id)}${buildQuery({ deleteFiles })}`,
      { method: "DELETE" },
    );
    const failedFiles = normalizeFailedFiles(res.failedFiles);
    const deletedFiles = Array.isArray(res.deletedFiles) ? res.deletedFiles : [];
    const deleted = res.deleted ?? res.ok ?? true;
    const filesDeleted =
      res.filesDeleted !== undefined
        ? Boolean(res.filesDeleted)
        : deleteFiles && failedFiles.length === 0;
    const ok =
      res.ok !== undefined
        ? Boolean(res.ok) && failedFiles.length === 0
        : deleted && failedFiles.length === 0 && (!deleteFiles || filesDeleted);
    return {
      ok,
      deleted,
      filesDeleted,
      deletedFiles,
      failedFiles,
      warning: res.warning ?? res.error,
    };
  },

  async createVolume(body: CreateVolumeRequest): Promise<CreateVolumeResponse> {
    const res = await requestJson<CreateVolumeResponse>("/api/v1/volumes/create", {
      method: "POST",
      body: JSON.stringify(body),
    });
    return {
      ...res,
      volume: normalizeVolume(res.volume),
      mount: res.mount ? normalizeMount(res.mount) : undefined,
    };
  },

  async inspectVolume(id: string, engine?: EngineName): Promise<VolumeInspect> {
    const res = await requestJson<VolumeInspect>(
      `/api/v1/volumes/${encodeURIComponent(id)}/inspect${buildQuery({ engine })}`,
    );
    return {
      ...res,
      superblock: {
        ...res.superblock,
        features: res.superblock?.features ?? [],
      },
      devices: res.devices ?? [],
      chunks: (res.chunks ?? []).map((c) => ({
        ...c,
        stripes: c.stripes ?? [],
      })),
      blockGroups: res.blockGroups ?? [],
      subvols: res.subvols ?? [],
      quota: res.quota
        ? {
            ...res.quota,
            groups: res.quota.groups ?? [],
          }
        : undefined,
    };
  },

  async getMounts(): Promise<MountInfo[]> {
    const res = await requestJson<{ mounts?: MountInfo[] | null }>("/api/v1/mounts");
    return (res.mounts ?? []).map(normalizeMount);
  },

  async createMount(body: MountRequest): Promise<MountInfo> {
    const res = await requestJson<{ mount: MountInfo }>("/api/v1/mounts", {
      method: "POST",
      body: JSON.stringify(body),
    });
    return normalizeMount(res.mount);
  },

  async unmount(mountId: string): Promise<{ ok: boolean }> {
    return requestJson<{ ok: boolean }>(`/api/v1/mounts/${encodeURIComponent(mountId)}`, {
      method: "DELETE",
    });
  },

  async getSubvols(
    volumeId: string,
    engine?: EngineName,
  ): Promise<{ defaultSubvolId: number; subvols: SubvolumeInfo[] }> {
    const res = await requestJson<{ defaultSubvolId: number; subvols?: SubvolumeInfo[] | null }>(
      `/api/v1/volumes/${encodeURIComponent(volumeId)}/subvols${buildQuery({ engine })}`,
    );
    return {
      defaultSubvolId: res.defaultSubvolId,
      subvols: res.subvols ?? [],
    };
  },

  async createSubvol(volumeId: string, path: string, engine?: EngineName): Promise<unknown> {
    return requestJson(`/api/v1/volumes/${encodeURIComponent(volumeId)}/subvols`, {
      method: "POST",
      body: JSON.stringify({ path, engine }),
    });
  },

  async createSnapshot(
    volumeId: string,
    body: { srcPath: string; dstPath: string; readOnly: boolean; engine?: EngineName },
  ): Promise<unknown> {
    return requestJson(`/api/v1/volumes/${encodeURIComponent(volumeId)}/snapshots`, {
      method: "POST",
      body: JSON.stringify(body),
    });
  },

  async setSubvolReadOnly(
    volumeId: string,
    body: { path: string; readOnly: boolean; engine?: EngineName },
  ): Promise<unknown> {
    return requestJson(`/api/v1/volumes/${encodeURIComponent(volumeId)}/subvols/ro`, {
      method: "PATCH",
      body: JSON.stringify(body),
    });
  },

  async setDefaultSubvol(
    volumeId: string,
    body: { target: string | number; engine?: EngineName },
  ): Promise<unknown> {
    return requestJson(`/api/v1/volumes/${encodeURIComponent(volumeId)}/subvols/default`, {
      method: "PUT",
      body: JSON.stringify({ target: String(body.target), engine: body.engine }),
    });
  },

  async deleteSubvol(volumeId: string, body: { path: string; engine?: EngineName }): Promise<unknown> {
    return requestJson(`/api/v1/volumes/${encodeURIComponent(volumeId)}/subvols`, {
      method: "DELETE",
      body: JSON.stringify(body),
    });
  },

  async runScrub(volumeId: string, body: { repair: boolean; async?: boolean; engine?: EngineName }): Promise<OpResult> {
    return requestJson<OpResult>(`/api/v1/volumes/${encodeURIComponent(volumeId)}/ops/scrub`, {
      method: "POST",
      body: JSON.stringify(body),
    });
  },

  async runBalance(
    volumeId: string,
    body: { dconvert?: string; mconvert?: string; dusage?: number; async?: boolean; engine?: EngineName },
  ): Promise<OpResult> {
    return requestJson<OpResult>(`/api/v1/volumes/${encodeURIComponent(volumeId)}/ops/balance`, {
      method: "POST",
      body: JSON.stringify(body),
    });
  },

  async runDiscard(volumeId: string, body: { async?: boolean; engine?: EngineName }): Promise<OpResult> {
    return requestJson<OpResult>(`/api/v1/volumes/${encodeURIComponent(volumeId)}/ops/discard`, {
      method: "POST",
      body: JSON.stringify(body),
    });
  },

  async getMaintenanceStatus(volumeId: string, type?: string): Promise<MaintenanceStatus> {
    const raw = await requestJson<Partial<MaintenanceStatus>>(
      `/api/v1/volumes/${encodeURIComponent(volumeId)}/ops/maintenance${buildQuery({ type })}`,
    );
    return {
      taskId: raw.taskId,
      type: raw.type ?? "",
      state: raw.state ?? "idle",
      online: Boolean(raw.online),
      readOnly: Boolean(raw.readOnly),
      repair: raw.repair,
      cancelRequested: raw.cancelRequested,
      startedAt: raw.startedAt,
      finishedAt: raw.finishedAt,
      durationMs: typeof raw.durationMs === "number" ? raw.durationMs : 0,
      totalChunks: typeof raw.totalChunks === "number" ? raw.totalChunks : 0,
      chunksLeft: typeof raw.chunksLeft === "number" ? raw.chunksLeft : 0,
      progressPct: typeof raw.progressPct === "number" ? raw.progressPct : 0,
      bytesProcessed: typeof raw.bytesProcessed === "number" ? raw.bytesProcessed : 0,
      summary: raw.summary,
      error: raw.error,
      errorCode: raw.errorCode,
      scrub: raw.scrub,
      balance: raw.balance,
      discard: raw.discard,
    };
  },

  async cancelMaintenance(volumeId: string, type?: string): Promise<MaintenanceStatus> {
    return requestJson<MaintenanceStatus>(
      `/api/v1/volumes/${encodeURIComponent(volumeId)}/ops/maintenance/cancel`,
      {
        method: "POST",
        body: JSON.stringify(type ? { type } : {}),
      },
    );
  },

  async runVerify(volumeId: string, body: { engine?: EngineName }): Promise<OpResult> {
    return requestJson<OpResult>(`/api/v1/volumes/${encodeURIComponent(volumeId)}/ops/verify`, {
      method: "POST",
      body: JSON.stringify(body),
    });
  },

  async runCheck(volumeId: string, body: CheckOpRequest): Promise<OpResult> {
    return requestJson<OpResult>(`/api/v1/volumes/${encodeURIComponent(volumeId)}/ops/check`, {
      method: "POST",
      body: JSON.stringify(body),
    });
  },

  async getQuota(volumeId: string, engine?: EngineName): Promise<QuotaInfo> {
    const res = await requestJson<QuotaInfo>(
      `/api/v1/volumes/${encodeURIComponent(volumeId)}/quota${buildQuery({ engine })}`,
    );
    return {
      ...res,
      groups: res.groups ?? [],
    };
  },

  async enableQuota(volumeId: string, body: { simple: boolean; engine?: EngineName }): Promise<unknown> {
    return requestJson(`/api/v1/volumes/${encodeURIComponent(volumeId)}/quota/enable`, {
      method: "POST",
      body: JSON.stringify(body),
    });
  },

  async setQuotaLimit(
    volumeId: string,
    body: { subvolPath: string; maxReferenced: number; maxExclusive?: number; engine?: EngineName },
  ): Promise<unknown> {
    return requestJson(`/api/v1/volumes/${encodeURIComponent(volumeId)}/quota/limit`, {
      method: "PUT",
      body: JSON.stringify(body),
    });
  },

  async listFiles(
    volumeId: string,
    params: { path?: string; subvol?: string; subvolId?: number; engine?: EngineName },
  ): Promise<{ path: string; entries: FileEntry[] }> {
    const sv = normalizeSubvolParams(params);
    const res = await requestJson<{ path: string; entries?: FileEntry[] | null }>(
      `/api/v1/volumes/${encodeURIComponent(volumeId)}/files${buildQuery({
        path: params.path ?? "/",
        subvol: sv.subvol,
        subvolId: sv.subvolId,
        engine: params.engine,
      })}`,
    );
    return {
      path: res.path ?? params.path ?? "/",
      entries: res.entries ?? [],
    };
  },

  getFileContentUrl(
    volumeId: string,
    path: string,
    subvol?: string,
    engine?: EngineName,
    subvolId?: number,
  ): string {
    const sv = normalizeSubvolParams({ subvol, subvolId });
    return `/api/v1/volumes/${encodeURIComponent(volumeId)}/files/content${buildQuery({
      path,
      subvol: sv.subvol,
      subvolId: sv.subvolId,
      engine,
    })}`;
  },

  async getFileContentText(
    volumeId: string,
    path: string,
    subvol?: string,
    engine?: EngineName,
    subvolId?: number,
  ): Promise<{ text: string; contentType: string; size: number }> {
    const url = this.getFileContentUrl(volumeId, path, subvol, engine, subvolId);
    const res = await fetch(url);
    if (!res.ok) {
      throw await parseErrorResponse(res);
    }
    const contentType = res.headers.get("content-type") ?? "application/octet-stream";
    const buf = await res.arrayBuffer();
    const slice = buf.byteLength > 256 * 1024 ? buf.slice(0, 256 * 1024) : buf;
    const decoder = new TextDecoder("utf-8", { fatal: false });
    return {
      text: decoder.decode(slice),
      contentType,
      size: buf.byteLength,
    };
  },

  async mkdir(
    volumeId: string,
    body: { path: string; subvol?: string; subvolId?: number; engine?: EngineName },
  ): Promise<unknown> {
    const sv = normalizeSubvolParams(body);
    return requestJson(`/api/v1/volumes/${encodeURIComponent(volumeId)}/files/mkdir`, {
      method: "POST",
      body: JSON.stringify({
        path: body.path,
        subvol: sv.subvol,
        subvolId: sv.subvolId,
        engine: body.engine,
      }),
    });
  },

  async uploadFile(
    volumeId: string,
    params: {
      path: string;
      compress?: string;
      nocow?: boolean;
      subvol?: string;
      subvolId?: number;
      engine?: EngineName;
    },
    file: File | Blob,
    fileName?: string,
  ): Promise<unknown> {
    const sv = normalizeSubvolParams(params);
    const form = new FormData();
    form.append("file", file, fileName ?? (file instanceof File ? file.name : "upload.bin"));
    if (sv.subvol !== undefined) form.append("subvol", sv.subvol);
    if (sv.subvolId !== undefined) form.append("subvolId", String(sv.subvolId));
    return requestJson(
      `/api/v1/volumes/${encodeURIComponent(volumeId)}/files/upload${buildQuery({
        path: params.path,
        compress: params.compress ?? "none",
        nocow: params.nocow ?? false,
        subvol: sv.subvol,
        subvolId: sv.subvolId,
        engine: params.engine,
      })}`,
      {
        method: "POST",
        body: form,
      },
    );
  },

  async deleteFile(
    volumeId: string,
    path: string,
    engine?: EngineName,
    subvolTarget?: SubvolTarget,
  ): Promise<{ ok: boolean }> {
    const sv = normalizeSubvolParams(subvolTarget);
    return requestJson<{ ok: boolean }>(
      `/api/v1/volumes/${encodeURIComponent(volumeId)}/files${buildQuery({
        path,
        subvol: sv.subvol,
        subvolId: sv.subvolId,
        engine,
      })}`,
      { method: "DELETE" },
    );
  },

  async reflinkFile(
    volumeId: string,
    body: {
      srcPath: string;
      dstPath: string;
      srcOff?: number;
      dstOff?: number;
      length?: number;
      subvol?: string;
      subvolId?: number;
      engine?: EngineName;
    },
  ): Promise<unknown> {
    const sv = normalizeSubvolParams(body);
    return requestJson(`/api/v1/volumes/${encodeURIComponent(volumeId)}/files/reflink`, {
      method: "POST",
      body: JSON.stringify({
        srcPath: body.srcPath,
        dstPath: body.dstPath,
        srcOff: body.srcOff,
        dstOff: body.dstOff,
        length: body.length,
        subvol: sv.subvol,
        subvolId: sv.subvolId,
        engine: body.engine,
      }),
    });
  },

  async getXattrs(
    volumeId: string,
    path: string,
    engine?: EngineName,
    subvolTarget?: SubvolTarget,
  ): Promise<XattrEntry[]> {
    const sv = normalizeSubvolParams(subvolTarget);
    const res = await requestJson<{ xattrs?: XattrEntry[] | null }>(
      `/api/v1/volumes/${encodeURIComponent(volumeId)}/files/xattr${buildQuery({
        path,
        subvol: sv.subvol,
        subvolId: sv.subvolId,
        engine,
      })}`,
    );
    return res.xattrs ?? [];
  },

  async setXattr(
    volumeId: string,
    body: {
      path: string;
      name: string;
      value: string;
      subvol?: string;
      subvolId?: number;
      engine?: EngineName;
    },
  ): Promise<unknown> {
    const sv = normalizeSubvolParams(body);
    return requestJson(`/api/v1/volumes/${encodeURIComponent(volumeId)}/files/xattr`, {
      method: "PUT",
      body: JSON.stringify({
        path: body.path,
        name: body.name,
        value: body.value,
        subvol: sv.subvol,
        subvolId: sv.subvolId,
        engine: body.engine,
      }),
    });
  },

  async deleteXattr(
    volumeId: string,
    path: string,
    name: string,
    engine?: EngineName,
    subvolTarget?: SubvolTarget,
  ): Promise<{ ok: boolean }> {
    const sv = normalizeSubvolParams(subvolTarget);
    return requestJson<{ ok: boolean }>(
      `/api/v1/volumes/${encodeURIComponent(volumeId)}/files/xattr${buildQuery({
        path,
        name,
        subvol: sv.subvol,
        subvolId: sv.subvolId,
        engine,
      })}`,
      { method: "DELETE" },
    );
  },

  async setChattr(
    volumeId: string,
    body: {
      path: string;
      flag: ChattrFlag;
      subvol?: string;
      subvolId?: number;
      engine?: EngineName;
    },
  ): Promise<unknown> {
    const sv = normalizeSubvolParams(body);
    return requestJson(`/api/v1/volumes/${encodeURIComponent(volumeId)}/files/chattr`, {
      method: "POST",
      body: JSON.stringify({
        path: body.path,
        flag: body.flag,
        subvol: sv.subvol,
        subvolId: sv.subvolId,
        engine: body.engine,
      }),
    });
  },

  async enableVerity(
    volumeId: string,
    body: { path: string; subvol?: string; subvolId?: number; engine?: EngineName },
  ): Promise<{ digest: string }> {
    const sv = normalizeSubvolParams(body);
    return requestJson<{ digest: string }>(
      `/api/v1/volumes/${encodeURIComponent(volumeId)}/files/verity/enable`,
      {
        method: "POST",
        body: JSON.stringify({
          path: body.path,
          subvol: sv.subvol,
          subvolId: sv.subvolId,
          engine: body.engine,
        }),
      },
    );
  },

  async measureVerity(
    volumeId: string,
    path: string,
    engine?: EngineName,
    subvolTarget?: SubvolTarget,
  ): Promise<{ digest: string }> {
    const sv = normalizeSubvolParams(subvolTarget);
    return requestJson<{ digest: string }>(
      `/api/v1/volumes/${encodeURIComponent(volumeId)}/files/verity/measure${buildQuery({
        path,
        subvol: sv.subvol,
        subvolId: sv.subvolId,
        engine,
      })}`,
    );
  },

  async sendSubvol(volumeId: string, body: SendRequest): Promise<SendResponse> {
    return requestJson<SendResponse>(`/api/v1/volumes/${encodeURIComponent(volumeId)}/send`, {
      method: "POST",
      body: JSON.stringify(body),
    });
  },

  async receiveSubvol(volumeId: string, body: ReceiveRequest): Promise<ReceiveResponse> {
    return requestJson<ReceiveResponse>(`/api/v1/volumes/${encodeURIComponent(volumeId)}/receive`, {
      method: "POST",
      body: JSON.stringify(body),
    });
  },

  async getJobs(): Promise<JobRecord[]> {
    const res = await requestJson<{ jobs?: JobRecord[] | null }>("/api/v1/jobs");
    return res.jobs ?? [];
  },

  async getDefenderStatus(): Promise<DefenderStatus> {
    const res = await requestJson<DefenderStatus>("/api/v1/defender/status");
    return normalizeDefenderStatus(res);
  },

  async updateDefenderExclusion(
    body: DefenderExclusionRequest,
  ): Promise<DefenderExclusionResponse> {
    const res = await requestJson<DefenderExclusionResponse>(
      "/api/v1/defender/exclusion",
      {
        method: "POST",
        body: JSON.stringify(body),
      },
    );
    return {
      ...res,
      status: normalizeDefenderStatus(res.status),
    };
  },
};
