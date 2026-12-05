export type VolumeTab = "overview" | "subvols" | "files" | "maintenance" | "quota";

export type AppRoute =
  | { page: "overview" }
  | { page: "create" }
  | { page: "volume"; volumeId: string; tab: VolumeTab };

const VALID_TABS: readonly VolumeTab[] = [
  "overview",
  "subvols",
  "files",
  "maintenance",
  "quota",
];

export function parseRoute(pathname: string): AppRoute {
  const clean = pathname.replace(/\/+$/, "") || "/";
  if (clean === "/create") {
    return { page: "create" };
  }
  const m = clean.match(/^\/volumes\/([^/]+)(?:\/([^/]+))?$/);
  if (m) {
    const volumeId = decodeURIComponent(m[1]);
    const rawTab = m[2] as VolumeTab | undefined;
    const tab: VolumeTab = rawTab && VALID_TABS.includes(rawTab) ? rawTab : "overview";
    return { page: "volume", volumeId, tab };
  }
  return { page: "overview" };
}

export function routeToPath(route: AppRoute): string {
  if (route.page === "overview") return "/";
  if (route.page === "create") return "/create";
  const base = `/volumes/${encodeURIComponent(route.volumeId)}`;
  return route.tab === "overview" ? base : `${base}/${route.tab}`;
}
