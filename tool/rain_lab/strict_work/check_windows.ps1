param([string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).Path
if ([Environment]::OSVersion.Platform -ne 'Win32NT') { throw 'Run this check on Windows' }
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $root '.dart_tool/strict_work/windows' }
$null = New-Item -ItemType Directory -Force -Path $OutputDirectory
$output = (Resolve-Path $OutputDirectory).Path
@{ platform = 'windows'; componentChecks = 'incomplete'; p1aAccepted = $false } |
    ConvertTo-Json | Set-Content (Join-Path $output 'result.json')
foreach ($command in @('dart', 'go', 'cargo', 'rustc', 'git', 'python3')) {
    $null = Get-Command $command -ErrorAction Stop
}
$previousLocation = Get-Location
$previousCgo = $env:CGO_ENABLED
$previousGoos = $env:GOOS
$previousGoarch = $env:GOARCH
$previousCoreHash = $env:CORE_SHA256

function Invoke-Check([string]$Name, [string]$Executable, [string[]]$Arguments) {
    $log = Join-Path $output "$Name.log"
    Write-Host "Running $Name"
    $null = Get-Command $Executable -ErrorAction Stop
    $previousAction = $ErrorActionPreference
    $code = 1
    try {
        $ErrorActionPreference = 'Continue'
        & $Executable @Arguments *> $log
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousAction
    }
    if ($code -ne 0) { throw "$Name failed; see $log" }
}

try {
    $env:CGO_ENABLED = '0'
    $env:GOOS = 'windows'
    $env:GOARCH = (& go env GOHOSTARCH).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'Cannot determine the native Go architecture' }
    Set-Location $root
    & git rev-parse HEAD | Out-File (Join-Path $output 'source.txt')
    & git status --short | Out-File -Append (Join-Path $output 'source.txt')
    & git -C rain-core rev-parse HEAD | Out-File -Append (Join-Path $output 'source.txt')
    & git -C rain-core status --short | Out-File -Append (Join-Path $output 'source.txt')
    Get-ChildItem 'rain-core/patches/rainclash/0040-terminal-egress.patch', 'rain-core/patches/rainclash/0081-outbound-config.patch' |
        Get-FileHash -Algorithm SHA256 | Format-List |
        Out-File -Append (Join-Path $output 'source.txt')
    Invoke-Check 'engine' 'dart' @('tool/mihomo.dart', 'apply')
    Invoke-Check 'source-start' 'python3' @('tool/rain_lab/strict_work/fingerprint.py', (Join-Path $output 'sources.json'))
    Set-Location (Join-Path $root 'core')
    Invoke-Check 'core' 'go' @('test', '-tags=with_gvisor', './workpolicy', './sitelock', './extensions', './telegram', './cmd/core', '.', '-timeout', '180s')
    Invoke-Check 'build-core' 'go' @('build', '-tags=with_gvisor', '-o', (Join-Path $output 'RainClashCore.exe'), './cmd/core')
    Set-Location (Join-Path $root 'services/helper')
    Invoke-Check 'rust-format' 'cargo' @('fmt', '--check')
    Invoke-Check 'rust' 'cargo' @('test', '--features', 'windows-service')
    $env:CORE_SHA256 = (Get-FileHash (Join-Path $output 'RainClashCore.exe') -Algorithm SHA256).Hash.ToLowerInvariant()
    Invoke-Check 'build-helper' 'cargo' @('build', '--release', '--features', 'windows-service')
    Copy-Item 'target/release/helper.exe' (Join-Path $output 'RainClashService.exe')
    Get-FileHash (Join-Path $output 'RainClashCore.exe'), (Join-Path $output 'RainClashService.exe') -Algorithm SHA256 |
        Format-List | Out-File (Join-Path $output 'artifacts.txt')
    Set-Location $root
    Invoke-Check 'source-end' 'python3' @('tool/rain_lab/strict_work/fingerprint.py', (Join-Path $output 'sources.json'), '--verify')
    @{
        platform = 'windows'
        architecture = $env:GOARCH
        componentChecks = 'passed'
        p1aAccepted = $false
        remaining = @('native managed startup/authority composition', 'paired phase/failure acceptance', 'native WFP/NRPT acceptance')
    } | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $output 'result.json')
    Write-Host "Build and component checks passed. Evidence: $output. Native acceptance remains pending."
} finally {
    $env:CGO_ENABLED = $previousCgo
    $env:GOOS = $previousGoos
    $env:GOARCH = $previousGoarch
    $env:CORE_SHA256 = $previousCoreHash
    Set-Location $previousLocation
}
