import type {
  ChattrFlag,
  CreateVolumeRequest,
  CreateVolumeResponse,
  DefenderExclusionRequest,
  DefenderExclusionResponse,
  DefenderStatus,
  EngineName,
  FileEntry,
  JobRecord,
  MountInfo,
  MountRequest,
  OpResult,
  PhysicalDisk,
  QuotaInfo,
  ReceiveRequest,
  ReceiveResponse,
  RegisterVolumeRequest,
  SendRequest,
  SendResponse,
  SubvolumeInfo,
  SystemInfo,
  VolumeInspect,
  VolumeSummary,
  XattrEntry,
} from "./types";

export class ApiError extends Error {
  readonly status: number;
  readonly code?: string;

  constructor(message: string, status: number, code?: string) {
    super(message);
    this.name = "ApiError";
    this.status = status;
    this.code = code;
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

async function parseErrorResponse(res: Response): Promise<ApiError> {
  const ct = res.headers.get("content-type") ?? "";
  if (ct.includes("application/json")) {
    try {
      const data = (await res.json()) as { error?: string; code?: string };
      if (data && typeof data.error === "string") {
        return new ApiError(data.error, res.status, data.code);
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

export const api = {
  async getSystem(): Promise<SystemInfo> {
    const res = await requestJson<SystemInfo>("/api/v1/system");
    return {
      ...res,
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

  async deleteVolume(id: string, deleteFiles = false): Promise<{ ok: boolean }> {
    return requestJson<{ ok: boolean }>(
      `/api/v1/volumes/${encodeURIComponent(id)}${buildQuery({ deleteFiles })}`,
      { method: "DELETE" },
    );
  },

  async createVolume(body: CreateVolumeRequest): Promise<CreateVolumeResponse> {
    const res = await requestJson<CreateVolumeResponse>("/api/v1/volumes/create", {
      method: "POST",
      body: JSON.stringify(body),
    });
    return {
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

  async runScrub(volumeId: string, body: { repair: boolean; engine?: EngineName }): Promise<OpResult> {
    return requestJson<OpResult>(`/api/v1/volumes/${encodeURIComponent(volumeId)}/ops/scrub`, {
      method: "POST",
      body: JSON.stringify(body),
    });
  },

  async runBalance(
    volumeId: string,
    body: { dconvert?: string; mconvert?: string; dusage?: number; engine?: EngineName },
  ): Promise<OpResult> {
    return requestJson<OpResult>(`/api/v1/volumes/${encodeURIComponent(volumeId)}/ops/balance`, {
      method: "POST",
      body: JSON.stringify(body),
    });
  },

  async runDiscard(volumeId: string, body: { engine?: EngineName }): Promise<OpResult> {
    return requestJson<OpResult>(`/api/v1/volumes/${encodeURIComponent(volumeId)}/ops/discard`, {
      method: "POST",
      body: JSON.stringify(body),
    });
  },

  async runVerify(volumeId: string, body: { engine?: EngineName }): Promise<OpResult> {
    return requestJson<OpResult>(`/api/v1/volumes/${encodeURIComponent(volumeId)}/ops/verify`, {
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
    params: { path?: string; subvol?: string; engine?: EngineName },
  ): Promise<{ path: string; entries: FileEntry[] }> {
    const res = await requestJson<{ path: string; entries?: FileEntry[] | null }>(
      `/api/v1/volumes/${encodeURIComponent(volumeId)}/files${buildQuery({
        path: params.path ?? "/",
        subvol: params.subvol,
        engine: params.engine,
      })}`,
    );
    return {
      path: res.path ?? params.path ?? "/",
      entries: res.entries ?? [],
    };
  },

  getFileContentUrl(volumeId: string, path: string, subvol?: string, engine?: EngineName): string {
    return `/api/v1/volumes/${encodeURIComponent(volumeId)}/files/content${buildQuery({
      path,
      subvol,
      engine,
    })}`;
  },

  async getFileContentText(
    volumeId: string,
    path: string,
    subvol?: string,
    engine?: EngineName,
  ): Promise<{ text: string; contentType: string; size: number }> {
    const url = this.getFileContentUrl(volumeId, path, subvol, engine);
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

  async mkdir(volumeId: string, body: { path: string; engine?: EngineName }): Promise<unknown> {
    return requestJson(`/api/v1/volumes/${encodeURIComponent(volumeId)}/files/mkdir`, {
      method: "POST",
      body: JSON.stringify(body),
    });
  },

  async uploadFile(
    volumeId: string,
    params: { path: string; compress?: string; nocow?: boolean; engine?: EngineName },
    file: File | Blob,
    fileName?: string,
  ): Promise<unknown> {
    const form = new FormData();
    form.append("file", file, fileName ?? (file instanceof File ? file.name : "upload.bin"));
    return requestJson(
      `/api/v1/volumes/${encodeURIComponent(volumeId)}/files/upload${buildQuery({
        path: params.path,
        compress: params.compress ?? "none",
        nocow: params.nocow ?? false,
        engine: params.engine,
      })}`,
      {
        method: "POST",
        body: form,
      },
    );
  },

  async deleteFile(volumeId: string, path: string, engine?: EngineName): Promise<{ ok: boolean }> {
    return requestJson<{ ok: boolean }>(
      `/api/v1/volumes/${encodeURIComponent(volumeId)}/files${buildQuery({ path, engine })}`,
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
      engine?: EngineName;
    },
  ): Promise<unknown> {
    return requestJson(`/api/v1/volumes/${encodeURIComponent(volumeId)}/files/reflink`, {
      method: "POST",
      body: JSON.stringify(body),
    });
  },

  async getXattrs(volumeId: string, path: string, engine?: EngineName): Promise<XattrEntry[]> {
    const res = await requestJson<{ xattrs?: XattrEntry[] | null }>(
      `/api/v1/volumes/${encodeURIComponent(volumeId)}/files/xattr${buildQuery({ path, engine })}`,
    );
    return res.xattrs ?? [];
  },

  async setXattr(
    volumeId: string,
    body: { path: string; name: string; value: string; engine?: EngineName },
  ): Promise<unknown> {
    return requestJson(`/api/v1/volumes/${encodeURIComponent(volumeId)}/files/xattr`, {
      method: "PUT",
      body: JSON.stringify(body),
    });
  },

  async deleteXattr(
    volumeId: string,
    path: string,
    name: string,
    engine?: EngineName,
  ): Promise<{ ok: boolean }> {
    return requestJson<{ ok: boolean }>(
      `/api/v1/volumes/${encodeURIComponent(volumeId)}/files/xattr${buildQuery({ path, name, engine })}`,
      { method: "DELETE" },
    );
  },

  async setChattr(
    volumeId: string,
    body: { path: string; flag: ChattrFlag; engine?: EngineName },
  ): Promise<unknown> {
    return requestJson(`/api/v1/volumes/${encodeURIComponent(volumeId)}/files/chattr`, {
      method: "POST",
      body: JSON.stringify(body),
    });
  },

  async enableVerity(volumeId: string, body: { path: string; engine?: EngineName }): Promise<{ digest: string }> {
    return requestJson<{ digest: string }>(
      `/api/v1/volumes/${encodeURIComponent(volumeId)}/files/verity/enable`,
      {
        method: "POST",
        body: JSON.stringify(body),
      },
    );
  },

  async measureVerity(volumeId: string, path: string, engine?: EngineName): Promise<{ digest: string }> {
    return requestJson<{ digest: string }>(
      `/api/v1/volumes/${encodeURIComponent(volumeId)}/files/verity/measure${buildQuery({ path, engine })}`,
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
