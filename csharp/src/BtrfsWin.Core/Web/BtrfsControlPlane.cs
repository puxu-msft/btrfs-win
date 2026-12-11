using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using BtrfsWin.Core.BlockDev;
using BtrfsWin.Core.Btrfs;
using BtrfsWin.Core.WinFsp;

namespace BtrfsWin.Core.Web;

public sealed class WebControlPlaneOptions
{
    public string ListenAddr { get; init; } = "127.0.0.1:8787";
    public string? StateFilePath { get; init; }
    public string? EngineSearchRoot { get; init; }
    public IDefenderExecutor? DefenderExecutor { get; init; }
    internal Func<List<PhysicalDiskDto>>? DiskEnumeratorOverride { get; init; }
    internal Func<int?>? SystemDiskNumberOverride { get; init; }
    internal Func<(bool Ok, List<PhysicalDiskDto> Disks)>? AuthoritativeDiskProbeOverride { get; init; }
    internal Action<IReadOnlyList<string>>? OnBeforeDestructiveFormatForTest { get; init; }
}

/// <summary>
/// Pure REST API v1 control plane for btrfs-win (C# / .NET 11 NativeAOT).
/// Serves /api/v1/* (and minimal JSON health on /) designed to pair cleanly with an external Caddy static host.
/// In-process zero-subprocess execution for engine=csharp, seamless CLI delegation for engine=go|zig.
/// </summary>
public sealed class BtrfsControlPlane : IDisposable
{
    private readonly WebControlPlaneOptions _opts;
    private readonly SystemDiscovery _discovery;
    private readonly StateAndJobStore _store;
    private readonly MountManager _mounts;
    private readonly WindowsDefenderManager _defender;
    private readonly LightweightHttpServer _server;
    private int _disposed;

    public string BoundAddress => _server.BoundAddress;
    public int BoundPort => _server.BoundPort;
    public StateAndJobStore Store => _store;
    public MountManager Mounts => _mounts;
    public SystemDiscovery Discovery => _discovery;
    public WindowsDefenderManager Defender => _defender;

    public BtrfsControlPlane(WebControlPlaneOptions? options = null)
    {
        _opts = options ?? new WebControlPlaneOptions();
        _discovery = new SystemDiscovery(_opts.EngineSearchRoot);
        _store = new StateAndJobStore(_opts.StateFilePath);
        _mounts = new MountManager(_discovery);
        _defender = new WindowsDefenderManager(_opts.DefenderExecutor ?? WindowsDefenderExecutor.Instance);
        _server = new LightweightHttpServer(_opts.ListenAddr, HandleRequestAsync);
    }

    public void Start() => _server.Start();

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
            return;
        _server.Dispose();
        _mounts.Dispose();
    }

    // --- Central Router ---

    private async Task HandleRequestAsync(HttpRequestContext req, HttpResponseWriter res)
    {
        string path = req.Path;
        if (path.Length > 1 && path.EndsWith('/'))
            path = path.TrimEnd('/');

        try
        {
            // Minimal root health check (frontend hosted separately via Caddy)
            if (req.Method == "GET" && (path == "/" || path == "/health" || path == "/api/v1/health"))
            {
                await res.WriteJsonAsync(200, new HealthResponse(), BtrfsWebJsonContext.Default.HealthResponse).ConfigureAwait(false);
                return;
            }

            if (path == "/api/v1/system" && req.Method == "GET")
            {
                await HandleGetSystemAsync(res).ConfigureAwait(false);
                return;
            }
            if (path == "/api/v1/disks" && req.Method == "GET")
            {
                await HandleGetDisksAsync(res).ConfigureAwait(false);
                return;
            }
            if (path == "/api/v1/jobs" && req.Method == "GET")
            {
                await res.WriteJsonAsync(200, new JobsListResponse { Jobs = _store.ListJobs() }, BtrfsWebJsonContext.Default.JobsListResponse).ConfigureAwait(false);
                return;
            }

            // Windows Defender (strictly opt-in, never called automatically)
            if (path == "/api/v1/defender/status" && req.Method == "GET")
            {
                var status = _defender.GetStatus();
                await res.WriteJsonAsync(200, status, BtrfsWebJsonContext.Default.DefenderStatusDto).ConfigureAwait(false);
                return;
            }
            if (path == "/api/v1/defender/exclusion" && req.Method == "POST")
            {
                await HandleDefenderExclusionAsync(req, res).ConfigureAwait(false);
                return;
            }

            // Volumes collection
            if (path == "/api/v1/volumes" && req.Method == "GET")
            {
                await HandleListVolumesAsync(res).ConfigureAwait(false);
                return;
            }
            if (path == "/api/v1/volumes/register" && req.Method == "POST")
            {
                await HandleRegisterVolumeAsync(req, res).ConfigureAwait(false);
                return;
            }
            if (path == "/api/v1/volumes/create" && req.Method == "POST")
            {
                await HandleCreateVolumeAsync(req, res).ConfigureAwait(false);
                return;
            }
            if (path == "/api/v1/volumes/probe" && req.Method == "POST")
            {
                await HandleProbeVolumeAsync(req, res).ConfigureAwait(false);
                return;
            }

            // Mounts collection
            if (path == "/api/v1/mounts" && req.Method == "GET")
            {
                await res.WriteJsonAsync(200, new MountsListResponse { Mounts = _mounts.ListMounts() }, BtrfsWebJsonContext.Default.MountsListResponse).ConfigureAwait(false);
                return;
            }
            if (path == "/api/v1/mounts" && req.Method == "POST")
            {
                await HandleCreateMountAsync(req, res).ConfigureAwait(false);
                return;
            }
            if (path.StartsWith("/api/v1/mounts/", StringComparison.Ordinal) && req.Method == "DELETE")
            {
                string mountId = path["/api/v1/mounts/".Length..];
                bool forceUnmount = ParseBool(req.GetQuery("force"));
                var stopped = _mounts.Unmount(mountId, force: forceUnmount);
                var job = _store.StartJob("unmount", stopped.VolumeId, stopped.Engine);
                _store.CompleteJob(job, $"Unmounted {stopped.MountPoint}");
                await res.WriteJsonAsync(200, stopped, BtrfsWebJsonContext.Default.MountDto).ConfigureAwait(false);
                return;
            }

            // Per-volume routes: /api/v1/volumes/{id}[/...]
            const string volPrefix = "/api/v1/volumes/";
            if (path.StartsWith(volPrefix, StringComparison.Ordinal))
            {
                string tail = path[volPrefix.Length..];
                int slash = tail.IndexOf('/');
                string volId = slash < 0 ? tail : tail[..slash];
                string subPath = slash < 0 ? string.Empty : tail[slash..];
                await HandleVolumeSubrouteAsync(req, res, volId, subPath).ConfigureAwait(false);
                return;
            }

            await res.WriteErrorAsync(404, $"Route not found: {req.Method} {req.Path}", "NOT_FOUND").ConfigureAwait(false);
        }
        catch (HttpBadRequestException httpEx)
        {
            await res.WriteErrorAsync(httpEx.StatusCode, httpEx.Message, httpEx.Code, httpEx.MountId, httpEx.CanUnmount).ConfigureAwait(false);
        }
        catch (DefenderOperationException defEx)
        {
            await res.WriteErrorAsync(defEx.StatusCode, defEx.Message, defEx.Code).ConfigureAwait(false);
        }
        catch (BtrfsException bex)
        {
            int status = bex.Kind switch
            {
                BtrfsErrorKind.NotFound => 404,
                BtrfsErrorKind.AlreadyExists => 409,
                BtrfsErrorKind.NotEmpty => 409,
                BtrfsErrorKind.ReadOnlyFs => 403,
                BtrfsErrorKind.InvalidPath => 400,
                BtrfsErrorKind.NotDir => 400,
                BtrfsErrorKind.IsDir => 400,
                BtrfsErrorKind.NoSpace => 400,
                BtrfsErrorKind.Unsupported or BtrfsErrorKind.UnsupportedProfile => 400,
                BtrfsErrorKind.CorruptData => 422,
                _ => 500,
            };
            await res.WriteErrorAsync(status, bex.Message, bex.Kind.ToString().ToUpperInvariant()).ConfigureAwait(false);
        }
        catch (ArgumentException aex)
        {
            await res.WriteErrorAsync(400, aex.Message, "BAD_REQUEST").ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            await res.WriteErrorAsync(500, ex.Message, "INTERNAL_ERROR").ConfigureAwait(false);
        }
    }

    // --- System & Disks ---

    private Task HandleGetSystemAsync(HttpResponseWriter res)
    {
        var (wfInstalled, wfVer, _) = SystemDiscovery.ProbeWinFsp();
        var info = new SystemInfoResponse
        {
            ControlPlane = "csharp",
            Version = "0.7.0",
            ListenAddr = _server.BoundAddress,
            WinFspInstalled = wfInstalled,
            WinFspVersion = wfVer ?? string.Empty,
            FreeDriveLetters = SystemDiscovery.GetFreeDriveLetters(),
            Engines = _discovery.DiscoverEngines(),
        };
        return res.WriteJsonAsync(200, info, BtrfsWebJsonContext.Default.SystemInfoResponse);
    }

    private Task HandleGetDisksAsync(HttpResponseWriter res)
    {
        var disks = SystemDiscovery.EnumerateDisks();
        return res.WriteJsonAsync(200, new DisksResponse { Disks = disks }, BtrfsWebJsonContext.Default.DisksResponse);
    }

    // --- Windows Defender (Opt-In Only) ---

    private Task HandleDefenderExclusionAsync(HttpRequestContext req, HttpResponseWriter res)
    {
        var body = req.ReadJson(BtrfsWebJsonContext.Default.DefenderExclusionRequest)
            ?? throw new HttpBadRequestException(400, "JSON body is required");

        string actionLabel = string.IsNullOrWhiteSpace(body.Action) ? "unknown" : body.Action.Trim().ToLowerInvariant();
        string kindLabel = string.IsNullOrWhiteSpace(body.Kind) ? "path" : body.Kind.Trim().ToLowerInvariant();
        var job = _store.StartJob($"defender-{actionLabel}", null, "csharp");
        try
        {
            var result = _defender.ApplyExclusion(body.Action, body.Kind, body.Target, body.Confirmed);
            string verb = result.Action == "add" ? "Added" : "Removed";
            string summary = $"{verb} Windows Defender {result.Kind} exclusion: {result.Target}";
            _store.CompleteJob(job, summary, summary);
            return res.WriteJsonAsync(200, result, BtrfsWebJsonContext.Default.DefenderExclusionResponse);
        }
        catch (Exception ex)
        {
            _store.FailJob(job, $"[{kindLabel}] {ex.Message}");
            throw;
        }
    }

    // --- Volumes ---

    private VolumeViewDto ToVolumeView(VolumeRecord v)
    {
        var active = _mounts.FindActiveMountForVolume(v.Id, v.Devices);
        ulong totalBytes = v.TotalBytes;
        ulong bytesUsed = 0;
        string csumType = string.Empty;
        string label = v.Label;
        string fsid = v.Fsid;
        ulong numDevices = v.NumDevices;
        var dataProfiles = new List<string>();
        var metaProfiles = new List<string>();
        int subvolCount = 0;

        try
        {
            using var devs = DeviceSet.Open(v.Devices, readOnly: true);
            using var fs = BtrfsFileSystem.Open(devs);
            var sb = fs.Superblock;
            totalBytes = sb.TotalBytes;
            bytesUsed = sb.BytesUsed;
            csumType = Checksums.CsumTypeName(sb.CsumType);
            label = sb.LabelString;
            fsid = BtrfsFormatting.FormatUuid(sb.Fsid);
            numDevices = sb.NumDevices;
            subvolCount = fs.ListSubvolumes().Count;

            var dpSet = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var mpSet = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var c in fs.Chunks)
            {
                string prof = BtrfsOptions.ProfileName(c.Type);
                if ((c.Type & BtrfsConstants.BlockGroupData) != 0 && dpSet.Add(prof))
                    dataProfiles.Add(prof);
                if ((c.Type & BtrfsConstants.BlockGroupMetadata) != 0 && mpSet.Add(prof))
                    metaProfiles.Add(prof);
            }
        }
        catch
        {
            // Keep persisted summary metadata when backing media is offline or unavailable.
        }

        string normalizedKind = v.Kind switch
        {
            "raw" => "physical",
            "multidev" => "raid",
            _ => v.Kind,
        };

        return new VolumeViewDto
        {
            Id = v.Id,
            Name = v.Name,
            Kind = normalizedKind,
            Devices = [.. v.Devices],
            Label = label,
            Fsid = fsid,
            TotalBytes = totalBytes,
            BytesUsed = bytesUsed,
            CsumType = csumType,
            DataProfiles = dataProfiles,
            MetaProfiles = metaProfiles,
            SubvolCount = subvolCount,
            NumDevices = numDevices,
            Mounted = active is not null,
            MountId = active?.Id,
            MountPoint = active?.MountPoint,
            MountEngine = active?.Engine,
        };
    }

    private Task HandleListVolumesAsync(HttpResponseWriter res)
    {
        var views = _store.ListVolumes().Select(ToVolumeView).ToList();
        return res.WriteJsonAsync(200, new VolumesListResponse { Volumes = views }, BtrfsWebJsonContext.Default.VolumesListResponse);
    }

    private Task HandleRegisterVolumeAsync(HttpRequestContext req, HttpResponseWriter res)
    {
        var body = req.ReadJson(BtrfsWebJsonContext.Default.RegisterVolumeRequest)
            ?? throw new HttpBadRequestException(400, "JSON body is required");

        var registered = new List<VolumeViewDto>();

        bool isDirScan = (!string.IsNullOrWhiteSpace(body.ScanDir) && (body.Devices is null || body.Devices.Count == 0) && string.IsNullOrWhiteSpace(body.Path)) ||
                         (!string.IsNullOrWhiteSpace(body.Path) && Directory.Exists(body.Path.Trim()));

        if (isDirScan)
        {
            string dir = !string.IsNullOrWhiteSpace(body.ScanDir) ? body.ScanDir.Trim() : body.Path!.Trim();
            if (!Directory.Exists(dir))
                throw new HttpBadRequestException(404, $"Directory '{dir}' does not exist", "DIR_NOT_FOUND");

            // Group all Btrfs images/VHDXs in the directory by FSID so multi-volume and multi-device pools register cleanly.
            var byFsid = new Dictionary<string, List<string>>(StringComparer.OrdinalIgnoreCase);
            foreach (string f in Directory.EnumerateFiles(dir))
            {
                if (!SystemDiscovery.HasBtrfsMagic(f))
                    continue;
                try
                {
                    using var probe = BlockDeviceFactory.Open(f, readOnly: true);
                    var psb = BtrfsFileSystem.ReadBestSuperblock(probe);
                    string fsidKey = BtrfsFormatting.FormatUuid(psb.Fsid);
                    if (!byFsid.TryGetValue(fsidKey, out var list))
                    {
                        list = [];
                        byFsid[fsidKey] = list;
                    }
                    list.Add(Path.GetFullPath(f));
                }
                catch { }
            }

            if (byFsid.Count == 0)
                throw new HttpBadRequestException(404, $"No Btrfs images found in directory '{dir}'", "NO_BTRFS_FOUND");

            foreach (var (_, groupPaths) in byFsid)
            {
                string? overrideName = byFsid.Count == 1 ? body.Name : null;
                var saved = RegisterSinglePool(groupPaths, dir, overrideName, body.Kind);
                registered.Add(ToVolumeView(saved));
            }
            return res.WriteJsonAsync(200, new VolumesListResponse { Volumes = registered }, BtrfsWebJsonContext.Default.VolumesListResponse);
        }

        var devPaths = new List<string>();
        if (body.Devices is { Count: > 0 })
        {
            foreach (string d in body.Devices)
                devPaths.AddRange(BlockDeviceFactory.SplitDeviceSpec(d));
        }
        else if (!string.IsNullOrWhiteSpace(body.Path))
        {
            devPaths.AddRange(BlockDeviceFactory.SplitDeviceSpec(body.Path.Trim()));
        }
        else
        {
            throw new HttpBadRequestException(400, "Provide 'devices', 'path', or 'scanDir'");
        }

        string? scanDir = body.ScanDir;
        if (string.IsNullOrWhiteSpace(scanDir) && devPaths.Count == 1 && !BlockDeviceFactory.IsRawDevicePath(devPaths[0]))
            scanDir = Path.GetDirectoryName(Path.GetFullPath(devPaths[0]));

        var singleSaved = RegisterSinglePool(devPaths, scanDir, body.Name, body.Kind);
        registered.Add(ToVolumeView(singleSaved));
        return res.WriteJsonAsync(200, new VolumesListResponse { Volumes = registered }, BtrfsWebJsonContext.Default.VolumesListResponse);
    }

    private VolumeRecord RegisterSinglePool(List<string> devPaths, string? scanDir, string? requestedName, string? requestedKind)
    {
        using var devs = DeviceSet.Open(devPaths, readOnly: true, scanDir: scanDir);
        using var fs = BtrfsFileSystem.Open(devs);
        var sb = fs.Superblock;

        var resolvedPaths = devs.Members.Select(m =>
            BlockDeviceFactory.IsRawDevicePath(m.Path) ? m.Path : Path.GetFullPath(m.Path)).ToList();

        string kind = !string.IsNullOrWhiteSpace(requestedKind)
            ? NormalizeVolumeKind(requestedKind)
            : InferVolumeKind(resolvedPaths);
        string name = !string.IsNullOrWhiteSpace(requestedName)
            ? requestedName.Trim()
            : (!string.IsNullOrWhiteSpace(sb.LabelString)
                ? sb.LabelString
                : Path.GetFileNameWithoutExtension(resolvedPaths[0]));

        var now = DateTime.UtcNow;
        var saved = _store.UpsertVolume(new VolumeRecord
        {
            Id = Guid.NewGuid().ToString("N")[..12],
            Name = name,
            Kind = kind,
            Devices = resolvedPaths,
            Fsid = BtrfsFormatting.FormatUuid(sb.Fsid),
            Label = sb.LabelString,
            NumDevices = sb.NumDevices,
            TotalBytes = sb.TotalBytes,
            CreatedAt = now,
            UpdatedAt = now,
        });

        var job = _store.StartJob("register", saved.Id, "csharp");
        _store.CompleteJob(job, $"Registered volume '{saved.Name}' ({saved.Devices.Count} device(s), FSID {saved.Fsid})");
        return saved;
    }

    private Task HandleCreateVolumeAsync(HttpRequestContext req, HttpResponseWriter res)
    {
        var body = req.ReadJson(BtrfsWebJsonContext.Default.CreateVolumeRequest)
            ?? throw new HttpBadRequestException(400, "JSON body is required");

        string kind = NormalizeVolumeKind(string.IsNullOrWhiteSpace(body.Kind) ? "image" : body.Kind);
        long sizeBytes = body.SizeBytes > 0
            ? body.SizeBytes
            : (body.SizeMiB > 0 ? body.SizeMiB * 1024L * 1024L : 256L * 1024L * 1024L);
        if (kind != "physical" && sizeBytes < 16L * 1024 * 1024)
            throw new HttpBadRequestException(400, "Minimum Btrfs volume size is 16 MiB");

        // Accept `paths` (canonical web/src/api/types.ts), plus backward-compatible `devices` and `path`.
        var targetDevices = new List<string>();
        if (body.Paths is { Count: > 0 })
        {
            foreach (string p in body.Paths)
                targetDevices.AddRange(BlockDeviceFactory.SplitDeviceSpec(p));
        }
        else if (body.Devices is { Count: > 0 })
        {
            foreach (string d in body.Devices)
                targetDevices.AddRange(BlockDeviceFactory.SplitDeviceSpec(d));
        }
        else if (!string.IsNullOrWhiteSpace(body.Path))
        {
            targetDevices.AddRange(BlockDeviceFactory.SplitDeviceSpec(body.Path));
        }
        else
        {
            throw new HttpBadRequestException(400, "Provide 'paths', 'devices', or 'path' for volume creation");
        }

        // api-destructive-guard: authoritative physical disk/partition identity check — FAIL CLOSED if disk
        // identity cannot be verified, and NEVER let -force bypass system/boot disk protection!
        bool isPhysical = kind == "physical" || targetDevices.Any(BlockDeviceFactory.IsRawDevicePath);
        if (isPhysical)
        {
            ValidatePhysicalTargetsNotSystemOrBoot(targetDevices);
        }

        _opts.OnBeforeDestructiveFormatForTest?.Invoke(targetDevices);

        string engine = NormalizeEngine(body.Engine);
        bool useVhdx = !isPhysical && (kind == "vhdx" || body.VhdxFixed || targetDevices.Any(VhdxBlockDevice.IsVhdxPath));
        if (useVhdx && kind == "image")
            kind = "vhdx";

        string? csumArg = !string.IsNullOrWhiteSpace(body.Csum) ? body.Csum : body.CsumType;
        string? metaProfArg = !string.IsNullOrWhiteSpace(body.MetaProfile) ? body.MetaProfile : body.MetadataProfile;

        var job = _store.StartJob("create", null, engine);
        try
        {
            string mkfsOut;
            if (engine == "csharp")
            {
                var opts = MkfsOptions.Default();
                if (!string.IsNullOrWhiteSpace(body.Label)) opts.Label = body.Label.Trim();
                if (!string.IsNullOrWhiteSpace(csumArg)) opts.CsumType = BtrfsMkfs.ParseCsumType(csumArg);
                if (!string.IsNullOrWhiteSpace(body.DataProfile))
                {
                    opts.DataProfile = BtrfsOptions.ParseProfile(body.DataProfile);
                    opts.HasDataProfile = true;
                }
                if (!string.IsNullOrWhiteSpace(metaProfArg))
                {
                    opts.MetadataProfile = BtrfsOptions.ParseProfile(metaProfArg);
                    opts.HasMetadataProfile = true;
                }
                if (body.SectorSize > 0) opts.SectorSize = (uint)body.SectorSize;
                if (body.NodeSize > 0)
                {
                    opts.NodeSize = (uint)body.NodeSize;
                    opts.HasNodeSize = true;
                }
                if (body.Mixed) opts.MixedBg = true;
                if (body.Features is { Count: > 0 })
                    BtrfsMkfs.ParseFeatures(string.Join(',', body.Features), opts);

                var rep = BtrfsMkfs.PrepareAndFormatPaths(
                    targetDevices,
                    isPhysical ? 0UL : (ulong)sizeBytes,
                    useVhdx: useVhdx,
                    vhdxFixed: body.VhdxFixed,
                    force: body.Force,
                    opts);

                mkfsOut =
                    $"mkfs: fsid={BtrfsFormatting.FormatUuid(rep.Fsid)} label=\"{rep.Label}\" devices={rep.NumDevices} " +
                    $"total={rep.TotalBytes} used={rep.BytesUsed} csum={Checksums.CsumTypeName(rep.CsumType)} " +
                    $"sector={rep.SectorSize} node={rep.NodeSize} data={rep.DataProfile} meta={rep.MetaProfile} sys={rep.SysProfile} " +
                    $"compat_ro=0x{rep.CompatRoFlags:x} incompat=0x{rep.IncompatFlags:x}";
            }
            else
            {
                var mkfsEngine = _discovery.FindMkfsCapableEngine(engine);
                if (mkfsEngine is null || string.IsNullOrEmpty(mkfsEngine.Path))
                {
                    throw new HttpBadRequestException(
                        501,
                        $"Requested mkfs engine '{engine}' is not available or does not support mkfs.",
                        "MKFS_ENGINE_NOT_FOUND");
                }

                // Frozen cross-language mkfs CLI contract: -label, -csum, -data, -metadata, -features, -sectorsize, -nodesize, -size, -vhdx/-vhdx-fixed, -force
                var mkfsArgs = new List<string> { "mkfs" };
                if (!string.IsNullOrWhiteSpace(body.Label)) { mkfsArgs.Add("-label"); mkfsArgs.Add(body.Label.Trim()); }
                if (!string.IsNullOrWhiteSpace(csumArg)) { mkfsArgs.Add("-csum"); mkfsArgs.Add(csumArg.Trim()); }
                if (!string.IsNullOrWhiteSpace(body.DataProfile)) { mkfsArgs.Add("-data"); mkfsArgs.Add(body.DataProfile.Trim()); }
                if (!string.IsNullOrWhiteSpace(metaProfArg)) { mkfsArgs.Add("-metadata"); mkfsArgs.Add(metaProfArg.Trim()); }
                if (body.SectorSize > 0) { mkfsArgs.Add("-sectorsize"); mkfsArgs.Add(body.SectorSize.ToString(CultureInfo.InvariantCulture)); }
                if (body.NodeSize > 0) { mkfsArgs.Add("-nodesize"); mkfsArgs.Add(body.NodeSize.ToString(CultureInfo.InvariantCulture)); }

                var feats = new List<string>();
                if (body.Features is { Count: > 0 })
                    feats.AddRange(body.Features.Where(f => !string.IsNullOrWhiteSpace(f)).Select(f => f.Trim()));
                if (body.Mixed && !feats.Any(f => f.Equals("mixed-bg", StringComparison.OrdinalIgnoreCase) || f.Equals("mixed", StringComparison.OrdinalIgnoreCase)))
                    feats.Add("mixed-bg");
                if (feats.Count > 0) { mkfsArgs.Add("-features"); mkfsArgs.Add(string.Join(',', feats)); }

                if (!isPhysical && sizeBytes > 0) { mkfsArgs.Add("-size"); mkfsArgs.Add(sizeBytes.ToString(CultureInfo.InvariantCulture)); }
                if (body.VhdxFixed) mkfsArgs.Add("-vhdx-fixed");
                else if (useVhdx) mkfsArgs.Add("-vhdx");
                if (body.Force) mkfsArgs.Add("-force");
                mkfsArgs.Add(string.Join(',', targetDevices));

                mkfsOut = RunExternalEngine(mkfsEngine.Path, mkfsArgs, timeoutMs: 120_000);
            }

            // Inspect newly created volume and register it in persistent state.
            using var devs = DeviceSet.Open(targetDevices, readOnly: true);
            using var fs = BtrfsFileSystem.Open(devs);
            var sb = fs.Superblock;

            var resolved = devs.Members.Select(m =>
                BlockDeviceFactory.IsRawDevicePath(m.Path) ? m.Path : Path.GetFullPath(m.Path)).ToList();
            string volName = !string.IsNullOrWhiteSpace(body.Name)
                ? body.Name.Trim()
                : (!string.IsNullOrWhiteSpace(body.Label) ? body.Label.Trim() : Path.GetFileNameWithoutExtension(resolved[0]));

            var now = DateTime.UtcNow;
            var vol = _store.UpsertVolume(new VolumeRecord
            {
                Id = Guid.NewGuid().ToString("N")[..12],
                Name = volName,
                Kind = resolved.Count > 1 ? "raid" : (isPhysical ? "physical" : kind),
                Devices = resolved,
                Fsid = BtrfsFormatting.FormatUuid(sb.Fsid),
                Label = sb.LabelString,
                NumDevices = sb.NumDevices,
                TotalBytes = sb.TotalBytes,
                CreatedAt = now,
                UpdatedAt = now,
            });

            MountDto? mounted = null;
            if (body.AutoMount)
            {
                mounted = _mounts.MountVolume(vol, new CreateMountRequest
                {
                    VolumeId = vol.Id,
                    MountPoint = body.MountPoint,
                    Engine = body.MountEngine ?? engine,
                    ReadOnly = body.ReadOnly,
                    Sync = body.Sync,
                    Discard = body.Discard,
                    Compress = body.Compress,
                    VolName = vol.Name,
                });
            }

            _store.CompleteJob(job, $"Created Btrfs volume '{vol.Name}' via {engine}", mkfsOut);
            return res.WriteJsonAsync(201, new CreateVolumeResponse
            {
                Volume = ToVolumeView(vol),
                Mount = mounted,
                MkfsEngine = engine,
                Output = mkfsOut,
            }, BtrfsWebJsonContext.Default.CreateVolumeResponse);
        }
        catch (Exception ex)
        {
            _store.FailJob(job, ex.Message);
            throw;
        }
    }

    // --- Mounts ---

    private Task HandleCreateMountAsync(HttpRequestContext req, HttpResponseWriter res)
    {
        var body = req.ReadJson(BtrfsWebJsonContext.Default.CreateMountRequest)
            ?? throw new HttpBadRequestException(400, "JSON body is required");

        VolumeRecord vol;
        if (!string.IsNullOrWhiteSpace(body.VolumeId))
        {
            vol = RequireVolume(body.VolumeId);
        }
        else if (body.Devices is { Count: > 0 })
        {
            vol = new VolumeRecord
            {
                Id = "adhoc-" + Guid.NewGuid().ToString("N")[..8],
                Name = body.VolName ?? body.VolumeName ?? Path.GetFileNameWithoutExtension(body.Devices[0]),
                Kind = InferVolumeKind(body.Devices),
                Devices = body.Devices.Select(d => BlockDeviceFactory.IsRawDevicePath(d) ? d : Path.GetFullPath(d)).ToList(),
            };
        }
        else
        {
            throw new HttpBadRequestException(400, "Provide 'volumeId' or 'devices'");
        }

        string engine = NormalizeEngine(body.Engine);
        var job = _store.StartJob("mount", vol.Id, engine);
        try
        {
            var mounted = _mounts.MountVolume(vol, body);
            _store.CompleteJob(job, $"Mounted '{vol.Name}' at {mounted.MountPoint} via {mounted.Engine}");
            return res.WriteJsonAsync(201, new CreateMountResponse { Mount = mounted }, BtrfsWebJsonContext.Default.CreateMountResponse);
        }
        catch (Exception ex)
        {
            _store.FailJob(job, ex.Message);
            throw;
        }
    }

    // --- Per-Volume Subroutes ---

    private async Task HandleVolumeSubrouteAsync(HttpRequestContext req, HttpResponseWriter res, string volId, string subPath)
    {
        if (subPath == string.Empty && req.Method == "DELETE")
        {
            var vol = RequireVolume(volId);
            EnsureNotMountedForOfflineWrite(vol);
            bool deleteFiles = ParseBool(req.GetQuery("deleteFiles"));
            bool anyDeleted = false;
            var failedFiles = new List<string>();
            var remainingDevices = new List<string>();

            if (deleteFiles)
            {
                foreach (string d in vol.Devices)
                {
                    if (BlockDeviceFactory.IsRawDevicePath(d))
                    {
                        failedFiles.Add($"{d}: refusing to delete raw physical device");
                        remainingDevices.Add(d);
                        continue;
                    }
                    if (!File.Exists(d))
                    {
                        failedFiles.Add($"{d}: file not found");
                        continue;
                    }
                    try
                    {
                        File.Delete(d);
                        anyDeleted = true;
                    }
                    catch (Exception ex)
                    {
                        failedFiles.Add($"{d}: {ex.Message}");
                        remainingDevices.Add(d);
                    }
                }
            }

            // delete-false-success: if deleteFiles=true and any target failed, keep remaining entry for retry & report ok=false!
            if (deleteFiles && failedFiles.Count > 0)
            {
                if (remainingDevices.Count > 0)
                {
                    vol.Devices = remainingDevices;
                    vol.UpdatedAt = DateTime.UtcNow;
                    _store.UpsertVolume(vol);
                }
                else
                {
                    _store.RemoveVolume(volId, out _);
                }
                await res.WriteJsonAsync(
                    409,
                    new DeleteVolumeResponse
                    {
                        Ok = false,
                        Deleted = remainingDevices.Count == 0,
                        Id = volId,
                        FilesDeleted = anyDeleted,
                        FailedFiles = failedFiles,
                    },
                    BtrfsWebJsonContext.Default.DeleteVolumeResponse).ConfigureAwait(false);
                return;
            }

            _store.RemoveVolume(volId, out _);
            await res.WriteJsonAsync(
                200,
                new DeleteVolumeResponse
                {
                    Ok = true,
                    Deleted = true,
                    Id = volId,
                    FilesDeleted = anyDeleted,
                    FailedFiles = [],
                },
                BtrfsWebJsonContext.Default.DeleteVolumeResponse).ConfigureAwait(false);
            return;
        }

        if (subPath == "/inspect" && req.Method == "GET")
        {
            await HandleInspectVolumeAsync(req, res, volId).ConfigureAwait(false);
            return;
        }

        // Subvolumes & snapshots
        if (subPath == "/subvols" && req.Method == "GET")
        {
            await HandleListSubvolsAsync(res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/subvols" && req.Method == "POST")
        {
            await HandleCreateSubvolAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/subvols" && req.Method == "DELETE")
        {
            await HandleDeleteSubvolAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/snapshots" && req.Method == "POST")
        {
            await HandleCreateSnapshotAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/subvols/ro" && req.Method == "PATCH")
        {
            await HandleSetSubvolRoAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/subvols/default" && req.Method == "PUT")
        {
            await HandleSetDefaultSubvolAsync(req, res, volId).ConfigureAwait(false);
            return;
        }

        // Maintenance operations (auto-route to control pipe when mounted; offline path when unmounted)
        if (subPath is "/ops/scrub" or "/scrub" && req.Method == "POST")
        {
            await HandleScrubAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath is "/ops/balance" or "/balance" && req.Method == "POST")
        {
            await HandleBalanceAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath is "/ops/discard" or "/discard" && req.Method == "POST")
        {
            await HandleDiscardAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath is "/ops/maintenance" or "/maintenance" && req.Method == "GET")
        {
            await HandleMaintenanceStatusAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath is "/ops/maintenance/cancel" or "/maintenance/cancel" && req.Method == "POST")
        {
            await HandleMaintenanceCancelAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/ops/verify" && req.Method == "POST")
        {
            await HandleVerifyAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/ops/check" && req.Method == "POST")
        {
            await HandleCheckAsync(req, res, volId).ConfigureAwait(false);
            return;
        }

        // Quotas
        if (subPath == "/quota" && req.Method == "GET")
        {
            await HandleGetQuotaAsync(res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/quota/enable" && req.Method == "POST")
        {
            await HandleQuotaEnableAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/quota/limit" && req.Method == "PUT")
        {
            await HandleQuotaLimitAsync(req, res, volId).ConfigureAwait(false);
            return;
        }

        // Files & advanced file ops
        if (subPath == "/files" && req.Method == "GET")
        {
            await HandleListFilesAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/files/content" && req.Method == "GET")
        {
            await HandleGetFileContentAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/files/mkdir" && req.Method == "POST")
        {
            await HandleMkdirAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/files/upload" && req.Method == "POST")
        {
            await HandleUploadFileAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/files" && req.Method == "DELETE")
        {
            await HandleDeleteFileAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/files/reflink" && req.Method == "POST")
        {
            await HandleReflinkAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/files/xattr" && req.Method == "GET")
        {
            await HandleGetXattrsAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/files/xattr" && req.Method == "PUT")
        {
            await HandleSetXattrAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/files/xattr" && req.Method == "DELETE")
        {
            await HandleDeleteXattrAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/files/chattr" && req.Method == "POST")
        {
            await HandleChattrAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/files/verity/enable" && req.Method == "POST")
        {
            await HandleVerityEnableAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/files/verity/measure" && req.Method == "GET")
        {
            await HandleVerityMeasureAsync(req, res, volId).ConfigureAwait(false);
            return;
        }

        // Send / Receive streams
        if (subPath == "/send" && req.Method == "POST")
        {
            await HandleSendAsync(req, res, volId).ConfigureAwait(false);
            return;
        }
        if (subPath == "/receive" && req.Method == "POST")
        {
            await HandleReceiveAsync(req, res, volId).ConfigureAwait(false);
            return;
        }

        await res.WriteErrorAsync(404, $"Unknown volume endpoint: {req.Method} /api/v1/volumes/{volId}{subPath}", "NOT_FOUND").ConfigureAwait(false);
    }

    // --- Inspect ---

    private Task HandleInspectVolumeAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        string engine = NormalizeEngine(req.GetQuery("engine"));
        string? rawOutput = null;

        if (engine != "csharp")
        {
            string exe = RequireExternalEngine(engine);
            rawOutput = RunExternalEngine(exe, ["inspect", DeviceSpec(vol)]);
        }

        using var devs = DeviceSet.Open(vol.Devices, readOnly: true);
        using var fs = BtrfsFileSystem.Open(devs);
        var sb = fs.Superblock;

        var quotaDto = BuildQuotaDto(fs);
        ulong defId = fs.DefaultSubvolId;
        var resp = new VolumeInspectResponse
        {
            VolumeId = vol.Id,
            Engine = engine,
            Superblock = new SuperblockDto
            {
                Label = sb.LabelString,
                Fsid = BtrfsFormatting.FormatUuid(sb.Fsid),
                Generation = sb.Generation,
                CsumType = Checksums.CsumTypeName(sb.CsumType),
                SectorSize = sb.SectorSize,
                NodeSize = sb.NodeSize,
                TotalBytes = sb.TotalBytes,
                BytesUsed = sb.BytesUsed,
                NumDevices = sb.NumDevices,
                IncompatFlags = $"0x{sb.IncompatFlags:x}",
                CompatRoFlags = $"0x{sb.CompatRoFlags:x}",
                Features = CollectSuperblockFeatures(sb),
            },
            Devices = devs.Members.Select(m => new MemberDeviceDto
            {
                DevId = m.DevId,
                Uuid = BtrfsFormatting.FormatUuid(m.InitialSuperblock.DevItem.Uuid),
                TotalBytes = m.InitialSuperblock.DevItem.TotalBytes,
                BytesUsed = m.InitialSuperblock.DevItem.BytesUsed,
                Path = m.Path,
            }).ToList(),
            Chunks = fs.Chunks.Select(c => new ChunkDto
            {
                Logical = c.Logical,
                Length = c.Length,
                Type = BlockGroupKindString(c.Type),
                Profile = BtrfsOptions.ProfileName(c.Type).ToUpperInvariant(),
                Stripes = c.Stripes.Select(s => new ChunkStripeDto { DevId = s.DevId, Offset = s.Offset }).ToList(),
            }).ToList(),
            BlockGroups = fs.BlockGroups().Select(bg => new BlockGroupDto
            {
                Start = bg.Start,
                Length = bg.Length,
                Used = bg.Used,
                Kind = BlockGroupKindString(bg.Flags),
                Profile = BtrfsOptions.ProfileName(bg.Flags).ToUpperInvariant(),
            }).ToList(),
            Subvols = fs.ListSubvolumes().Select(sv => ToSubvolDto(sv, defId)).ToList(),
            DefaultSubvolId = defId,
            Quota = quotaDto,
            RawOutput = rawOutput,
        };

        return res.WriteJsonAsync(200, resp, BtrfsWebJsonContext.Default.VolumeInspectResponse);
    }

    // --- Subvolumes & Snapshots ---

    private Task HandleListSubvolsAsync(HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        using var devs = DeviceSet.Open(vol.Devices, readOnly: true);
        using var fs = BtrfsFileSystem.Open(devs);
        var (defId, defPath) = fs.GetDefaultSubvolume();
        var resp = new SubvolsResponse
        {
            DefaultSubvolId = defId,
            DefaultSubvolPath = defPath,
            Subvols = fs.ListSubvolumes().Select(sv => ToSubvolDto(sv, defId)).ToList(),
        };
        return res.WriteJsonAsync(200, resp, BtrfsWebJsonContext.Default.SubvolsResponse);
    }

    private Task HandleCreateSubvolAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        EnsureNotMountedForOfflineWrite(vol);
        var body = req.ReadJson(BtrfsWebJsonContext.Default.CreateSubvolRequest)
            ?? throw new HttpBadRequestException(400, "JSON body with 'path' is required");
        string engine = NormalizeEngine(body.Engine ?? req.GetQuery("engine"));
        var job = _store.StartJob("subvol-create", vol.Id, engine);
        try
        {
            SubvolDto dto;
            if (engine == "csharp")
            {
                using var devs = DeviceSet.Open(vol.Devices, readOnly: false);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                dto = ToSubvolDto(fs.CreateSubvolume(body.Path), fs.DefaultSubvolId);
            }
            else
            {
                string exe = RequireExternalEngine(engine);
                string cliOut = RunExternalEngine(exe, ["subvol", "create", DeviceSpec(vol), body.Path]);
                using var devs = DeviceSet.Open(vol.Devices, readOnly: true);
                using var fs = BtrfsFileSystem.Open(devs);
                string norm = body.Path.Trim('/');
                dto = fs.ListSubvolumes().Select(sv => ToSubvolDto(sv, fs.DefaultSubvolId)).FirstOrDefault(s => s.Path.Trim('/') == norm)
                      ?? new SubvolDto { Path = norm };
                _store.CompleteJob(job, $"Created subvolume {body.Path}", cliOut);
                return res.WriteJsonAsync(201, dto, BtrfsWebJsonContext.Default.SubvolDto);
            }
            _store.CompleteJob(job, $"Created subvolume {dto.Path} (id={dto.Id})");
            return res.WriteJsonAsync(201, dto, BtrfsWebJsonContext.Default.SubvolDto);
        }
        catch (Exception ex) { _store.FailJob(job, ex.Message); throw; }
    }

    private Task HandleDeleteSubvolAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        EnsureNotMountedForOfflineWrite(vol);
        var body = req.Body.Length > 0 ? req.ReadJson(BtrfsWebJsonContext.Default.PathRequest) : null;
        string path = body?.Path ?? req.GetQuery("path")
            ?? throw new HttpBadRequestException(400, "Missing 'path'");
        string engine = NormalizeEngine(body?.Engine ?? req.GetQuery("engine"));
        var job = _store.StartJob("subvol-delete", vol.Id, engine);
        try
        {
            string? output = null;
            if (engine == "csharp")
            {
                using var devs = DeviceSet.Open(vol.Devices, readOnly: false);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                fs.DeleteSubvolume(path);
            }
            else
            {
                output = RunExternalEngine(RequireExternalEngine(engine), ["subvol", "delete", DeviceSpec(vol), path]);
            }
            _store.CompleteJob(job, $"Deleted subvolume {path}", output);
            return res.WriteJsonAsync(200, new SimpleOkResponse { Message = $"Deleted subvolume {path}" }, BtrfsWebJsonContext.Default.SimpleOkResponse);
        }
        catch (Exception ex) { _store.FailJob(job, ex.Message); throw; }
    }

    private Task HandleCreateSnapshotAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        EnsureNotMountedForOfflineWrite(vol);
        var body = req.ReadJson(BtrfsWebJsonContext.Default.CreateSnapshotRequest)
            ?? throw new HttpBadRequestException(400, "JSON body with 'srcPath' and 'dstPath' is required");
        string engine = NormalizeEngine(body.Engine ?? req.GetQuery("engine"));
        var job = _store.StartJob("snapshot", vol.Id, engine);
        try
        {
            SubvolDto dto;
            string? cliOut = null;
            if (engine == "csharp")
            {
                using var devs = DeviceSet.Open(vol.Devices, readOnly: false);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                dto = ToSubvolDto(fs.CreateSnapshot(body.SrcPath, body.DstPath, body.ReadOnly), fs.DefaultSubvolId);
            }
            else
            {
                var cliArgs = new List<string> { "subvol", "snapshot" };
                if (body.ReadOnly) cliArgs.Add("-r");
                cliArgs.Add(DeviceSpec(vol));
                cliArgs.Add(body.SrcPath);
                cliArgs.Add(body.DstPath);
                cliOut = RunExternalEngine(RequireExternalEngine(engine), cliArgs);
                using var devs = DeviceSet.Open(vol.Devices, readOnly: true);
                using var fs = BtrfsFileSystem.Open(devs);
                string norm = body.DstPath.Trim('/');
                dto = fs.ListSubvolumes().Select(sv => ToSubvolDto(sv, fs.DefaultSubvolId)).FirstOrDefault(s => s.Path.Trim('/') == norm)
                      ?? new SubvolDto { Path = norm, ReadOnly = body.ReadOnly };
            }
            _store.CompleteJob(job, $"Created snapshot {body.DstPath} from {body.SrcPath}", cliOut);
            return res.WriteJsonAsync(201, dto, BtrfsWebJsonContext.Default.SubvolDto);
        }
        catch (Exception ex) { _store.FailJob(job, ex.Message); throw; }
    }

    private Task HandleSetSubvolRoAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        EnsureNotMountedForOfflineWrite(vol);
        var body = req.ReadJson(BtrfsWebJsonContext.Default.SetSubvolRoRequest)
            ?? throw new HttpBadRequestException(400, "JSON body with 'path' and 'readOnly' is required");
        string engine = NormalizeEngine(body.Engine ?? req.GetQuery("engine"));
        var job = _store.StartJob("subvol-set-ro", vol.Id, engine);
        try
        {
            string? cliOut = null;
            if (engine == "csharp")
            {
                using var devs = DeviceSet.Open(vol.Devices, readOnly: false);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                fs.SetSubvolumeReadOnly(body.Path, body.ReadOnly);
            }
            else
            {
                cliOut = RunExternalEngine(RequireExternalEngine(engine), ["subvol", "set-ro", DeviceSpec(vol), body.Path, body.ReadOnly ? "true" : "false"]);
            }
            _store.CompleteJob(job, $"Set subvolume {body.Path} ro={body.ReadOnly}", cliOut);
            return res.WriteJsonAsync(200, new SimpleOkResponse { Message = $"ro={body.ReadOnly}" }, BtrfsWebJsonContext.Default.SimpleOkResponse);
        }
        catch (Exception ex) { _store.FailJob(job, ex.Message); throw; }
    }

    private Task HandleSetDefaultSubvolAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        EnsureNotMountedForOfflineWrite(vol);
        var body = req.ReadJson(BtrfsWebJsonContext.Default.SetDefaultSubvolRequest)
            ?? throw new HttpBadRequestException(400, "JSON body is required");
        string target = body.Target ?? body.Subvol ?? body.Path ?? body.Id?.ToString(CultureInfo.InvariantCulture)
            ?? throw new HttpBadRequestException(400, "Provide 'target', 'subvol', 'path', or 'id'");
        string engine = NormalizeEngine(body.Engine ?? req.GetQuery("engine"));
        var job = _store.StartJob("subvol-set-default", vol.Id, engine);
        try
        {
            string? cliOut = null;
            if (engine == "csharp")
            {
                using var devs = DeviceSet.Open(vol.Devices, readOnly: false);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                fs.SetDefaultSubvolume(target);
            }
            else
            {
                cliOut = RunExternalEngine(RequireExternalEngine(engine), ["subvol", "set-default", DeviceSpec(vol), target]);
            }

            using var devsRo = DeviceSet.Open(vol.Devices, readOnly: true);
            using var fsRo = BtrfsFileSystem.Open(devsRo);
            var (defId, defPath) = fsRo.GetDefaultSubvolume();
            _store.CompleteJob(job, $"Default subvolume set to ID {defId}", cliOut);
            return res.WriteJsonAsync(200, new DefaultSubvolResponse { DefaultSubvolId = defId, DefaultSubvolPath = defPath }, BtrfsWebJsonContext.Default.DefaultSubvolResponse);
        }
        catch (Exception ex) { _store.FailJob(job, ex.Message); throw; }
    }

    // --- Probe Partitions (POST /api/v1/volumes/probe) ---

    private Task HandleProbeVolumeAsync(HttpRequestContext req, HttpResponseWriter res)
    {
        var body = req.ReadJson(BtrfsWebJsonContext.Default.ProbeVolumeRequest)
            ?? throw new HttpBadRequestException(400, "Missing JSON body", "INVALID_REQUEST");
        if (string.IsNullOrWhiteSpace(body.Path))
            throw new HttpBadRequestException(400, "Provide 'path' to probe partitions", "INVALID_REQUEST");

        string targetPath = body.Path.Trim();
        IBlockDevice rawDev;
        try
        {
            rawDev = BlockDeviceFactory.OpenRawUnpartitioned(targetPath, readOnly: true);
        }
        catch (Exception ex)
        {
            throw new HttpBadRequestException(400, $"Failed to open '{targetPath}': {ex.Message}", "PROBE_OPEN_FAILED");
        }

        PartitionProbeResult probe;
        using (rawDev)
        {
            try
            {
                probe = PartitionTable.Probe(rawDev);
            }
            catch (Exception ex)
            {
                throw new HttpBadRequestException(422, $"Failed to scan partition table on '{targetPath}': {ex.Message}", "PROBE_SCAN_FAILED");
            }
        }

        var resp = new ProbeVolumeResponse
        {
            Scheme = probe.Scheme,
            Partitions = probe.Partitions.Select(p => new ProbedPartitionDto
            {
                Index = p.Index,
                StartOffset = p.StartOffset,
                Length = p.Length,
                IsBtrfs = p.IsBtrfs,
                Name = p.Name,
                Label = p.Label,
                Fsid = p.Fsid,
            }).ToList(),
        };
        return res.WriteJsonAsync(200, resp, BtrfsWebJsonContext.Default.ProbeVolumeResponse);
    }

    // --- Maintenance Ops ---

    private Task HandleCheckAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        var body = req.Body.Length > 0 ? req.ReadJson(BtrfsWebJsonContext.Default.CheckRequest) : null;
        bool repair = body?.Repair ?? ParseBool(req.GetQuery("repair"));
        bool checkData = body?.Data ?? ParseBool(req.GetQuery("data"));
        if (repair)
            EnsureNotMountedForOfflineWrite(vol);

        string engine = NormalizeEngine(body?.Engine ?? req.GetQuery("engine"));
        if (engine != "csharp")
            _ = RequireExternalEngine(engine);

        var job = _store.StartJob(repair ? "check-repair" : "check", vol.Id, engine);
        var sw = Stopwatch.StartNew();
        try
        {
            CheckOpResponse resp;
            if (engine == "csharp")
            {
                using var devs = DeviceSet.Open(vol.Devices, readOnly: !repair);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                var rep = fs.Check(repair: repair, checkData: checkData);
                sw.Stop();
                var sbOut = new StringBuilder();
                foreach (var f in rep.Findings)
                    sbOut.AppendLine($"  [{(f.Repaired ? "REPAIRED" : "ERROR")}] [dim{f.Dimension}:{f.Category}] {f.Message}");
                sbOut.Append(
                    $"check: errors={rep.Errors} repaired={rep.Repaired} remaining={rep.Remaining} " +
                    $"superblocks={rep.SuperblocksChecked} chunks={rep.ChunksChecked} tree_blocks={rep.TreeBlocksChecked} " +
                    $"extents={rep.ExtentsChecked} subvols={rep.SubvolsChecked} data_sectors={rep.DataSectorsChecked}");
                resp = new CheckOpResponse
                {
                    Ok = rep.Remaining == 0,
                    Output = sbOut.ToString(),
                    DurationMs = sw.ElapsedMilliseconds,
                    Engine = "csharp",
                    Repair = repair,
                    Data = checkData,
                    Errors = rep.Errors,
                    Repaired = rep.Repaired,
                    Remaining = rep.Remaining,
                };
            }
            else
            {
                var cliArgs = new List<string> { "check" };
                if (repair) cliArgs.Add("-repair");
                if (checkData) cliArgs.Add("-data");
                cliArgs.Add(DeviceSpec(vol));
                bool ok = SystemDiscovery.TryRunCliQuick(RequireExternalEngine(engine), cliArgs, out string stdout, out string stderr, timeoutMs: 120_000);
                sw.Stop();
                resp = new CheckOpResponse
                {
                    Ok = ok,
                    Output = (stdout + "\n" + stderr).Trim(),
                    DurationMs = sw.ElapsedMilliseconds,
                    Engine = engine,
                    Repair = repair,
                    Data = checkData,
                    // Explicitly null (unavailable) rather than fabricated zeros for external CLI runs.
                    Errors = null,
                    Repaired = null,
                    Remaining = null,
                };
            }

            // api-check-result: never mark a failing check job as "ok"!
            if (resp.Ok)
                _store.CompleteJob(job, $"Check passed (errors={resp.Errors?.ToString() ?? "n/a"}, repaired={resp.Repaired?.ToString() ?? "n/a"}, remaining={resp.Remaining?.ToString() ?? "n/a"})", resp.Output);
            else
                _store.FailJob(job, $"Check reported errors (errors={resp.Errors?.ToString() ?? "n/a"}, remaining={resp.Remaining?.ToString() ?? "n/a"})", resp.Output);

            return res.WriteJsonAsync(200, resp, BtrfsWebJsonContext.Default.CheckOpResponse);
        }
        catch (Exception ex) { _store.FailJob(job, ex.Message); throw; }
    }

    private static string ResolveMountControlPipe(MountDto m)
    {
        if (!string.IsNullOrWhiteSpace(m.ControlPipe))
            return m.ControlPipe.Trim();
        if (!string.IsNullOrWhiteSpace(m.MountPoint))
            return WinFspLiveUpgrade.DefaultControlPipeName(m.MountPoint);
        return string.Empty;
    }

    private static HttpBadRequestException MapMaintPipeException(Exception ex)
    {
        if (ex is MaintenancePipeException mpe)
        {
            return mpe.Code switch
            {
                "BUSY" => new HttpBadRequestException(409, mpe.Message, "MAINTENANCE_BUSY"),
                "READ_ONLY" => new HttpBadRequestException(409, mpe.Message, "VOLUME_READ_ONLY"),
                "NOT_RUNNING" => new HttpBadRequestException(409, mpe.Message, "MAINTENANCE_NOT_RUNNING"),
                "INVALID" => new HttpBadRequestException(400, mpe.Message, "INVALID_REQUEST"),
                _ => new HttpBadRequestException(500, mpe.Message, "ONLINE_MAINTENANCE_FAILED"),
            };
        }
        return new HttpBadRequestException(502, ex.Message, "CONTROL_PIPE_UNAVAILABLE");
    }

    private MaintenanceStatus ExecuteOnlineMaintenance(
        VolumeRecord vol,
        MountDto activeMount,
        MaintenanceStartRequest startReq,
        bool asyncMode)
    {
        if (activeMount.Status == "stopping")
            throw new HttpBadRequestException(409, $"Volume '{vol.Name}' is currently unmounting (mountId={activeMount.Id}); wait for unmount to finish", "VOLUME_MOUNTED", mountId: activeMount.Id, canUnmount: false);

        bool isWriteOp = (startReq.Type == OnlineMaintenanceManager.TypeScrub && startReq.Repair) ||
                         startReq.Type is OnlineMaintenanceManager.TypeBalance or OnlineMaintenanceManager.TypeDiscard;
        if (isWriteOp && activeMount.ReadOnly)
            throw new HttpBadRequestException(409, $"Volume '{vol.Name}' is mounted read-only at {activeMount.MountPoint}; cannot run online {startReq.Type}", "VOLUME_READ_ONLY");

        string pipeName = ResolveMountControlPipe(activeMount);
        if (string.IsNullOrEmpty(pipeName))
            throw new HttpBadRequestException(502, $"Active mount '{activeMount.Id}' has no control pipe configured", "CONTROL_PIPE_UNAVAILABLE");

        try
        {
            return asyncMode
                ? WinFspMaintenancePipe.SendStart(pipeName, startReq, 10_000)
                : WinFspMaintenancePipe.RunViaPipe(pipeName, startReq, TimeSpan.FromMinutes(10));
        }
        catch (Exception ex)
        {
            throw MapMaintPipeException(ex);
        }
    }

    private Task HandleMaintenanceStatusAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        string? filterType = req.GetQuery("type");
        var activeMount = _mounts.FindActiveMountForVolume(vol.Id, vol.Devices);
        if (activeMount is null)
        {
            return res.WriteJsonAsync(200, new MaintenanceStatus
            {
                Type = string.IsNullOrWhiteSpace(filterType) ? null : filterType.Trim(),
                State = OnlineMaintenanceManager.StateIdle,
                Online = false,
            }, BtrfsWebJsonContext.Default.MaintenanceStatus);
        }

        string pipeName = ResolveMountControlPipe(activeMount);
        if (string.IsNullOrEmpty(pipeName))
        {
            return res.WriteJsonAsync(200, new MaintenanceStatus
            {
                Type = string.IsNullOrWhiteSpace(filterType) ? null : filterType.Trim(),
                State = OnlineMaintenanceManager.StateIdle,
                Online = true,
                ReadOnly = activeMount.ReadOnly,
            }, BtrfsWebJsonContext.Default.MaintenanceStatus);
        }

        try
        {
            var st = WinFspMaintenancePipe.SendStatus(pipeName, filterType, 3_000);
            return res.WriteJsonAsync(200, st, BtrfsWebJsonContext.Default.MaintenanceStatus);
        }
        catch (Exception ex)
        {
            return res.WriteJsonAsync(200, new MaintenanceStatus
            {
                Type = string.IsNullOrWhiteSpace(filterType) ? null : filterType.Trim(),
                State = OnlineMaintenanceManager.StateIdle,
                Online = true,
                ReadOnly = activeMount.ReadOnly,
                Error = ex.Message,
            }, BtrfsWebJsonContext.Default.MaintenanceStatus);
        }
    }

    private Task HandleMaintenanceCancelAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        var body = req.Body.Length > 0 ? req.ReadJson(BtrfsWebJsonContext.Default.MaintenanceCancelRequest) : null;
        var activeMount = _mounts.FindActiveMountForVolume(vol.Id, vol.Devices)
            ?? throw new HttpBadRequestException(409, $"Volume '{vol.Name}' is not currently mounted", "NOT_MOUNTED");

        string pipeName = ResolveMountControlPipe(activeMount);
        if (string.IsNullOrEmpty(pipeName))
            throw new HttpBadRequestException(502, $"Active mount '{activeMount.Id}' has no control pipe configured", "CONTROL_PIPE_UNAVAILABLE");

        try
        {
            var st = WinFspMaintenancePipe.SendCancel(pipeName, body?.Type, 5_000);
            return res.WriteJsonAsync(200, st, BtrfsWebJsonContext.Default.MaintenanceStatus);
        }
        catch (Exception ex)
        {
            throw MapMaintPipeException(ex);
        }
    }

    private Task HandleScrubAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        var body = req.Body.Length > 0 ? req.ReadJson(BtrfsWebJsonContext.Default.ScrubRequest) : null;
        bool repair = body?.Repair ?? ParseBool(req.GetQuery("repair"));
        bool asyncMode = body?.Async ?? false;

        if (_mounts.FindActiveMountForVolume(vol.Id, vol.Devices) is { } activeMount)
        {
            string onlineEngine = string.IsNullOrWhiteSpace(activeMount.Engine) ? "csharp" : activeMount.Engine;
            var onlineJob = _store.StartJob(repair ? "scrub-repair" : "scrub", vol.Id, onlineEngine);
            var onlineSw = Stopwatch.StartNew();
            try
            {
                var st = ExecuteOnlineMaintenance(vol, activeMount, new MaintenanceStartRequest
                {
                    Type = OnlineMaintenanceManager.TypeScrub,
                    Repair = repair,
                }, asyncMode);
                onlineSw.Stop();
                bool ok = asyncMode
                    ? true
                    : (st.State == OnlineMaintenanceManager.StateCompleted &&
                       (st.Scrub is null || (repair ? st.Scrub.Unrepairable == 0 : (st.Scrub.MetadataErrors + st.Scrub.DataErrors + st.Scrub.ParityErrors + st.Scrub.Unrepairable) == 0)));
                string outStr = !string.IsNullOrEmpty(st.Summary) ? st.Summary : WinBtrfsIoctl.FormatStatusLine(st);
                if (!string.IsNullOrEmpty(st.Error) && !outStr.Contains(st.Error, StringComparison.Ordinal))
                    outStr += "\nerror: " + st.Error;
                var onlineResp = new ScrubOpResponse
                {
                    Ok = ok,
                    Output = outStr,
                    DurationMs = onlineSw.ElapsedMilliseconds,
                    Engine = onlineEngine,
                    Repair = repair,
                    Online = true,
                    Maintenance = st,
                    TreeBlocksChecked = st.Scrub?.TreeBlocksChecked,
                    TreeReplicasChecked = st.Scrub?.TreeReplicasChecked,
                    DataExtentsChecked = st.Scrub?.DataExtentsChecked,
                    DataSectorsChecked = st.Scrub?.DataSectorsChecked,
                    MetadataErrors = st.Scrub?.MetadataErrors,
                    DataErrors = st.Scrub?.DataErrors,
                    RepairedCount = st.Scrub?.Repaired,
                    UnrepairableCount = st.Scrub?.Unrepairable,
                };
                if (ok) _store.CompleteJob(onlineJob, $"Online scrub {(asyncMode ? "started" : "completed")}", outStr);
                else _store.FailJob(onlineJob, $"Online scrub reported errors", outStr);
                return res.WriteJsonAsync(200, onlineResp, BtrfsWebJsonContext.Default.ScrubOpResponse);
            }
            catch (Exception ex) { _store.FailJob(onlineJob, ex.Message); throw; }
        }

        if (repair)
            EnsureNotMountedForOfflineWrite(vol);

        string engine = NormalizeEngine(body?.Engine ?? req.GetQuery("engine"));
        if (engine != "csharp")
            _ = RequireExternalEngine(engine);

        var job = _store.StartJob(repair ? "scrub-repair" : "scrub", vol.Id, engine);
        var sw = Stopwatch.StartNew();
        try
        {
            ScrubOpResponse resp;
            if (engine == "csharp")
            {
                using var devs = DeviceSet.Open(vol.Devices, readOnly: !repair);
                using var fs = BtrfsFileSystem.Open(devs);
                var rep = fs.Scrub(repair: repair);
                sw.Stop();
                bool ok = repair ? rep.UnrepairableCount == 0 : rep.TotalErrors == 0;
                string summary =
                    $"Scrub {(repair ? "(repair)" : "(readonly)")}: tree_blocks={rep.TreeBlocksChecked} tree_replicas={rep.TreeReplicasChecked} " +
                    $"data_extents={rep.DataExtentsChecked} data_sectors={rep.DataSectorsChecked} " +
                    $"meta_errors={rep.MetadataErrors} data_errors={rep.DataErrors} repaired={rep.RepairedCount} unrepairable={rep.UnrepairableCount}";
                resp = new ScrubOpResponse
                {
                    Ok = ok,
                    Output = summary,
                    DurationMs = sw.ElapsedMilliseconds,
                    Engine = "csharp",
                    Repair = repair,
                    TreeBlocksChecked = rep.TreeBlocksChecked,
                    TreeReplicasChecked = rep.TreeReplicasChecked,
                    DataExtentsChecked = rep.DataExtentsChecked,
                    DataSectorsChecked = rep.DataSectorsChecked,
                    MetadataErrors = rep.MetadataErrors,
                    DataErrors = rep.DataErrors,
                    RepairedCount = rep.RepairedCount,
                    UnrepairableCount = rep.UnrepairableCount,
                };
            }
            else
            {
                var cliArgs = new List<string> { "scrub" };
                if (repair) cliArgs.Add("-repair");
                cliArgs.Add(DeviceSpec(vol));
                bool ok = SystemDiscovery.TryRunCliQuick(RequireExternalEngine(engine), cliArgs, out string stdout, out string stderr, timeoutMs: 120_000);
                sw.Stop();
                resp = new ScrubOpResponse
                {
                    Ok = ok,
                    Output = (stdout + "\n" + stderr).Trim(),
                    DurationMs = sw.ElapsedMilliseconds,
                    Engine = engine,
                    Repair = repair,
                };
            }

            if (resp.Ok)
                _store.CompleteJob(job, $"Scrub passed (metaErr={resp.MetadataErrors?.ToString() ?? "n/a"}, dataErr={resp.DataErrors?.ToString() ?? "n/a"}, repaired={resp.RepairedCount?.ToString() ?? "n/a"})", resp.Output);
            else
                _store.FailJob(job, $"Scrub reported errors (metaErr={resp.MetadataErrors?.ToString() ?? "n/a"}, dataErr={resp.DataErrors?.ToString() ?? "n/a"})", resp.Output);

            return res.WriteJsonAsync(200, resp, BtrfsWebJsonContext.Default.ScrubOpResponse);
        }
        catch (Exception ex) { _store.FailJob(job, ex.Message); throw; }
    }

    private Task HandleBalanceAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        var body = req.Body.Length > 0 ? req.ReadJson(BtrfsWebJsonContext.Default.BalanceRequest) : new BalanceRequest();
        string? dConv = body?.DataConvert ?? body?.Dconvert;
        string? mConv = body?.MetadataConvert ?? body?.Mconvert;
        int? dUsageOpt = body?.DataUsage ?? body?.Dusage;
        int dUsage = dUsageOpt ?? 100;
        bool asyncMode = body?.Async ?? false;

        if (_mounts.FindActiveMountForVolume(vol.Id, vol.Devices) is { } activeMount)
        {
            string onlineEngine = string.IsNullOrWhiteSpace(activeMount.Engine) ? "csharp" : activeMount.Engine;
            var onlineJob = _store.StartJob("balance", vol.Id, onlineEngine);
            var onlineSw = Stopwatch.StartNew();
            try
            {
                var st = ExecuteOnlineMaintenance(vol, activeMount, new MaintenanceStartRequest
                {
                    Type = OnlineMaintenanceManager.TypeBalance,
                    Dconvert = dConv,
                    Mconvert = mConv,
                    Dusage = dUsageOpt,
                }, asyncMode);
                onlineSw.Stop();
                bool ok = asyncMode || st.State == OnlineMaintenanceManager.StateCompleted;
                string outStr = !string.IsNullOrEmpty(st.Summary) ? st.Summary : WinBtrfsIoctl.FormatStatusLine(st);
                if (!string.IsNullOrEmpty(st.Error) && !outStr.Contains(st.Error, StringComparison.Ordinal))
                    outStr += "\nerror: " + st.Error;
                var onlineResp = new BalanceOpResponse
                {
                    Ok = ok,
                    Output = outStr,
                    DurationMs = onlineSw.ElapsedMilliseconds,
                    Engine = onlineEngine,
                    Online = true,
                    Maintenance = st,
                    DataChunksRelocated = st.Balance?.DataChunksRelocated ?? 0,
                    DataExtentsRelocated = st.Balance?.ExtentsMoved ?? 0,
                    MetadataChunksRelocated = st.Balance?.MetaChunksRelocated ?? 0,
                    ChunksRemoved = st.Balance?.ChunksRemoved ?? 0,
                };
                if (ok) _store.CompleteJob(onlineJob, $"Online balance {(asyncMode ? "started" : "completed")}", outStr);
                else _store.FailJob(onlineJob, st.Error ?? "Online balance failed", outStr);
                return res.WriteJsonAsync(200, onlineResp, BtrfsWebJsonContext.Default.BalanceOpResponse);
            }
            catch (Exception ex) { _store.FailJob(onlineJob, ex.Message); throw; }
        }

        EnsureNotMountedForOfflineWrite(vol);
        string engine = NormalizeEngine(body?.Engine ?? req.GetQuery("engine"));

        var job = _store.StartJob("balance", vol.Id, engine);
        var sw = Stopwatch.StartNew();
        try
        {
            BalanceOpResponse resp;
            if (engine == "csharp")
            {
                using var devs = DeviceSet.Open(vol.Devices, readOnly: false);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                var rep = fs.Balance(new BalanceOptions
                {
                    DataConvertProfile = string.IsNullOrWhiteSpace(dConv) ? null : BtrfsOptions.ParseProfile(dConv),
                    MetadataConvertProfile = string.IsNullOrWhiteSpace(mConv) ? null : BtrfsOptions.ParseProfile(mConv),
                    DataUsageMaxPct = dUsage,
                });
                sw.Stop();
                string summary =
                    $"Balance OK: data_chunks={rep.DataChunksRelocated} data_extents={rep.DataExtentsRelocated} " +
                    $"meta_chunks={rep.MetadataChunksRelocated} meta_blocks={rep.MetadataBlocksRelocated} " +
                    $"sys_chunks={rep.SystemChunksRelocated} chunks_removed={rep.ChunksRemoved}";
                resp = new BalanceOpResponse
                {
                    Ok = true,
                    Output = summary,
                    DurationMs = sw.ElapsedMilliseconds,
                    Engine = "csharp",
                    DataChunksRelocated = rep.DataChunksRelocated,
                    DataExtentsRelocated = rep.DataExtentsRelocated,
                    MetadataChunksRelocated = rep.MetadataChunksRelocated,
                    MetadataBlocksRelocated = rep.MetadataBlocksRelocated,
                    SystemChunksRelocated = rep.SystemChunksRelocated,
                    ChunksRemoved = rep.ChunksRemoved,
                };
            }
            else
            {
                var cliArgs = new List<string> { "balance" };
                if (!string.IsNullOrWhiteSpace(dConv)) { cliArgs.Add("-dconvert"); cliArgs.Add(dConv); }
                if (!string.IsNullOrWhiteSpace(mConv)) { cliArgs.Add("-mconvert"); cliArgs.Add(mConv); }
                cliArgs.Add("-dusage");
                cliArgs.Add(dUsage.ToString(CultureInfo.InvariantCulture));
                cliArgs.Add(DeviceSpec(vol));
                string cliOut = RunExternalEngine(RequireExternalEngine(engine), cliArgs, timeoutMs: 180_000);
                sw.Stop();
                resp = new BalanceOpResponse { Ok = true, Output = cliOut, DurationMs = sw.ElapsedMilliseconds, Engine = engine };
            }
            _store.CompleteJob(job, $"Balance complete (chunksRemoved={resp.ChunksRemoved})", resp.Output);
            return res.WriteJsonAsync(200, resp, BtrfsWebJsonContext.Default.BalanceOpResponse);
        }
        catch (Exception ex) { _store.FailJob(job, ex.Message); throw; }
    }

    private Task HandleDiscardAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        var body = req.Body.Length > 0 ? req.ReadJson(BtrfsWebJsonContext.Default.DiscardRequest) : null;
        bool asyncMode = body?.Async ?? false;

        if (_mounts.FindActiveMountForVolume(vol.Id, vol.Devices) is { } activeMount)
        {
            string onlineEngine = string.IsNullOrWhiteSpace(activeMount.Engine) ? "csharp" : activeMount.Engine;
            var onlineJob = _store.StartJob("discard", vol.Id, onlineEngine);
            var onlineSw = Stopwatch.StartNew();
            try
            {
                var st = ExecuteOnlineMaintenance(vol, activeMount, new MaintenanceStartRequest
                {
                    Type = OnlineMaintenanceManager.TypeDiscard,
                }, asyncMode);
                onlineSw.Stop();
                bool ok = asyncMode || st.State == OnlineMaintenanceManager.StateCompleted;
                string outStr = !string.IsNullOrEmpty(st.Summary) ? st.Summary : WinBtrfsIoctl.FormatStatusLine(st);
                if (!string.IsNullOrEmpty(st.Error) && !outStr.Contains(st.Error, StringComparison.Ordinal))
                    outStr += "\nerror: " + st.Error;
                var onlineResp = new DiscardOpResponse
                {
                    Ok = ok,
                    Output = outStr,
                    DurationMs = onlineSw.ElapsedMilliseconds,
                    Engine = onlineEngine,
                    Online = true,
                    Maintenance = st,
                    RangesDiscarded = st.Discard?.RangesDiscarded ?? 0,
                    BytesDiscarded = st.Discard?.BytesDiscarded ?? 0,
                };
                if (ok) _store.CompleteJob(onlineJob, $"Online discard {(asyncMode ? "started" : "completed")}", outStr);
                else _store.FailJob(onlineJob, st.Error ?? "Online discard failed", outStr);
                return res.WriteJsonAsync(200, onlineResp, BtrfsWebJsonContext.Default.DiscardOpResponse);
            }
            catch (Exception ex) { _store.FailJob(onlineJob, ex.Message); throw; }
        }

        EnsureNotMountedForOfflineWrite(vol);
        string engine = NormalizeEngine(body?.Engine ?? req.GetQuery("engine"));
        var job = _store.StartJob("discard", vol.Id, engine);
        var sw = Stopwatch.StartNew();
        try
        {
            DiscardOpResponse resp;
            if (engine == "csharp")
            {
                using var devs = DeviceSet.Open(vol.Devices, readOnly: false);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                var rep = fs.DiscardFreeSpace();
                sw.Stop();
                string summary = $"Discard OK: ranges_discarded={rep.RangesDiscarded} bytes_discarded={rep.BytesDiscarded} ranges_skipped={rep.RangesSkipped}";
                resp = new DiscardOpResponse
                {
                    Ok = true,
                    Output = summary,
                    DurationMs = sw.ElapsedMilliseconds,
                    Engine = "csharp",
                    RangesDiscarded = rep.RangesDiscarded,
                    RangesSkipped = rep.RangesSkipped,
                    BytesDiscarded = rep.BytesDiscarded,
                };
            }
            else
            {
                string cliOut = RunExternalEngine(RequireExternalEngine(engine), ["discard", DeviceSpec(vol)], timeoutMs: 120_000);
                sw.Stop();
                resp = new DiscardOpResponse { Ok = true, Output = cliOut, DurationMs = sw.ElapsedMilliseconds, Engine = engine };
            }
            _store.CompleteJob(job, $"Discard complete ({resp.BytesDiscarded} bytes)", resp.Output);
            return res.WriteJsonAsync(200, resp, BtrfsWebJsonContext.Default.DiscardOpResponse);
        }
        catch (Exception ex) { _store.FailJob(job, ex.Message); throw; }
    }

    private Task HandleVerifyAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        var body = req.Body.Length > 0 ? req.ReadJson(BtrfsWebJsonContext.Default.VerifyRequest) : null;
        string engine = NormalizeEngine(body?.Engine ?? req.GetQuery("engine"));
        var job = _store.StartJob("verify", vol.Id, engine);
        var sw = Stopwatch.StartNew();
        try
        {
            VerifyOpResponse resp;
            if (engine == "csharp")
            {
                using var devs = DeviceSet.Open(vol.Devices, readOnly: true);
                using var fs = BtrfsFileSystem.Open(devs);
                var rep = fs.Verify();
                sw.Stop();
                string summary = $"OK: roots={rep.RootsChecked} tree_blocks={rep.TreeBlocksChecked} files={rep.FilesChecked} data_sectors={rep.DataSectorsChecked}";
                resp = new VerifyOpResponse
                {
                    Ok = true,
                    Output = summary,
                    DurationMs = sw.ElapsedMilliseconds,
                    Engine = "csharp",
                    RootsChecked = rep.RootsChecked,
                    TreeBlocksChecked = rep.TreeBlocksChecked,
                    FilesChecked = rep.FilesChecked,
                    DataSectorsChecked = rep.DataSectorsChecked,
                };
            }
            else
            {
                string cliOut = RunExternalEngine(RequireExternalEngine(engine), ["verify", DeviceSpec(vol)], timeoutMs: 120_000);
                sw.Stop();
                resp = new VerifyOpResponse { Ok = true, Output = cliOut, DurationMs = sw.ElapsedMilliseconds, Engine = engine };
            }
            _store.CompleteJob(job, $"Verify OK (treeBlocks={resp.TreeBlocksChecked}, files={resp.FilesChecked})", resp.Output);
            return res.WriteJsonAsync(200, resp, BtrfsWebJsonContext.Default.VerifyOpResponse);
        }
        catch (Exception ex) { _store.FailJob(job, ex.Message); throw; }
    }

    // --- Quotas ---

    private Task HandleGetQuotaAsync(HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        using var devs = DeviceSet.Open(vol.Devices, readOnly: true);
        using var fs = BtrfsFileSystem.Open(devs);
        return res.WriteJsonAsync(200, BuildQuotaDto(fs), BtrfsWebJsonContext.Default.QuotaResponse);
    }

    private Task HandleQuotaEnableAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        EnsureNotMountedForOfflineWrite(vol);
        var body = req.Body.Length > 0 ? req.ReadJson(BtrfsWebJsonContext.Default.QuotaEnableRequest) : new QuotaEnableRequest();
        bool simple = body?.Simple ?? true;
        string engine = NormalizeEngine(body?.Engine ?? req.GetQuery("engine"));
        var job = _store.StartJob("quota-enable", vol.Id, engine);
        try
        {
            string? cliOut = null;
            if (engine == "csharp")
            {
                using var devs = DeviceSet.Open(vol.Devices, readOnly: false);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                fs.EnableQuota(simple: simple);
                var q = BuildQuotaDto(fs);
                _store.CompleteJob(job, "Enabled simple quotas (squota)");
                return res.WriteJsonAsync(200, q, BtrfsWebJsonContext.Default.QuotaResponse);
            }
            cliOut = RunExternalEngine(RequireExternalEngine(engine), ["quota", "enable", "-simple", DeviceSpec(vol)]);
            using var devsRo = DeviceSet.Open(vol.Devices, readOnly: true);
            using var fsRo = BtrfsFileSystem.Open(devsRo);
            _store.CompleteJob(job, "Enabled simple quotas (squota)", cliOut);
            return res.WriteJsonAsync(200, BuildQuotaDto(fsRo), BtrfsWebJsonContext.Default.QuotaResponse);
        }
        catch (Exception ex) { _store.FailJob(job, ex.Message); throw; }
    }

    private Task HandleQuotaLimitAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        EnsureNotMountedForOfflineWrite(vol);
        var body = req.ReadJson(BtrfsWebJsonContext.Default.QuotaLimitRequest)
            ?? throw new HttpBadRequestException(400, "JSON body is required");
        string subvol = body.SubvolPath ?? body.Subvol ?? body.Path ?? "/";
        ulong maxRfer = body.MaxReferenced ?? body.MaxRefBytes ?? 0;
        ulong? maxExcl = body.MaxExclusive ?? body.MaxExclBytes;
        string engine = NormalizeEngine(body.Engine ?? req.GetQuery("engine"));

        var job = _store.StartJob("quota-limit", vol.Id, engine);
        try
        {
            string? cliOut = null;
            if (engine == "csharp")
            {
                using var devs = DeviceSet.Open(vol.Devices, readOnly: false);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                fs.SetQuotaLimit(subvol, maxRfer, maxExcl);
                var q = BuildQuotaDto(fs);
                _store.CompleteJob(job, $"Set quota limit on {subvol} (maxRfer={maxRfer})");
                return res.WriteJsonAsync(200, q, BtrfsWebJsonContext.Default.QuotaResponse);
            }
            var cliArgs = new List<string> { "quota", "limit", DeviceSpec(vol), subvol, maxRfer.ToString(CultureInfo.InvariantCulture) };
            if (maxExcl.HasValue) cliArgs.Add(maxExcl.Value.ToString(CultureInfo.InvariantCulture));
            cliOut = RunExternalEngine(RequireExternalEngine(engine), cliArgs);
            using var devsRo = DeviceSet.Open(vol.Devices, readOnly: true);
            using var fsRo = BtrfsFileSystem.Open(devsRo);
            _store.CompleteJob(job, $"Set quota limit on {subvol}", cliOut);
            return res.WriteJsonAsync(200, BuildQuotaDto(fsRo), BtrfsWebJsonContext.Default.QuotaResponse);
        }
        catch (Exception ex) { _store.FailJob(job, ex.Message); throw; }
    }

    // --- Files / Upload / Reflink / Xattr / Chattr / Verity ---

    /// <summary>
    /// Strictly resolves an explicit subvolume selector (numeric ID or subvolume path) for file operations
    /// (web-subvol-sink). Rejects invalid/unknown values with 400 INVALID_SUBVOL instead of silently falling back
    /// to DefaultSubvolId!
    /// </summary>
    private static ulong ResolveFileOpSubvolId(BtrfsFileSystem fs, string? subvolStr, ulong? subvolIdNum, out bool explicitNonDefault)
    {
        explicitNonDefault = false;
        if (subvolIdNum.HasValue && subvolIdNum.Value > 0)
        {
            ulong id = subvolIdNum.Value;
            try
            {
                var (resolvedId, _, _) = fs.ResolveSubvolumeMountPrefix(id.ToString(CultureInfo.InvariantCulture));
                explicitNonDefault = resolvedId != fs.DefaultSubvolId;
                return resolvedId;
            }
            catch (BtrfsException ex)
            {
                throw new HttpBadRequestException(400, $"Invalid subvolId '{id}': {ex.Message}", "INVALID_SUBVOL");
            }
        }

        if (!string.IsNullOrWhiteSpace(subvolStr))
        {
            string spec = subvolStr.Trim();
            try
            {
                var (resolvedId, _, _) = fs.ResolveSubvolumeMountPrefix(spec);
                explicitNonDefault = resolvedId != fs.DefaultSubvolId;
                return resolvedId;
            }
            catch (BtrfsException ex)
            {
                throw new HttpBadRequestException(400, $"Invalid subvol '{spec}': {ex.Message}", "INVALID_SUBVOL");
            }
        }

        return fs.DefaultSubvolId;
    }

    private static string? PickSubvolQuery(HttpRequestContext req, string? bodySubvol, ulong? bodySubvolId, out ulong? resolvedIdNum)
    {
        if (bodySubvolId.HasValue && bodySubvolId.Value > 0)
        {
            resolvedIdNum = bodySubvolId.Value;
            return null;
        }
        string? qId = req.GetQuery("subvolId");
        if (!string.IsNullOrWhiteSpace(qId))
        {
            if (ulong.TryParse(qId.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out ulong parsed) && parsed > 0)
            {
                resolvedIdNum = parsed;
                return null;
            }
            throw new HttpBadRequestException(400, $"Invalid numeric subvolId '{qId}'", "INVALID_SUBVOL");
        }
        resolvedIdNum = null;
        return !string.IsNullOrWhiteSpace(bodySubvol) ? bodySubvol : req.GetQuery("subvol");
    }

    private Task HandleListFilesAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        string dirPath = req.GetQuery("path") ?? "/";
        if (string.IsNullOrWhiteSpace(dirPath)) dirPath = "/";
        string? svRaw = PickSubvolQuery(req, null, null, out ulong? svIdNum);

        using var devs = DeviceSet.Open(vol.Devices, readOnly: true);
        using var fs = BtrfsFileSystem.Open(devs);
        ulong svId = ResolveFileOpSubvolId(fs, svRaw, svIdNum, out _);
        var entries = fs.ReadDirInSubvol(svId, dirPath);
        entries.Sort((a, b) => string.CompareOrdinal(a.Name, b.Name));

        string normDir = dirPath.TrimEnd('/');
        var dtoList = new List<FileEntryDto>(entries.Count);
        foreach (var e in entries)
        {
            string childPath = (normDir.Length == 0 ? "" : normDir) + "/" + e.Name;
            try
            {
                var fi = fs.StatInSubvol(svId, childPath);
                string? target = fi.IsSymlink ? fs.ReadLinkInSubvol(svId, childPath) : null;
                bool noCow = (fi.Flags & BtrfsConstants.InodeNoDataCow) != 0;
                bool noComp = (fi.Flags & BtrfsConstants.InodeNoCompress) != 0;
                bool verity = (fi.Flags & BtrfsConstants.InodeRoVerity) != 0;
                var flagParts = new List<string>(3);
                if (noCow) flagParts.Add("C");
                if (noComp) flagParts.Add("m");
                if (verity) flagParts.Add("V");
                string entryType = e.IsSubvol ? "subvol" : (fi.IsDir ? "dir" : (fi.IsSymlink ? "symlink" : "file"));
                dtoList.Add(new FileEntryDto
                {
                    Name = e.Name,
                    Path = childPath,
                    Type = entryType,
                    Size = fi.Size,
                    Mode = Convert.ToString(fi.Mode & 0x0FFF, 8).PadLeft(4, '0'),
                    Mtime = fi.MTime.ToUniversalTime().ToString("O"),
                    Ino = fi.Ino,
                    Nlink = fi.NLink,
                    IsSubvol = e.IsSubvol,
                    Flags = string.Join(',', flagParts),
                    Verity = verity,
                    NoCow = noCow,
                    NoCompress = noComp,
                    Target = target,
                });
            }
            catch
            {
                dtoList.Add(new FileEntryDto
                {
                    Name = e.Name,
                    Path = childPath,
                    Type = e.IsSubvol ? "subvol" : (e.FileType == BtrfsConstants.FtDir ? "dir" : (e.FileType == BtrfsConstants.FtSymlink ? "symlink" : "file")),
                    Ino = e.Ino,
                    IsSubvol = e.IsSubvol,
                });
            }
        }

        return res.WriteJsonAsync(200, new FileListResponse
        {
            Path = string.IsNullOrEmpty(normDir) ? "/" : normDir,
            SubvolId = svId,
            Entries = dtoList,
        }, BtrfsWebJsonContext.Default.FileListResponse);
    }

    private Task HandleGetFileContentAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        string filePath = req.GetQuery("path") ?? throw new HttpBadRequestException(400, "Query parameter 'path' is required");
        string? svRaw = PickSubvolQuery(req, null, null, out ulong? svIdNum);

        using var devs = DeviceSet.Open(vol.Devices, readOnly: true);
        using var fs = BtrfsFileSystem.Open(devs);
        ulong svId = ResolveFileOpSubvolId(fs, svRaw, svIdNum, out _);
        byte[] data = fs.ReadFileInSubvol(svId, filePath);

        string fileName = Path.GetFileName(filePath.TrimEnd('/'));
        if (string.IsNullOrEmpty(fileName)) fileName = "file.bin";
        var extra = new Dictionary<string, string>
        {
            ["Content-Disposition"] = $"attachment; filename=\"{fileName.Replace("\"", "_")}\"",
        };
        return res.WriteBytesAsync(200, "application/octet-stream", data, extra);
    }

    private Task HandleMkdirAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        EnsureNotMountedForOfflineWrite(vol);
        var body = req.ReadJson(BtrfsWebJsonContext.Default.PathRequest)
            ?? throw new HttpBadRequestException(400, "JSON body with 'path' is required");
        string engine = NormalizeEngine(body.Engine ?? req.GetQuery("engine"));
        string? svRaw = PickSubvolQuery(req, body.Subvol, body.SubvolId, out ulong? svIdNum);

        if (engine == "csharp")
        {
            using var devs = DeviceSet.Open(vol.Devices, readOnly: false);
            using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
            ulong svId = ResolveFileOpSubvolId(fs, svRaw, svIdNum, out _);
            fs.MkdirInSubvol(svId, body.Path, 0x1ED);
        }
        else
        {
            EnsureExternalSupportsSubvol(vol, engine, svRaw, svIdNum);
            RunExternalEngine(RequireExternalEngine(engine), ["mkdir", DeviceSpec(vol), body.Path]);
        }
        return res.WriteJsonAsync(201, new SimpleOkResponse { Message = $"Created directory {body.Path}" }, BtrfsWebJsonContext.Default.SimpleOkResponse);
    }

    private Task HandleUploadFileAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        EnsureNotMountedForOfflineWrite(vol);

        string? targetPath = req.GetQuery("path");
        string? compStr = req.GetQuery("compress");
        bool noCow = ParseBool(req.GetQuery("nocow"));
        string? engineReq = req.GetQuery("engine");
        string? svRaw = PickSubvolQuery(req, null, null, out ulong? svIdNum);
        byte[] fileBytes;

        string? ct = req.GetHeader("Content-Type");
        if (LightweightHttpServer.IsMultipartContentType(ct))
        {
            // http-multipart-delimiters: NEVER fall back to writing raw multipart bytes when parsing fails!
            if (!LightweightHttpServer.TryParseMultipart(ct, req.Body, out var fields, out byte[]? mpFile, out string? mpName))
                throw new HttpBadRequestException(400, "Malformed or truncated multipart/form-data upload payload", "INVALID_MULTIPART");
            if (mpFile is null)
                throw new HttpBadRequestException(400, "Multipart upload is missing required 'file' part", "INVALID_MULTIPART");

            fileBytes = mpFile;
            if (string.IsNullOrWhiteSpace(targetPath) && fields.TryGetValue("path", out string? fp))
                targetPath = fp;
            if (string.IsNullOrWhiteSpace(targetPath) && !string.IsNullOrWhiteSpace(mpName))
                targetPath = "/" + mpName.TrimStart('/');
            if (string.IsNullOrWhiteSpace(compStr) && fields.TryGetValue("compress", out string? fc))
                compStr = fc;
            if (!noCow && fields.TryGetValue("nocow", out string? fn))
                noCow = ParseBool(fn);
            if (string.IsNullOrWhiteSpace(engineReq) && fields.TryGetValue("engine", out string? fe))
                engineReq = fe;
            if (!svIdNum.HasValue && fields.TryGetValue("subvolId", out string? fsId) && !string.IsNullOrWhiteSpace(fsId))
            {
                if (!ulong.TryParse(fsId.Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out ulong pId) || pId == 0)
                    throw new HttpBadRequestException(400, $"Invalid numeric subvolId '{fsId}'", "INVALID_SUBVOL");
                svIdNum = pId;
            }
            if (string.IsNullOrWhiteSpace(svRaw) && fields.TryGetValue("subvol", out string? fsv))
                svRaw = fsv;
        }
        else
        {
            fileBytes = req.Body;
        }

        if (string.IsNullOrWhiteSpace(targetPath))
            throw new HttpBadRequestException(400, "Provide target 'path' via query or multipart field");

        byte compAlgo = BtrfsOptions.ParseCompression(compStr);
        string compName = BtrfsOptions.CompressionName(compAlgo);
        string engine = NormalizeEngine(engineReq);

        var job = _store.StartJob("upload", vol.Id, engine);
        try
        {
            if (engine == "csharp")
            {
                using var devs = DeviceSet.Open(vol.Devices, readOnly: false);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true, Compression = compAlgo });
                ulong svId = ResolveFileOpSubvolId(fs, svRaw, svIdNum, out _);
                fs.WriteFileInSubvol(svId, targetPath, fileBytes, 0x1A4, compression: compAlgo, noCow: noCow);
            }
            else
            {
                EnsureExternalSupportsSubvol(vol, engine, svRaw, svIdNum);
                string tmpFile = Path.Combine(Path.GetTempPath(), $"btrfs-upload-{Guid.NewGuid():N}.bin");
                try
                {
                    File.WriteAllBytes(tmpFile, fileBytes);
                    var cliArgs = new List<string> { "write" };
                    if (compAlgo != BtrfsConstants.CompressNone) { cliArgs.Add("-compress"); cliArgs.Add(compName); }
                    if (noCow) cliArgs.Add("-nocow");
                    cliArgs.Add(DeviceSpec(vol));
                    cliArgs.Add(targetPath);
                    cliArgs.Add(tmpFile);
                    RunExternalEngine(RequireExternalEngine(engine), cliArgs);
                }
                finally
                {
                    try { if (File.Exists(tmpFile)) File.Delete(tmpFile); } catch { }
                }
            }
            _store.CompleteJob(job, $"Uploaded {fileBytes.Length} bytes to {targetPath}");
            return res.WriteJsonAsync(200, new UploadFileResponse
            {
                Path = targetPath,
                BytesWritten = fileBytes.Length,
                Compress = compName,
                NoCow = noCow,
            }, BtrfsWebJsonContext.Default.UploadFileResponse);
        }
        catch (Exception ex) { _store.FailJob(job, ex.Message); throw; }
    }

    private Task HandleDeleteFileAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        EnsureNotMountedForOfflineWrite(vol);
        var body = req.Body.Length > 0 ? req.ReadJson(BtrfsWebJsonContext.Default.PathRequest) : null;
        string path = body?.Path ?? req.GetQuery("path")
            ?? throw new HttpBadRequestException(400, "Missing 'path'");
        string engine = NormalizeEngine(body?.Engine ?? req.GetQuery("engine"));
        string? svRaw = PickSubvolQuery(req, body?.Subvol, body?.SubvolId, out ulong? svIdNum);

        if (engine == "csharp")
        {
            using var devs = DeviceSet.Open(vol.Devices, readOnly: false);
            using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
            ulong svId = ResolveFileOpSubvolId(fs, svRaw, svIdNum, out _);
            fs.RemoveInSubvol(svId, path);
        }
        else
        {
            EnsureExternalSupportsSubvol(vol, engine, svRaw, svIdNum);
            RunExternalEngine(RequireExternalEngine(engine), ["rm", DeviceSpec(vol), path]);
        }
        return res.WriteJsonAsync(200, new SimpleOkResponse { Message = $"Removed {path}" }, BtrfsWebJsonContext.Default.SimpleOkResponse);
    }

    private Task HandleReflinkAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        EnsureNotMountedForOfflineWrite(vol);
        var body = req.ReadJson(BtrfsWebJsonContext.Default.ReflinkRequest)
            ?? throw new HttpBadRequestException(400, "JSON body with 'srcPath' and 'dstPath' is required");
        string engine = NormalizeEngine(body.Engine ?? req.GetQuery("engine"));
        string? svRaw = PickSubvolQuery(req, body.Subvol, body.SubvolId, out ulong? svIdNum);

        ulong? srcOff = body.SrcOff ?? body.SrcOffset;
        ulong? dstOff = body.DstOff ?? body.DstOffset;
        bool hasRange = srcOff.HasValue || dstOff.HasValue || body.Length.HasValue;
        if (engine == "csharp")
        {
            using var devs = DeviceSet.Open(vol.Devices, readOnly: false);
            using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
            ulong svId = ResolveFileOpSubvolId(fs, svRaw, svIdNum, out _);
            if (hasRange)
                fs.CloneRangeInSubvol(svId, body.SrcPath, body.DstPath, srcOff ?? 0, dstOff ?? 0, body.Length ?? 0);
            else
                fs.CloneRangeInSubvol(svId, body.SrcPath, body.DstPath, 0, 0, 0, createDstIfMissing: true);
        }
        else
        {
            EnsureExternalSupportsSubvol(vol, engine, svRaw, svIdNum);
            var cliArgs = new List<string> { "reflink", DeviceSpec(vol), body.SrcPath, body.DstPath };
            if (hasRange)
            {
                cliArgs.Add((srcOff ?? 0).ToString(CultureInfo.InvariantCulture));
                cliArgs.Add((dstOff ?? 0).ToString(CultureInfo.InvariantCulture));
                cliArgs.Add((body.Length ?? 0).ToString(CultureInfo.InvariantCulture));
            }
            RunExternalEngine(RequireExternalEngine(engine), cliArgs);
        }
        return res.WriteJsonAsync(200, new SimpleOkResponse { Message = $"Cloned {body.SrcPath} -> {body.DstPath}" }, BtrfsWebJsonContext.Default.SimpleOkResponse);
    }

    private Task HandleGetXattrsAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        string path = req.GetQuery("path") ?? throw new HttpBadRequestException(400, "Query parameter 'path' is required");
        string? svRaw = PickSubvolQuery(req, null, null, out ulong? svIdNum);

        using var devs = DeviceSet.Open(vol.Devices, readOnly: true);
        using var fs = BtrfsFileSystem.Open(devs);
        ulong svId = ResolveFileOpSubvolId(fs, svRaw, svIdNum, out _);
        var names = fs.ListXattrsInSubvol(svId, path);
        var entries = new List<XattrEntryDto>(names.Count);
        foreach (string n in names)
        {
            byte[] val = fs.GetXattrInSubvol(svId, path, n);
            entries.Add(new XattrEntryDto
            {
                Name = n,
                Value = Encoding.UTF8.GetString(val),
                ValueBase64 = Convert.ToBase64String(val),
                Length = val.Length,
            });
        }
        return res.WriteJsonAsync(200, new XattrsResponse { Path = path, Xattrs = entries }, BtrfsWebJsonContext.Default.XattrsResponse);
    }

    private Task HandleSetXattrAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        EnsureNotMountedForOfflineWrite(vol);
        var body = req.ReadJson(BtrfsWebJsonContext.Default.SetXattrRequest)
            ?? throw new HttpBadRequestException(400, "JSON body with 'path' and 'name' is required");
        byte[] valBytes = !string.IsNullOrEmpty(body.ValueBase64)
            ? Convert.FromBase64String(body.ValueBase64)
            : Encoding.UTF8.GetBytes(body.Value ?? string.Empty);
        string engine = NormalizeEngine(body.Engine ?? req.GetQuery("engine"));
        string? svRaw = PickSubvolQuery(req, body.Subvol, body.SubvolId, out ulong? svIdNum);

        if (engine == "csharp")
        {
            using var devs = DeviceSet.Open(vol.Devices, readOnly: false);
            using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
            ulong svId = ResolveFileOpSubvolId(fs, svRaw, svIdNum, out _);
            fs.SetXattrInSubvol(svId, body.Path, body.Name, valBytes);
        }
        else
        {
            EnsureExternalSupportsSubvol(vol, engine, svRaw, svIdNum);
            RunExternalEngine(RequireExternalEngine(engine), ["xattr", "set", DeviceSpec(vol), body.Path, body.Name, Encoding.UTF8.GetString(valBytes)]);
        }
        return res.WriteJsonAsync(200, new SimpleOkResponse { Message = $"Set xattr {body.Name}" }, BtrfsWebJsonContext.Default.SimpleOkResponse);
    }

    private Task HandleDeleteXattrAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        EnsureNotMountedForOfflineWrite(vol);
        var body = req.Body.Length > 0 ? req.ReadJson(BtrfsWebJsonContext.Default.DeleteXattrRequest) : null;
        string path = body?.Path ?? req.GetQuery("path") ?? throw new HttpBadRequestException(400, "Missing 'path'");
        string name = body?.Name ?? req.GetQuery("name") ?? throw new HttpBadRequestException(400, "Missing 'name'");
        string engine = NormalizeEngine(body?.Engine ?? req.GetQuery("engine"));
        string? svRaw = PickSubvolQuery(req, body?.Subvol, body?.SubvolId, out ulong? svIdNum);

        if (engine == "csharp")
        {
            using var devs = DeviceSet.Open(vol.Devices, readOnly: false);
            using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
            ulong svId = ResolveFileOpSubvolId(fs, svRaw, svIdNum, out _);
            fs.RemoveXattrInSubvol(svId, path, name);
        }
        else
        {
            EnsureExternalSupportsSubvol(vol, engine, svRaw, svIdNum);
            RunExternalEngine(RequireExternalEngine(engine), ["xattr", "rm", DeviceSpec(vol), path, name]);
        }
        return res.WriteJsonAsync(200, new SimpleOkResponse { Message = $"Removed xattr {name}" }, BtrfsWebJsonContext.Default.SimpleOkResponse);
    }

    private Task HandleChattrAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        EnsureNotMountedForOfflineWrite(vol);
        var body = req.ReadJson(BtrfsWebJsonContext.Default.ChattrRequest)
            ?? throw new HttpBadRequestException(400, "JSON body with 'path' and 'flag' is required");
        string spec = body.Flag ?? body.Spec ?? body.Mode ?? body.Flags
            ?? throw new HttpBadRequestException(400, "Missing chattr 'flag' (+C|-C|+m|-m)");
        string engine = NormalizeEngine(body.Engine ?? req.GetQuery("engine"));
        string? svRaw = PickSubvolQuery(req, body.Subvol, body.SubvolId, out ulong? svIdNum);

        if (engine == "csharp")
        {
            using var devs = DeviceSet.Open(vol.Devices, readOnly: false);
            using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
            ulong svId = ResolveFileOpSubvolId(fs, svRaw, svIdNum, out _);
            fs.ApplyChattrSpecInSubvol(svId, body.Path, spec);
        }
        else
        {
            EnsureExternalSupportsSubvol(vol, engine, svRaw, svIdNum);
            RunExternalEngine(RequireExternalEngine(engine), ["chattr", DeviceSpec(vol), body.Path, spec]);
        }
        return res.WriteJsonAsync(200, new SimpleOkResponse { Message = $"Applied chattr {spec} on {body.Path}" }, BtrfsWebJsonContext.Default.SimpleOkResponse);
    }

    private Task HandleVerityEnableAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        EnsureNotMountedForOfflineWrite(vol);
        var body = req.ReadJson(BtrfsWebJsonContext.Default.PathRequest)
            ?? throw new HttpBadRequestException(400, "JSON body with 'path' is required");
        string engine = NormalizeEngine(body.Engine ?? req.GetQuery("engine"));
        string? svRaw = PickSubvolQuery(req, body.Subvol, body.SubvolId, out ulong? svIdNum);
        var job = _store.StartJob("verity-enable", vol.Id, engine);
        try
        {
            string digest;
            if (engine == "csharp")
            {
                using var devs = DeviceSet.Open(vol.Devices, readOnly: false);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                ulong svId = ResolveFileOpSubvolId(fs, svRaw, svIdNum, out _);
                digest = fs.EnableVerityInSubvol(svId, body.Path);
            }
            else
            {
                EnsureExternalSupportsSubvol(vol, engine, svRaw, svIdNum);
                digest = RunExternalEngine(RequireExternalEngine(engine), ["verity", "enable", DeviceSpec(vol), body.Path]).Trim();
            }
            _store.CompleteJob(job, $"Enabled fs-verity on {body.Path}: {digest}");
            return res.WriteJsonAsync(200, new VerityResponse { Path = body.Path, Digest = digest }, BtrfsWebJsonContext.Default.VerityResponse);
        }
        catch (Exception ex) { _store.FailJob(job, ex.Message); throw; }
    }

    private Task HandleVerityMeasureAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        string path = req.GetQuery("path") ?? throw new HttpBadRequestException(400, "Query parameter 'path' is required");
        string engine = NormalizeEngine(req.GetQuery("engine"));
        string? svRaw = PickSubvolQuery(req, null, null, out ulong? svIdNum);
        string digest;
        if (engine == "csharp")
        {
            using var devs = DeviceSet.Open(vol.Devices, readOnly: true);
            using var fs = BtrfsFileSystem.Open(devs);
            ulong svId = ResolveFileOpSubvolId(fs, svRaw, svIdNum, out _);
            digest = fs.MeasureVerityInSubvol(svId, path);
        }
        else
        {
            EnsureExternalSupportsSubvol(vol, engine, svRaw, svIdNum);
            digest = RunExternalEngine(RequireExternalEngine(engine), ["verity", "measure", DeviceSpec(vol), path]).Trim();
        }
        return res.WriteJsonAsync(200, new VerityResponse { Path = path, Digest = digest }, BtrfsWebJsonContext.Default.VerityResponse);
    }

    private static void EnsureExternalSupportsSubvol(VolumeRecord vol, string engine, string? svRaw, ulong? svIdNum)
    {
        if (string.IsNullOrWhiteSpace(svRaw) && (!svIdNum.HasValue || svIdNum.Value == 0))
            return;
        using var devs = DeviceSet.Open(vol.Devices, readOnly: true);
        using var fs = BtrfsFileSystem.Open(devs);
        _ = ResolveFileOpSubvolId(fs, svRaw, svIdNum, out bool nonDefault);
        if (nonDefault)
        {
            throw new HttpBadRequestException(
                400,
                $"External engine '{engine}' CLI does not support non-default subvolume targeting for this operation; use engine='csharp'.",
                "UNSUPPORTED_SUBVOL_OP");
        }
    }

    // --- Send / Receive ---

    private Task HandleSendAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        var body = req.ReadJson(BtrfsWebJsonContext.Default.SendRequest)
            ?? throw new HttpBadRequestException(400, "JSON body with 'subvolPath' is required");
        string subvolPath = body.SubvolPath ?? body.Path
            ?? throw new HttpBadRequestException(400, "Provide 'subvolPath' or 'path'");
        string? parentPath = body.ParentPath ?? body.Parent;
        int proto = body.Compressed ? Math.Max(2, body.Proto <= 0 ? 2 : body.Proto) : (body.Proto <= 0 ? 1 : body.Proto);
        string engine = NormalizeEngine(body.Engine ?? req.GetQuery("engine"));

        var job = _store.StartJob("send", vol.Id, engine);
        try
        {
            byte[] streamBytes;
            string sendSummary;
            if (engine == "csharp")
            {
                using var devs = DeviceSet.Open(vol.Devices, readOnly: true);
                using var fs = BtrfsFileSystem.Open(devs);
                using var ms = new MemoryStream();
                var rep = fs.Send(subvolPath, ms, new SendOptions
                {
                    ParentSubvolPath = parentPath,
                    ProtocolVersion = proto,
                    CompressedData = body.Compressed,
                });
                streamBytes = ms.ToArray();
                sendSummary = $"Send OK: proto={proto} commands={rep.CommandsWritten} bytes={streamBytes.Length} encoded_writes={rep.EncodedWrites} clones={rep.ClonesEmitted}";
                _store.CompleteJob(job, sendSummary);
            }
            else
            {
                string? finalOut = !string.IsNullOrWhiteSpace(body.OutFile) ? Path.GetFullPath(body.OutFile) : null;
                if (finalOut is not null)
                    EnsureSendOutFileDoesNotAliasVolume(vol, finalOut);
                string tmpOut = finalOut is not null
                    ? finalOut + ".send.tmp." + Guid.NewGuid().ToString("N")[..8]
                    : Path.Combine(Path.GetTempPath(), $"btrfs-send-{Guid.NewGuid():N}.stream");
                string? outDir = Path.GetDirectoryName(tmpOut);
                if (!string.IsNullOrEmpty(outDir)) Directory.CreateDirectory(outDir);
                try
                {
                    var cliArgs = new List<string> { "send", "-proto", proto.ToString(CultureInfo.InvariantCulture) };
                    if (!string.IsNullOrWhiteSpace(parentPath)) { cliArgs.Add("-p"); cliArgs.Add(parentPath); }
                    if (body.Compressed) cliArgs.Add("-compressed");
                    cliArgs.Add(DeviceSpec(vol));
                    cliArgs.Add(subvolPath);
                    cliArgs.Add(tmpOut);
                    sendSummary = RunExternalEngine(RequireExternalEngine(engine), cliArgs, timeoutMs: 180_000);
                    if (finalOut is not null)
                    {
                        File.Move(tmpOut, finalOut, overwrite: true);
                        long sz = new FileInfo(finalOut).Length;
                        _store.CompleteJob(job, $"Sent {subvolPath} to {finalOut} ({sz} bytes via {engine})", sendSummary);
                        return res.WriteJsonAsync(200, new SendFileResponse
                        {
                            Ok = true,
                            OutFile = finalOut,
                            SizeBytes = sz,
                            Output = sendSummary,
                        }, BtrfsWebJsonContext.Default.SendFileResponse);
                    }
                    streamBytes = File.ReadAllBytes(tmpOut);
                    _store.CompleteJob(job, $"Sent {subvolPath} ({streamBytes.Length} bytes via {engine})", sendSummary);
                }
                finally
                {
                    try { if (File.Exists(tmpOut)) File.Delete(tmpOut); } catch { }
                }
            }

            if (!string.IsNullOrWhiteSpace(body.OutFile))
            {
                string fullOut = Path.GetFullPath(body.OutFile);
                EnsureSendOutFileDoesNotAliasVolume(vol, fullOut);
                string? outDir = Path.GetDirectoryName(fullOut);
                if (!string.IsNullOrEmpty(outDir)) Directory.CreateDirectory(outDir);
                string tmpOut = fullOut + ".send.tmp." + Guid.NewGuid().ToString("N")[..8];
                try
                {
                    File.WriteAllBytes(tmpOut, streamBytes);
                    File.Move(tmpOut, fullOut, overwrite: true);
                }
                finally
                {
                    try { if (File.Exists(tmpOut)) File.Delete(tmpOut); } catch { }
                }
                return res.WriteJsonAsync(200, new SendFileResponse
                {
                    Ok = true,
                    OutFile = fullOut,
                    SizeBytes = streamBytes.Length,
                    Output = sendSummary,
                }, BtrfsWebJsonContext.Default.SendFileResponse);
            }

            string dlName = subvolPath.Trim('/').Replace('/', '_') + ".btrfs-stream";
            var extra = new Dictionary<string, string>
            {
                ["Content-Disposition"] = $"attachment; filename=\"{dlName}\"",
            };
            return res.WriteBytesAsync(200, "application/octet-stream", streamBytes, extra);
        }
        catch (Exception ex) { _store.FailJob(job, ex.Message); throw; }
    }

    private Task HandleReceiveAsync(HttpRequestContext req, HttpResponseWriter res, string volId)
    {
        var vol = RequireVolume(volId);
        EnsureNotMountedForOfflineWrite(vol);

        string targetDir = req.GetQuery("targetDir") ?? req.GetQuery("path") ?? "/";
        string? engineReq = req.GetQuery("engine");
        string? inFilePath = null;
        byte[] streamBytes;

        string? ct = req.GetHeader("Content-Type");
        if (!string.IsNullOrEmpty(ct) && ct.Contains("application/json", StringComparison.OrdinalIgnoreCase))
        {
            var body = req.ReadJson(BtrfsWebJsonContext.Default.ReceiveRequest)
                ?? throw new HttpBadRequestException(400, "JSON body with 'inFile' is required");
            if (!string.IsNullOrWhiteSpace(body.TargetDir)) targetDir = body.TargetDir;
            if (!string.IsNullOrWhiteSpace(body.Engine)) engineReq = body.Engine;
            if (string.IsNullOrWhiteSpace(body.InFile))
                throw new HttpBadRequestException(400, "Provide 'inFile' in JSON receive request");
            inFilePath = Path.GetFullPath(body.InFile);
            if (!File.Exists(inFilePath))
                throw new HttpBadRequestException(404, $"Stream file '{inFilePath}' not found", "FILE_NOT_FOUND");
            streamBytes = File.ReadAllBytes(inFilePath);
        }
        else if (LightweightHttpServer.IsMultipartContentType(ct))
        {
            if (!LightweightHttpServer.TryParseMultipart(ct, req.Body, out var fields, out byte[]? mpFile, out _))
                throw new HttpBadRequestException(400, "Malformed or truncated multipart/form-data receive stream", "INVALID_MULTIPART");
            streamBytes = mpFile ?? throw new HttpBadRequestException(400, "Multipart request missing stream 'file'", "INVALID_MULTIPART");
            if (fields.TryGetValue("targetDir", out string? td) && !string.IsNullOrWhiteSpace(td)) targetDir = td;
            else if (fields.TryGetValue("path", out string? p) && !string.IsNullOrWhiteSpace(p)) targetDir = p;
            if (string.IsNullOrWhiteSpace(engineReq) && fields.TryGetValue("engine", out string? e)) engineReq = e;
        }
        else
        {
            streamBytes = req.Body;
        }

        if (streamBytes.Length == 0)
            throw new HttpBadRequestException(400, "Empty btrfs-stream payload");

        string engine = NormalizeEngine(engineReq);
        var job = _store.StartJob("receive", vol.Id, engine);
        try
        {
            ReceiveOpResponse resp;
            if (engine == "csharp")
            {
                using var devs = DeviceSet.Open(vol.Devices, readOnly: false);
                using var fs = BtrfsFileSystem.Open(devs, new BtrfsOptions { SyncMode = true });
                using var ms = new MemoryStream(streamBytes, writable: false);
                var rep = fs.Receive(targetDir, ms);
                string summary = $"Receive OK: subvol={rep.SubvolPath} (id={rep.SubvolId}) commands={rep.CommandsProcessed} encoded_writes={rep.EncodedWritesApplied} clones={rep.ClonesApplied}";
                resp = new ReceiveOpResponse
                {
                    Ok = true,
                    Engine = "csharp",
                    SubvolId = rep.SubvolId,
                    SubvolPath = rep.SubvolPath,
                    CommandsProcessed = rep.CommandsProcessed,
                    EncodedWritesApplied = rep.EncodedWritesApplied,
                    ClonesApplied = rep.ClonesApplied,
                    Output = summary,
                };
            }
            else
            {
                string tmpIn = inFilePath ?? Path.Combine(Path.GetTempPath(), $"btrfs-recv-{Guid.NewGuid():N}.stream");
                try
                {
                    if (inFilePath is null) File.WriteAllBytes(tmpIn, streamBytes);
                    string cliOut = RunExternalEngine(RequireExternalEngine(engine), ["receive", DeviceSpec(vol), targetDir, tmpIn], timeoutMs: 180_000);
                    resp = new ReceiveOpResponse { Ok = true, Engine = engine, SubvolPath = targetDir, Output = cliOut };
                }
                finally
                {
                    if (inFilePath is null)
                    {
                        try { if (File.Exists(tmpIn)) File.Delete(tmpIn); } catch { }
                    }
                }
            }
            _store.CompleteJob(job, $"Received stream into {resp.SubvolPath}", resp.Output);
            return res.WriteJsonAsync(200, resp, BtrfsWebJsonContext.Default.ReceiveOpResponse);
        }
        catch (Exception ex) { _store.FailJob(job, ex.Message); throw; }
    }

    // --- Helpers ---

    private VolumeRecord RequireVolume(string volId) =>
        _store.GetVolume(volId) ?? throw new HttpBadRequestException(404, $"Volume '{volId}' not found", "VOLUME_NOT_FOUND");

    private void EnsureNotMountedForOfflineWrite(VolumeRecord vol)
    {
        var active = _mounts.FindActiveMountForVolume(vol.Id, vol.Devices);
        if (active is not null)
        {
            throw new HttpBadRequestException(
                409,
                $"Volume '{vol.Name}' is currently mounted at {active.MountPoint} (mountId={active.Id}). Unmount it before performing offline writes.",
                "VOLUME_MOUNTED",
                mountId: active.Id,
                canUnmount: active.Status is "mounted" or "starting");
        }
    }

    private static void EnsureSendOutFileDoesNotAliasVolume(VolumeRecord vol, string fullOutPath)
    {
        string normOut = StateAndJobStore.NormalizeDevicePath(fullOutPath);
        foreach (string dev in vol.Devices)
        {
            if (string.Equals(StateAndJobStore.NormalizeDevicePath(dev), normOut, StringComparison.OrdinalIgnoreCase))
                throw new HttpBadRequestException(400, $"Refusing to write send stream over source volume device '{fullOutPath}'", "INVALID_REQUEST");
        }
    }

    /// <summary>
    /// Authoritative physical disk/partition protection (api-destructive-guard):
    /// 1) Always checks the live OS system disk number directly via Win32 <c>IOCTL_STORAGE_GET_DEVICE_NUMBER</c>
    ///    (&lt; 0.1 ms, zero PowerShell dependency) and unconditionally rejects any target resolving to it with
    ///    <c>403 SYSTEM_DISK_PROTECTED</c>;
    /// 2) Requires an authoritative full disk inventory (NEVER trusts partial fallback results) and FAILS CLOSED
    ///    with <c>403 SYSTEM_DISK_UNVERIFIED</c> when disk inventory or target identity cannot be verified;
    /// 3) Unconditionally rejects any system/boot disk or partition regardless of <c>-force</c>.
    /// </summary>
    private void ValidatePhysicalTargetsNotSystemOrBoot(IReadOnlyList<string> targetDevices)
    {
        bool hasOsSysDisk = false;
        int osSysDiskNum = -1;
        List<PhysicalDiskDto> disks;

        if (_opts.DiskEnumeratorOverride is not null)
        {
            try
            {
                disks = _opts.DiskEnumeratorOverride();
            }
            catch (Exception ex)
            {
                throw new HttpBadRequestException(
                    403,
                    $"Refusing physical disk write because system/boot disk inventory failed (fail-closed): {ex.Message}",
                    "SYSTEM_DISK_UNVERIFIED");
            }
        }
        else
        {
            // Step 1: Fast native OS system disk guard (independent of PowerShell/CIM availability).
            if (_opts.SystemDiskNumberOverride is { } sysOv)
            {
                int? val = sysOv();
                hasOsSysDisk = val.HasValue && val.Value >= 0;
                osSysDiskNum = hasOsSysDisk ? val!.Value : -1;
            }
            else
            {
                hasOsSysDisk = SystemDiscovery.TryGetSystemDiskNumber(out osSysDiskNum);
            }
            if (hasOsSysDisk)
            {
                foreach (string rawTarget in targetDevices)
                {
                    string td = rawTarget.Trim();
                    if (TryResolvePhysicalDiskNumber(td, [], out int directNum) && directNum == osSysDiskNum)
                    {
                        throw new HttpBadRequestException(
                            403,
                            $"Refusing to format system/boot disk or partition '{td}' (PhysicalDrive{osSysDiskNum}; -force cannot override system disk protection).",
                            "SYSTEM_DISK_PROTECTED");
                    }
                }
            }

            // Step 2: Authoritative full disk inventory (strict fail-closed; never accept incomplete fallback list).
            bool authOk;
            if (_opts.AuthoritativeDiskProbeOverride is { } authOv)
            {
                var res = authOv();
                disks = res.Disks ?? [];
                authOk = res.Ok && disks.Count > 0;
            }
            else
            {
                authOk = SystemDiscovery.TryEnumerateDisksAuthoritative(out disks);
            }
            if (!authOk)
            {
                throw new HttpBadRequestException(
                    403,
                    "Refusing physical disk write because authoritative system/boot disk inventory is unavailable (fail-closed).",
                    "SYSTEM_DISK_UNVERIFIED");
            }
        }

        if (disks is null || disks.Count == 0)
        {
            throw new HttpBadRequestException(
                403,
                "Refusing physical disk write because no host disks could be verified (fail-closed).",
                "SYSTEM_DISK_UNVERIFIED");
        }

        foreach (string rawTarget in targetDevices)
        {
            string td = rawTarget.Trim();
            if (!TryResolvePhysicalDiskNumber(td, disks, out int diskNum))
            {
                throw new HttpBadRequestException(
                    403,
                    $"Refusing to format unverified raw device/partition '{td}' (unable to resolve parent physical disk identity; fail-closed).",
                    "SYSTEM_DISK_UNVERIFIED");
            }

            if (hasOsSysDisk && diskNum == osSysDiskNum)
            {
                throw new HttpBadRequestException(
                    403,
                    $"Refusing to format system/boot disk or partition '{td}' (PhysicalDrive{diskNum}; -force cannot override system disk protection).",
                    "SYSTEM_DISK_PROTECTED");
            }

            var disk = disks.FirstOrDefault(d => d.Number == diskNum);
            if (disk is null)
            {
                throw new HttpBadRequestException(
                    403,
                    $"Refusing to format raw device '{td}' (PhysicalDrive{diskNum} not present in verified disk inventory; fail-closed).",
                    "SYSTEM_DISK_UNVERIFIED");
            }

            if (disk.IsSystem || disk.IsBoot || disk.Partitions.Any(p => p.IsSystem || p.IsBoot))
            {
                throw new HttpBadRequestException(
                    403,
                    $"Refusing to format system/boot disk or partition '{td}' (PhysicalDrive{disk.Number}; -force cannot override system disk protection).",
                    "SYSTEM_DISK_PROTECTED");
            }
        }
    }

    private static bool TryResolvePhysicalDiskNumber(string rawPath, List<PhysicalDiskDto> disks, out int diskNumber)
    {
        diskNumber = -1;
        if (string.IsNullOrWhiteSpace(rawPath))
            return false;

        string p = rawPath.Trim().Replace('/', '\\');

        // 1. Direct disk/partition match against enumerated disks & partitions.
        foreach (var d in disks)
        {
            if (string.Equals(d.DevicePath, p, StringComparison.OrdinalIgnoreCase))
            {
                diskNumber = d.Number;
                return true;
            }
            foreach (var part in d.Partitions)
            {
                if (!string.IsNullOrEmpty(part.DevicePath) && string.Equals(part.DevicePath, p, StringComparison.OrdinalIgnoreCase))
                {
                    diskNumber = d.Number;
                    return true;
                }
                if (!string.IsNullOrEmpty(part.DriveLetter))
                {
                    string dl = part.DriveLetter.TrimEnd(':', '\\');
                    if (dl.Length == 1 &&
                        (p.Equals($@"\\.\{dl}:", StringComparison.OrdinalIgnoreCase) ||
                         p.Equals($@"\\?\{dl}:", StringComparison.OrdinalIgnoreCase) ||
                         p.Equals($"{dl}:", StringComparison.OrdinalIgnoreCase) ||
                         p.Equals($"{dl}:\\", StringComparison.OrdinalIgnoreCase)))
                    {
                        diskNumber = d.Number;
                        return true;
                    }
                }
            }
        }

        // 2. Parse canonical \\.\PhysicalDriveN / \\?\PhysicalDriveN / \\.\HarddiskNPartitionM / \Device\HarddiskN\...
        string stripped = p;
        if (stripped.StartsWith(@"\\.\", StringComparison.Ordinal) || stripped.StartsWith(@"\\?\", StringComparison.Ordinal))
            stripped = stripped[4..];
        if (stripped.StartsWith("GLOBALROOT\\Device\\", StringComparison.OrdinalIgnoreCase))
            stripped = stripped["GLOBALROOT\\Device\\".Length..];
        else if (stripped.StartsWith(@"\Device\", StringComparison.OrdinalIgnoreCase))
            stripped = stripped[@"\Device\".Length..];

        if (stripped.StartsWith("PhysicalDrive", StringComparison.OrdinalIgnoreCase) &&
            int.TryParse(stripped["PhysicalDrive".Length..], NumberStyles.None, CultureInfo.InvariantCulture, out int pdNum))
        {
            diskNumber = pdNum;
            return true;
        }
        if (stripped.StartsWith("Harddisk", StringComparison.OrdinalIgnoreCase))
        {
            int idx = "Harddisk".Length;
            int end = idx;
            while (end < stripped.Length && char.IsAsciiDigit(stripped[end])) end++;
            if (end > idx && int.TryParse(stripped[idx..end], NumberStyles.None, CultureInfo.InvariantCulture, out int hdNum))
            {
                diskNumber = hdNum;
                return true;
            }
        }

        // 3. Authoritative Win32 IOCTL_STORAGE_GET_DEVICE_NUMBER query (handles \\?\Volume{GUID}, mounted drive letters, symlinks).
        return SystemDiscovery.TryQueryPhysicalDiskNumber(p, out diskNumber);
    }

    private string RequireExternalEngine(string engine)
    {
        string? exe = _discovery.FindEngineExecutable(engine);
        if (string.IsNullOrEmpty(exe) || !File.Exists(exe))
            throw new HttpBadRequestException(400, $"Engine '{engine}' executable is not available", "ENGINE_UNAVAILABLE");
        return exe;
    }

    private static string NormalizeEngine(string? engine)
    {
        if (string.IsNullOrWhiteSpace(engine))
            return "csharp";
        string norm = engine.Trim().ToLowerInvariant();
        if (norm is not ("csharp" or "go" or "zig"))
            throw new HttpBadRequestException(400, $"Unknown engine '{engine}' (expected csharp|go|zig)", "INVALID_ENGINE");
        return norm;
    }

    private static string DeviceSpec(VolumeRecord vol) => string.Join(',', vol.Devices);

    private static string NormalizeVolumeKind(string kind) => kind.Trim().ToLowerInvariant() switch
    {
        "raw" or "physical" => "physical",
        "multidev" or "raid" => "raid",
        "vhdx" => "vhdx",
        _ => "image",
    };

    private static string InferVolumeKind(List<string> paths)
    {
        if (paths.Count > 1) return "raid";
        if (paths.Count == 1)
        {
            if (BlockDeviceFactory.IsRawDevicePath(paths[0])) return "physical";
            if (VhdxBlockDevice.IsVhdxPath(paths[0])) return "vhdx";
        }
        return "image";
    }

    private static string BlockGroupKindString(ulong flags)
    {
        var parts = new List<string>(2);
        if ((flags & BtrfsConstants.BlockGroupData) != 0) parts.Add("DATA");
        if ((flags & BtrfsConstants.BlockGroupSystem) != 0) parts.Add("SYSTEM");
        if ((flags & BtrfsConstants.BlockGroupMetadata) != 0) parts.Add("METADATA");
        return parts.Count > 0 ? string.Join('|', parts) : "UNKNOWN";
    }

    private static List<string> CollectSuperblockFeatures(Superblock sb)
    {
        var feats = new List<string>();
        if ((sb.CompatRoFlags & BtrfsConstants.CompatRoFreeSpaceTree) != 0) feats.Add("free-space-tree");
        if ((sb.CompatRoFlags & BtrfsConstants.CompatRoBlockGroupTree) != 0) feats.Add("block-group-tree");
        if ((sb.CompatRoFlags & BtrfsConstants.CompatRoVerity) != 0) feats.Add("verity");
        if ((sb.IncompatFlags & BtrfsConstants.IncompatNoHoles) != 0) feats.Add("no-holes");
        if ((sb.IncompatFlags & BtrfsConstants.IncompatSkinnyMetadata) != 0) feats.Add("skinny-metadata");
        if ((sb.IncompatFlags & BtrfsConstants.IncompatMixedGroups) != 0) feats.Add("mixed-bg");
        if ((sb.IncompatFlags & BtrfsConstants.IncompatSimpleQuota) != 0) feats.Add("squota");
        if ((sb.IncompatFlags & BtrfsConstants.IncompatRaidStripeTree) != 0) feats.Add("raid-stripe-tree");
        if ((sb.IncompatFlags & BtrfsConstants.IncompatRaid1C34) != 0) feats.Add("raid1c34");
        if ((sb.IncompatFlags & BtrfsConstants.IncompatExtendedIref) != 0) feats.Add("extended-iref");
        if ((sb.IncompatFlags & BtrfsConstants.IncompatCompressZstd) != 0) feats.Add("compress-zstd");
        if ((sb.IncompatFlags & BtrfsConstants.IncompatCompressLzo) != 0) feats.Add("compress-lzo");
        return feats;
    }

    private static bool ParseBool(string? v) =>
        !string.IsNullOrWhiteSpace(v) &&
        (v.Equals("true", StringComparison.OrdinalIgnoreCase) || v == "1" || v.Equals("yes", StringComparison.OrdinalIgnoreCase));

    private static SubvolDto ToSubvolDto(SubvolInfo sv, ulong defaultSubvolId) => new()
    {
        Id = sv.Id,
        ParentId = sv.ParentId,
        Path = sv.Path,
        Generation = sv.Generation,
        ReadOnly = sv.ReadOnly,
        Uuid = BtrfsFormatting.FormatUuid(sv.Uuid),
        IsDefault = sv.Id == defaultSubvolId,
    };

    private static QuotaResponse BuildQuotaDto(BtrfsFileSystem fs)
    {
        var (st, groups) = fs.ShowQuotas();
        if (st is null)
            return new QuotaResponse { Enabled = false, Mode = "disabled", Groups = [] };

        return new QuotaResponse
        {
            Enabled = true,
            Mode = (st.Flags & BtrfsConstants.QgroupStatusFlagSimpleMode) != 0 ? "simple" : "qgroup",
            Groups = groups.Select(g => new QgroupDto
            {
                Qgroupid = $"0/{g.SubvolId}",
                SubvolId = g.SubvolId,
                Path = g.Path,
                Referenced = g.Referenced,
                Exclusive = g.Exclusive,
                MaxReferenced = g.MaxReferenced,
                MaxExclusive = g.MaxExclusive,
            }).ToList(),
        };
    }

    private static string RunExternalEngine(string exePath, IReadOnlyList<string> args, int timeoutMs = 60_000)
    {
        var psi = new ProcessStartInfo
        {
            FileName = exePath,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        foreach (string a in args)
            psi.ArgumentList.Add(a);

        using var proc = Process.Start(psi)
            ?? throw new InvalidOperationException($"Failed to launch '{exePath}'");
        var outTask = proc.StandardOutput.ReadToEndAsync();
        var errTask = proc.StandardError.ReadToEndAsync();
        if (!proc.WaitForExit(timeoutMs))
        {
            try { proc.Kill(entireProcessTree: true); } catch { }
            throw new TimeoutException($"Engine command timed out after {timeoutMs}ms: {exePath} {string.Join(' ', args)}");
        }
        string stdout = outTask.GetAwaiter().GetResult().Trim();
        string stderr = errTask.GetAwaiter().GetResult().Trim();
        if (proc.ExitCode != 0)
        {
            string msg = !string.IsNullOrEmpty(stderr) ? stderr : stdout;
            throw new InvalidOperationException($"Engine '{Path.GetFileName(exePath)}' failed (exit={proc.ExitCode}): {msg}");
        }
        return stdout;
    }
}
