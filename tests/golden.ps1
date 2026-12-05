param(
    [Parameter(Mandatory=$true)]
    [ValidateSet("generate", "generate-bench", "verify")]
    [string]$Action,

    [string]$ImagePath,
    [string]$ManifestPath,
    [switch]$RwProbe,
    [string]$Distro = "Ubuntu-24.04"
)

$ErrorActionPreference = "Stop"

function Convert-ToWslPath([string]$WinPath) {
    $abs = [System.IO.Path]::GetFullPath($WinPath)
    if ($abs -match '^([A-Za-z]):\\(.*)$') {
        $drive = $Matches[1].ToLower()
        $rest = $Matches[2].Replace('\', '/')
        return "/mnt/$drive/$rest"
    }
    throw "Unsupported Windows path: $abs"
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$wslScriptDir = Convert-ToWslPath $scriptDir

if ($Action -eq "generate") {
    $outDir = "$wslScriptDir/fixtures"
    wsl -d $Distro -u root -- bash "$wslScriptDir/generate_golden.sh" "$outDir"
    exit $LASTEXITCODE
}

if ($Action -eq "generate-bench") {
    $outDir = "$wslScriptDir/fixtures"
    wsl -d $Distro -u root -- bash "$wslScriptDir/generate_bench_fixtures.sh" "$outDir"
    exit $LASTEXITCODE
}

if ($Action -eq "verify") {
    if (-not $ImagePath) {
        throw "-ImagePath is required for verify"
    }
    $wslImg = Convert-ToWslPath $ImagePath
    $argsList = @("$wslScriptDir/verify_image.sh", $wslImg)
    if ($ManifestPath) {
        $argsList += @("--manifest", (Convert-ToWslPath $ManifestPath))
    }
    if ($RwProbe) {
        $argsList += "--rw-probe"
    }
    wsl -d $Distro -u root -- bash @argsList
    exit $LASTEXITCODE
}
