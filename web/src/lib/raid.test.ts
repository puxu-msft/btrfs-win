import { describe, expect, it } from "vitest";
import {
  coerceProfileForDiskCount,
  estimateUsableBytes,
  getAllowedProfiles,
  isProfileAllowedForDiskCount,
  pickDefaultProfiles,
} from "./raid";
import { parseRoute, routeToPath } from "./route";

describe("RAID profile rules", () => {
  it("enforces minimum disk counts for each profile", () => {
    expect(isProfileAllowedForDiskCount("single", 1)).toBe(true);
    expect(isProfileAllowedForDiskCount("dup", 1)).toBe(true);
    expect(isProfileAllowedForDiskCount("raid0", 1)).toBe(false);
    expect(isProfileAllowedForDiskCount("raid1", 1)).toBe(false);

    expect(isProfileAllowedForDiskCount("raid1", 2)).toBe(true);
    expect(isProfileAllowedForDiskCount("raid1c3", 2)).toBe(false);

    expect(isProfileAllowedForDiskCount("raid1c3", 3)).toBe(true);
    expect(isProfileAllowedForDiskCount("raid1c4", 3)).toBe(false);
    expect(isProfileAllowedForDiskCount("raid10", 3)).toBe(false);

    expect(isProfileAllowedForDiskCount("raid1c4", 4)).toBe(true);
    expect(isProfileAllowedForDiskCount("raid10", 4)).toBe(true);
  });

  it("filters allowed profiles accurately by disk count", () => {
    expect(getAllowedProfiles(1).map((p) => p.id)).toEqual(["single", "dup"]);
    expect(getAllowedProfiles(2).map((p) => p.id)).toEqual([
      "single",
      "dup",
      "raid0",
      "raid1",
    ]);
    expect(getAllowedProfiles(3).map((p) => p.id)).toEqual([
      "single",
      "dup",
      "raid0",
      "raid1",
      "raid1c3",
    ]);
    expect(getAllowedProfiles(4).map((p) => p.id)).toEqual([
      "single",
      "dup",
      "raid0",
      "raid1",
      "raid1c3",
      "raid1c4",
      "raid10",
    ]);
  });

  it("picks sensible defaults and coerces invalid profiles when disk count drops", () => {
    expect(pickDefaultProfiles(1)).toEqual({ dataProfile: "single", metaProfile: "dup" });
    expect(pickDefaultProfiles(2)).toEqual({ dataProfile: "raid1", metaProfile: "raid1" });
    expect(pickDefaultProfiles(3)).toEqual({ dataProfile: "raid1", metaProfile: "raid1c3" });

    expect(coerceProfileForDiskCount("raid1c4", 2, "meta")).toBe("raid1");
    expect(coerceProfileForDiskCount("raid10", 1, "data")).toBe("single");
    expect(coerceProfileForDiskCount("raid1", 3, "data")).toBe("raid1");
  });

  it("estimates usable bytes accurately across profiles", () => {
    const gib = 1024 ** 3;
    expect(estimateUsableBytes(gib, 1, "single")).toBe(gib);
    expect(estimateUsableBytes(gib, 2, "raid0")).toBe(2 * gib);
    expect(estimateUsableBytes(gib, 2, "raid1")).toBe(gib);
    expect(estimateUsableBytes(gib, 3, "raid1c3")).toBe(gib);
    expect(estimateUsableBytes(gib, 4, "raid1c4")).toBe(gib);
    expect(estimateUsableBytes(gib, 4, "raid10")).toBe(2 * gib);
  });
});

describe("SPA route parser & serializer", () => {
  it("parses and serializes overview, create, and volume tabs", () => {
    expect(parseRoute("/")).toEqual({ page: "overview" });
    expect(parseRoute("/create")).toEqual({ page: "create" });
    expect(parseRoute("/volumes/vol-1")).toEqual({
      page: "volume",
      volumeId: "vol-1",
      tab: "overview",
    });
    expect(parseRoute("/volumes/vol%201/maintenance")).toEqual({
      page: "volume",
      volumeId: "vol 1",
      tab: "maintenance",
    });
    expect(parseRoute("/volumes/vol-1/unknown")).toEqual({
      page: "volume",
      volumeId: "vol-1",
      tab: "overview",
    });

    expect(routeToPath({ page: "overview" })).toBe("/");
    expect(routeToPath({ page: "create" })).toBe("/create");
    expect(
      routeToPath({ page: "volume", volumeId: "vol-1", tab: "files" }),
    ).toBe("/volumes/vol-1/files");
  });
});
