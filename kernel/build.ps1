param(
    [string]$OutDir = "",
    [string]$WdkVer = "10.0.22621.0",
    [string]$SignToolVer = "10.0.26100.0",
    [string]$CertSubject = "CN=BtrfsKmTestCert",
    [switch]$SkipSign
)

$ErrorActionPreference = "Stop"

$kernelDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = Split-Path -Parent $kernelDir
if (-not $OutDir) {
    $OutDir = Join-Path $repoRoot "tmp\kernel-spike\build"
}
New-Item -ItemType Directory -Force $OutDir | Out-Null

$wdkRoot = "C:\Program Files (x86)\Windows Kits\10"
$kmInc = Join-Path $wdkRoot "Include\$WdkVer\km"
$sharedInc = Join-Path $wdkRoot "Include\$WdkVer\shared"
$umInc = Join-Path $wdkRoot "Include\$WdkVer\um"
$kmLib = Join-Path $wdkRoot "Lib\$WdkVer\km\x64"
$signtool = Join-Path $wdkRoot "bin\$SignToolVer\x64\signtool.exe"
if (-not (Test-Path $signtool)) {
    $signtool = Join-Path $wdkRoot "bin\$WdkVer\x64\signtool.exe"
}

$vcvars = "C:\Program Files\Microsoft Visual Studio\2022\Enterprise\VC\Auxiliary\Build\vcvars64.bat"
if (-not (Test-Path $vcvars)) {
    $vcvars = (Get-ChildItem "C:\Program Files\Microsoft Visual Studio\2022\*\VC\Auxiliary\Build\vcvars64.bat" -ErrorAction SilentlyContinue | Select-Object -First 1).FullName
}
if (-not $vcvars -or -not (Test-Path $vcvars)) {
    throw "vcvars64.bat not found."
}

foreach ($p in @($kmInc, $sharedInc, $kmLib)) {
    if (-not (Test-Path $p)) {
        throw "WDK path missing: $p"
    }
}

$sysPath = Join-Path $OutDir "btrfskm.sys"
$pdbPath = Join-Path $OutDir "btrfskm.pdb"
$benchExe = Join-Path $OutDir "btrfs_bench.exe"

Write-Host "=== [1/3] Compiling kernel driver btrfskm.sys (x64 /kernel /DRIVER) ==="
$cFiles = @(
    (Join-Path $kernelDir "crc32c.c"),
    (Join-Path $kernelDir "btrfs_engine.c"),
    (Join-Path $kernelDir "fcb.c"),
    (Join-Path $kernelDir "driver.c"),
    (Join-Path $kernelDir "dispatch.c")
)
$cArgs = ($cFiles | ForEach-Object { "`"$_`"" }) -join " "
$objFiles = @("crc32c.obj", "btrfs_engine.obj", "fcb.obj", "driver.obj", "dispatch.obj") | ForEach-Object { "`"$(Join-Path $OutDir $_)`"" }
$objArgs = $objFiles -join " "

$clCmd = @(
    "call `"$vcvars`" >nul",
    "cl /nologo /c /kernel /W4 /WX /O2 /Oi /Gy /GS /sdl- /Zi /Zp8 /D_AMD64_ /DAMD64 /D_WIN64 /DNTDDI_VERSION=0x0A00000C /D_WIN32_WINNT=0x0A00 /DPOOL_ZERO_DOWN_LEVEL_SUPPORT=1 /I`"$kmInc`" /I`"$sharedInc`" /I`"$kernelDir`" /Fo`"$OutDir\\`" /Fd`"$OutDir\\btrfskm_vc.pdb`" $cArgs",
    "link /nologo /DRIVER /SUBSYSTEM:NATIVE,10.00 /MACHINE:X64 /ENTRY:GsDriverEntry /OPT:REF /OPT:ICF /INTEGRITYCHECK /MERGE:_TEXT=.text /DEBUG /PDB:`"$pdbPath`" /OUT:`"$sysPath`" $objArgs `"$kmLib\ntoskrnl.lib`" `"$kmLib\hal.lib`" `"$kmLib\wdmsec.lib`" `"$kmLib\BufferOverflowFastFailK.lib`""
) -join " && "

& $env:ComSpec /c $clCmd
if ($LASTEXITCODE -ne 0) {
    throw "Driver build failed with exit code $LASTEXITCODE"
}

Write-Host "=== [2/3] Compiling Win32 benchmark & verification tool btrfs_bench.exe ==="
$benchSrc = Join-Path $kernelDir "bench_tool.c"
$benchCmd = @(
    "call `"$vcvars`" >nul",
    "cl /nologo /W4 /O2 /DUNICODE /D_UNICODE /I`"$kernelDir`" /Fe:`"$benchExe`" /Fo`"$OutDir\\`" `"$benchSrc`" bcrypt.lib advapi32.lib"
) -join " && "

& $env:ComSpec /c $benchCmd
if ($LASTEXITCODE -ne 0) {
    throw "Benchmark tool build failed with exit code $LASTEXITCODE"
}

if (-not $SkipSign) {
    Write-Host "=== [3/3] Signing btrfskm.sys with self-signed test certificate ==="
    $cerPath = Join-Path $OutDir "btrfskm_test.cer"
    $cert = Get-ChildItem Cert:\CurrentUser\My | Where-Object { $_.Subject -eq $CertSubject -and $_.HasPrivateKey } | Sort-Object NotAfter -Descending | Select-Object -First 1
    if (-not $cert) {
        $cert = New-SelfSignedCertificate `
            -Type CodeSigningCert `
            -Subject $CertSubject `
            -CertStoreLocation "Cert:\CurrentUser\My" `
            -KeyAlgorithm RSA `
            -KeyLength 2048 `
            -HashAlgorithm SHA256 `
            -NotAfter (Get-Date).AddYears(2)
    }
    Export-Certificate -Cert $cert -FilePath $cerPath -Force | Out-Null
    & $signtool sign /v /s My /sha1 $cert.Thumbprint /fd SHA256 $sysPath
    if ($LASTEXITCODE -ne 0) {
        throw "signtool failed with exit code $LASTEXITCODE"
    }
    Write-Host "Signed $sysPath with thumbprint $($cert.Thumbprint)"
    Write-Host "Public cert exported to $cerPath"
}

Get-Item $sysPath, $benchExe | Select-Object Name, Length, LastWriteTime | Format-Table -AutoSize
