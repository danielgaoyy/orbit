<#
.SYNOPSIS
  Windows release gate: NSIS install -> live daemon + shim -> reinstall over the live install ->
  survival checks -> clean NSIS uninstall -> MSI install/upgrade/uninstall smoke.
  Runs in .github/workflows/release.yml (`windows-release-smoke`) and blocks `publish-github-release`.

.DESCRIPTION
  Phase 1 (Conditional N-1 -> N, legacy lock & live upgrade): distinguishes confirmed 404 / asset
  absence from GitHub API/download failures. When a prior GitHub release ships a distinct older
  `Orbit-Windows-x64-setup.exe`, installs it, holds a legacy `%LOCALAPPDATA%\Orbit\orbit.exe`
  image lock (and exercises supervised daemon/terminal continuity when supported by N-1), then
  silently upgrades to N and asserts version N-1 -> N, zero lock failures, and supervisor migration.

  Phase 2 (Mandatory N -> N over a live install): requires `orbit daemon up` supervisor setup and
  readiness to succeed (no detached fallback), verifies daemon PID + StartTime epoch + host_id +
  `/health` identity + registered scheduled task XML pointing outside `%LOCALAPPDATA%\Orbit`,
  creates a live detached PTY terminal (shim strictly scoped to that terminal ID and `$OrbitHome`),
  re-runs the installer, and asserts exit code 0, daemon/shim survival, and terminal continuity.

  Phase 3 (Mandatory NSIS clean uninstall): silent uninstall must remove binaries, shortcuts, and
  the uninstall registry entry while preserving user data in `%USERPROFILE%\.orbit`.

  Phase 4 (Mandatory MSI install -> upgrade -> uninstall when `-MsiInstaller` is provided):
  when a prior release ships a distinct older `Orbit-Windows-x64.msi`, exercises a real N-1 -> N
  MSI upgrade; otherwise verifies clean N MSI install -> repair/reinstall, `WindowsInstaller=1`
  registry & layout/version checks, and clean MSI uninstall while preserving `%USERPROFILE%\.orbit`.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Installer,
    [Parameter(Mandatory = $true)]
    [string]$ExpectedVersion,
    [string]$MsiInstaller = "",
    [string]$CliAsset = "",
    [string]$InstallDir = "",
    [string]$MsiInstallDir = "",
    [string]$DiagnosticsDir = "",
    [string]$Repo = $env:ORBIT_SMOKE_REPO,
    [string]$CurrentTag = $env:ORBIT_SMOKE_TAG,
    [switch]$SkipPreviousRelease,
    [int]$ReadyTimeoutSeconds = 90,
    [int]$InstallerTimeoutSeconds = 300
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# PowerShell 5.1+ compatible Windows platform check (do not rely on PS7-only `$IsWindows`).
if ([System.Environment]::OSVersion.Platform -ne [System.PlatformID]::Win32NT) {
    throw "windows-release-smoke.ps1 must run on Windows."
}

$ExpectedVersion = $ExpectedVersion.Trim().TrimStart("v")
if ([string]::IsNullOrWhiteSpace($InstallDir)) { $InstallDir = Join-Path $env:LOCALAPPDATA "Orbit" }
if ([string]::IsNullOrWhiteSpace($MsiInstallDir)) { $MsiInstallDir = Join-Path $env:ProgramFiles "Orbit" }
if ([string]::IsNullOrWhiteSpace($DiagnosticsDir)) { $DiagnosticsDir = Join-Path ([IO.Path]::GetTempPath()) "orbit-release-smoke" }
$TempRoot = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
$WorkDir = Join-Path $TempRoot "orbit-release-smoke-work"
New-Item -ItemType Directory -Force -Path $WorkDir, $DiagnosticsDir | Out-Null

$Installer = (Resolve-Path -LiteralPath $Installer).Path
if (-not [string]::IsNullOrWhiteSpace($MsiInstaller)) {
    $MsiInstaller = (Resolve-Path -LiteralPath $MsiInstaller).Path
}
$OrbitHome = if ($env:ORBIT_HOME) { $env:ORBIT_HOME } else { Join-Path $env:USERPROFILE ".orbit" }
$DefaultOrbitHome = Join-Path $env:USERPROFILE ".orbit"
$InstalledCli = Join-Path $InstallDir "orbit.exe"
$InstalledDesktop = Join-Path $InstallDir "orbit-desktop.exe"
$script:BackgroundProcesses = New-Object System.Collections.Generic.List[System.Diagnostics.Process]
$script:TerminalId = $null

function Write-Phase([string]$Message) {
    Write-Host ""
    Write-Host "==== [windows-release-smoke] $Message ===="
}

function Fail([string]$Message) {
    Write-Host "::error::[windows-release-smoke] $Message"
    throw $Message
}

function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) { Fail $Message }
    Write-Host "[ok] $Message"
}

function Normalize-WindowsPath([string]$RawPath) {
    if ([string]::IsNullOrWhiteSpace($RawPath)) { return "" }
    $trimmed = $RawPath.Trim().Trim('"')
    try {
        return [IO.Path]::GetFullPath($trimmed).TrimEnd('\')
    }
    catch {
        return $trimmed.Replace('/', '\').TrimEnd('\')
    }
}

function Test-UnderDirectory([string]$Child, [string]$Parent) {
    if ([string]::IsNullOrWhiteSpace($Child) -or [string]::IsNullOrWhiteSpace($Parent)) { return $false }
    $c = (Normalize-WindowsPath $Child) + '\'
    $p = (Normalize-WindowsPath $Parent) + '\'
    return $c.StartsWith($p, [StringComparison]::OrdinalIgnoreCase)
}

function Stop-ProcessTree([System.Diagnostics.Process]$Process) {
    if ($null -eq $Process) { return }
    try {
        if (-not $Process.HasExited) {
            # PS 5.1-compatible process-tree termination (avoids .NET Core-only `Process.Kill($true)`).
            & taskkill.exe /PID $Process.Id /T /F 2>$null | Out-Null
            if (-not $Process.HasExited) {
                $Process.Kill()
            }
        }
    }
    catch {
        Write-Host "cleanup: $($_.Exception.Message)"
    }
}

function Invoke-Native([string]$Exe, [string[]]$Arguments, [switch]$AllowFailure) {
    Write-Host "> $Exe $($Arguments -join ' ')"
    $output = & $Exe @Arguments 2>&1 | Out-String
    $code = $LASTEXITCODE
    if ($output.Trim()) { Write-Host $output.TrimEnd() }
    if ($code -ne 0 -and -not $AllowFailure) {
        Fail "'$Exe $($Arguments -join ' ')' exited with code $code"
    }
    return [pscustomobject]@{ Code = $code; Output = $output }
}

function Invoke-Orbit([string[]]$Arguments, [switch]$AllowFailure) {
    return Invoke-Native -Exe $InstalledCli -Arguments $Arguments -AllowFailure:$AllowFailure
}

function Invoke-SilentInstaller([string]$Path, [string]$Label, [string[]]$Arguments = @("/S")) {
    Write-Host "Running $Label silently: $Path $($Arguments -join ' ')"
    $proc = Start-Process -FilePath $Path -ArgumentList $Arguments -PassThru
    $null = $proc.Handle # cache the handle so ExitCode is available after WaitForExit
    # Wait for the installer process only (NOT its descendants): installer hooks may legitimately
    # (re)start a detached daemon that must outlive the installer.
    if (-not $proc.WaitForExit($InstallerTimeoutSeconds * 1000)) {
        Stop-ProcessTree $proc
        Fail "$Label did not finish within ${InstallerTimeoutSeconds}s (possible hidden file-in-use prompt)"
    }
    $code = [int]$proc.ExitCode
    Assert-True ($code -eq 0) "$Label exited with code 0 (got $code)"
}

function Invoke-MsiExec([string]$ArgumentString, [string]$Label) {
    Write-Host "Running ${Label}: msiexec.exe $ArgumentString"
    $proc = Start-Process -FilePath "msiexec.exe" -ArgumentList $ArgumentString -PassThru
    $null = $proc.Handle
    if (-not $proc.WaitForExit($InstallerTimeoutSeconds * 1000)) {
        Stop-ProcessTree $proc
        Fail "$Label did not finish within ${InstallerTimeoutSeconds}s"
    }
    $code = [int]$proc.ExitCode
    Assert-True ($code -eq 0 -or $code -eq 3010) "$Label exited with code 0 or 3010 (got $code)"
}

function Get-OrbitProcesses {
    return @(Get-CimInstance Win32_Process -Filter "Name = 'orbit.exe'" -ErrorAction SilentlyContinue)
}

function Test-ProcessAlive([int]$ProcessId) {
    return [bool](Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)
}

function Parse-DaemonPidRecord([string]$Raw) {
    if ([string]::IsNullOrWhiteSpace($Raw)) { return $null }
    $firstToken = ($Raw.Trim() -split '\s+')[0]
    $parts = @($firstToken -split ':', 2)
    $daemonPid = 0
    if (-not [int]::TryParse($parts[0], [ref]$daemonPid) -or $daemonPid -le 0) {
        return $null
    }
    $startTime = $null
    if ($parts.Count -ge 2 -and -not [string]::IsNullOrWhiteSpace($parts[1])) {
        $parsedStart = [uint64]0
        if ([uint64]::TryParse($parts[1], [ref]$parsedStart) -and $parsedStart -gt 0) {
            $startTime = $parsedStart
        }
    }
    return [pscustomobject]@{
        Pid = $daemonPid
        StartTime = $startTime
    }
}

function Test-DaemonProcessMatchesHome($Proc, [string]$ExpectedHome) {
    if ($null -eq $Proc) { return $false }
    $exe = [string]$Proc.ExecutablePath
    if ([string]::IsNullOrWhiteSpace($exe) -or -not $exe.EndsWith("\orbit.exe", [StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    $cmd = [string]$Proc.CommandLine
    if ([string]::IsNullOrWhiteSpace($cmd)) { return $false }
    if ($cmd -notmatch '(?i)(?:^|\s)(daemon|service-run)(?:\s|$)') { return $false }
    if ($cmd -match '(?i)\sdaemon\s+(up|down|status|restart|windows-lifecycle)\b') { return $false }

    $expectedNorm = Normalize-WindowsPath $ExpectedHome
    $defaultNorm = Normalize-WindowsPath $DefaultOrbitHome
    $homeMatch = [regex]::Match($cmd, '(?i)--home(?:=|\s+)(?:"([^"]+)"|(\S+))')
    if ($homeMatch.Success) {
        $actualHome = if ($homeMatch.Groups[1].Success) { $homeMatch.Groups[1].Value } else { $homeMatch.Groups[2].Value }
        return (Normalize-WindowsPath $actualHome).Equals($expectedNorm, [StringComparison]::OrdinalIgnoreCase)
    }
    return $expectedNorm.Equals($defaultNorm, [StringComparison]::OrdinalIgnoreCase)
}

function Get-ProcessCreationUnixSeconds($Proc) {
    if ($null -eq $Proc -or $null -eq $Proc.CreationDate) { return $null }
    try {
        $dt = [DateTime]$Proc.CreationDate
        return ([DateTimeOffset]$dt).ToUnixTimeSeconds()
    }
    catch {
        return $null
    }
}

function Compare-SemVer([string]$A, [string]$B) {
    function Parse-SemVerCore([string]$Raw) {
        $clean = $Raw.Trim().TrimStart('v', 'V').Split('+')[0]
        $parts = @($clean -split '-', 2)
        $nums = @($parts[0] -split '\.')
        $maj = if ($nums.Count -ge 1 -and ($nums[0] -match '^\d+$')) { [int]$nums[0] } else { 0 }
        $min = if ($nums.Count -ge 2 -and ($nums[1] -match '^\d+$')) { [int]$nums[1] } else { 0 }
        $pat = if ($nums.Count -ge 3 -and ($nums[2] -match '^\d+$')) { [int]$nums[2] } else { 0 }
        $pre = if ($parts.Count -ge 2 -and -not [string]::IsNullOrWhiteSpace($parts[1])) { $parts[1] } else { $null }
        return [pscustomobject]@{ Maj = $maj; Min = $min; Pat = $pat; Pre = $pre }
    }
    $va = Parse-SemVerCore $A
    $vb = Parse-SemVerCore $B
    if ($va.Maj -ne $vb.Maj) { return $va.Maj.CompareTo($vb.Maj) }
    if ($va.Min -ne $vb.Min) { return $va.Min.CompareTo($vb.Min) }
    if ($va.Pat -ne $vb.Pat) { return $va.Pat.CompareTo($vb.Pat) }
    if ($null -eq $va.Pre -and $null -eq $vb.Pre) { return 0 }
    if ($null -eq $va.Pre) { return 1 }
    if ($null -eq $vb.Pre) { return -1 }
    return [StringComparer]::Ordinal.Compare($va.Pre, $vb.Pre)
}

function Get-DaemonProcess([string]$TargetHome = $OrbitHome) {
    $pidFile = Join-Path $TargetHome "daemon.pid"
    if (-not (Test-Path -LiteralPath $pidFile)) {
        Write-Host "Get-DaemonProcess: missing $pidFile"
        return $null
    }
    $raw = (Get-Content -LiteralPath $pidFile -Raw)
    $parsed = Parse-DaemonPidRecord $raw
    if ($null -eq $parsed) {
        Write-Host "Get-DaemonProcess: unparseable daemon.pid content '$raw'"
        return $null
    }
    if ($null -eq $parsed.StartTime) {
        Write-Host "Get-DaemonProcess: daemon.pid '$raw' missing required StartTime epoch timestamp"
        return $null
    }
    $proc = Get-CimInstance Win32_Process -Filter "ProcessId = $($parsed.Pid)" -ErrorAction SilentlyContinue
    if ($null -eq $proc) {
        Write-Host "Get-DaemonProcess: PID $($parsed.Pid) from daemon.pid is not running"
        return $null
    }
    if (-not (Test-DaemonProcessMatchesHome -Proc $proc -ExpectedHome $TargetHome)) {
        Write-Host "Get-DaemonProcess: PID $($parsed.Pid) does not match expected home $TargetHome (cmd=$($proc.CommandLine))"
        return $null
    }
    $procStartSec = Get-ProcessCreationUnixSeconds $proc
    if ($null -eq $procStartSec) {
        Write-Host "Get-DaemonProcess: could not read CreationDate for PID $($parsed.Pid)"
        return $null
    }
    $deltaSec = [Math]::Abs([int64]$procStartSec - [int64]$parsed.StartTime)
    if ($deltaSec -gt 5) {
        Write-Host "Get-DaemonProcess: PID $($parsed.Pid) CreationDate ($procStartSec) disagrees with daemon.pid StartTime ($($parsed.StartTime)) by ${deltaSec}s"
        return $null
    }
    return $proc
}

function Assert-DaemonIdentity([string]$TargetHome, [string]$ExpectedHostId = "") {
    $res = Invoke-Orbit @("--home", $TargetHome, "--json", "daemon", "status")
    $status = $res.Output | ConvertFrom-Json
    Assert-True ([bool]$status.running) "orbit --json daemon status reports running=true for $TargetHome"
    Assert-True ([bool]$status.initialized) "orbit --json daemon status reports initialized=true for $TargetHome"
    $actualHostId = [string]$status.host_id
    Assert-True (-not [string]::IsNullOrWhiteSpace($actualHostId)) "daemon status reports non-empty host_id ($actualHostId)"
    if (-not [string]::IsNullOrWhiteSpace($ExpectedHostId)) {
        Assert-True ($actualHostId -eq $ExpectedHostId) "daemon host_id matches expected identity ($ExpectedHostId)"
    }
    $listenAddr = [string]$status.listen_addr
    if (-not [string]::IsNullOrWhiteSpace($listenAddr)) {
        $health = Invoke-RestMethod -Uri "http://$listenAddr/health" -TimeoutSec 10
        Assert-True ([string]$health.host_id -eq $actualHostId) "daemon /health host_id ($($health.host_id)) matches daemon status host_id ($actualHostId)"
    }
    return $status
}

function Get-OrbitHomeHash([string]$TargetHome) {
    $norm = (Normalize-WindowsPath $TargetHome).ToLowerInvariant()
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($norm)
        $hash = $sha.ComputeHash($bytes)
        $sb = New-Object System.Text.StringBuilder
        for ($i = 0; $i -lt 8; $i++) {
            [void]$sb.Append($hash[$i].ToString("x2"))
        }
        return $sb.ToString()
    }
    finally {
        $sha.Dispose()
    }
}

function Assert-RegisteredSupervisor([string]$TargetHome, [string]$ForbiddenInstallDir, [string]$Label) {
    $expectedNorm = Normalize-WindowsPath $TargetHome
    $defaultNorm = Normalize-WindowsPath $DefaultOrbitHome
    $expectedHash = Get-OrbitHomeHash $TargetHome
    $csv = @(& schtasks.exe /Query /FO CSV /NH 2>$null)
    $taskNames = @()
    foreach ($line in $csv) {
        if ($line -match '^"\\?(Orbit-Daemon-[^"]+|OrbitDaemon)"') {
            $taskNames += $Matches[1]
        }
    }
    $taskNames = @($taskNames | Select-Object -Unique)
    $matchedTask = $null
    $matchedExe = $null
    foreach ($tn in $taskNames) {
        $xmlRaw = (& schtasks.exe /Query /TN $tn /XML 2>$null) -join "`n"
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($xmlRaw)) { continue }
        $decoded = $xmlRaw.Replace('&quot;', '"').Replace('&apos;', "'").Replace('&amp;', '&')
        $cmdMatch = [regex]::Match($decoded, '(?is)<Command>\s*([^<]+?)\s*</Command>')
        if (-not $cmdMatch.Success) { continue }
        $cmdVal = $cmdMatch.Groups[1].Value.Trim().Trim('"')
        $argsMatch = [regex]::Match($decoded, '(?is)<Arguments>\s*([^<]*?)\s*</Arguments>')
        $argsVal = if ($argsMatch.Success) { $argsMatch.Groups[1].Value.Trim() } else { "" }

        $homeMatch = [regex]::Match($argsVal, '(?i)--home(?:=|\s+)(?:"([^"]+)"|(\S+))')
        $belongsToHome = $false
        if ($homeMatch.Success) {
            $taskHome = if ($homeMatch.Groups[1].Success) { $homeMatch.Groups[1].Value } else { $homeMatch.Groups[2].Value }
            $belongsToHome = (Normalize-WindowsPath $taskHome).Equals($expectedNorm, [StringComparison]::OrdinalIgnoreCase)
        }
        elseif ($tn -match '(?i)^Orbit-Daemon-.+-([0-9a-f]{16})$') {
            $belongsToHome = $Matches[1].ToLowerInvariant() -eq $expectedHash
        }
        else {
            $belongsToHome = $expectedNorm.Equals($defaultNorm, [StringComparison]::OrdinalIgnoreCase)
        }
        if (-not $belongsToHome) { continue }

        $resolvedExe = $cmdVal
        if ($cmdVal -match '(?i)(?:^|\\)conhost\.exe$') {
            $exeMatch = [regex]::Match($argsVal, '(?i)--headless\s+(?:"([^"]+)"|(\S+))')
            if ($exeMatch.Success) {
                $resolvedExe = if ($exeMatch.Groups[1].Success) { $exeMatch.Groups[1].Value } else { $exeMatch.Groups[2].Value }
            }
        }
        $matchedTask = $tn
        $matchedExe = [Environment]::ExpandEnvironmentVariables($resolvedExe)
        break
    }
    Assert-True (-not [string]::IsNullOrWhiteSpace($matchedTask)) "${Label}: found registered scheduled task matching home $TargetHome"
    Assert-True (-not [string]::IsNullOrWhiteSpace($matchedExe) -and (Test-Path -LiteralPath $matchedExe)) "${Label}: scheduled task $matchedTask executable exists ($matchedExe)"
    Assert-True (-not (Test-UnderDirectory $matchedExe $ForbiddenInstallDir)) "${Label}: scheduled task $matchedTask points to independent runtime outside $ForbiddenInstallDir ($matchedExe)"
}

function Get-SmokeShimProcesses([string]$TerminalId, [string]$TargetHome = $OrbitHome) {
    if ([string]::IsNullOrWhiteSpace($TerminalId) -or [string]::IsNullOrWhiteSpace($TargetHome)) {
        return @()
    }
    return @(Get-OrbitProcesses | Where-Object {
        $cmd = [string]$_.CommandLine
        if ([string]::IsNullOrWhiteSpace($cmd)) { return $false }
        if ($cmd -notmatch '(?i)\sshim(\s|$)') { return $false }
        if ($cmd.IndexOf($TerminalId, [StringComparison]::OrdinalIgnoreCase) -lt 0) { return $false }
        $sockMatch = [regex]::Match($cmd, '(?i)--socket(?:=|\s+)(?:"([^"]+)"|(\S+))')
        if (-not $sockMatch.Success) { return $false }
        $sockPath = if ($sockMatch.Groups[1].Success) { $sockMatch.Groups[1].Value } else { $sockMatch.Groups[2].Value }
        return (Test-UnderDirectory $sockPath $TargetHome)
    })
}

function Resolve-PreviousReleaseAsset([string]$AssetName, [string]$DownloadSubdir) {
    if ($SkipPreviousRelease) {
        Write-Host "::notice::Skipping previous release lookup for $AssetName (-SkipPreviousRelease)."
        return $null
    }
    if ([string]::IsNullOrWhiteSpace($Repo) -or -not (Get-Command gh -ErrorAction SilentlyContinue)) {
        Write-Host "::notice::Skipping previous release lookup for $AssetName (no repository / gh CLI available)."
        return $null
    }
    $apiOut = & gh api "repos/$Repo/releases?per_page=15" 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        if ($apiOut -match '(?i)\b404\b|Not Found') {
            Write-Host "::notice::No published releases found in $Repo (confirmed HTTP 404); skipping N-1 check for $AssetName."
            return $null
        }
        Fail "GitHub API error while querying prior releases in ${Repo}: $($apiOut.Trim())"
    }
    $releases = @($apiOut | ConvertFrom-Json)
    if ($releases.Count -eq 0) {
        Write-Host "::notice::No published releases exist in $Repo; skipping N-1 check for $AssetName."
        return $null
    }
    $selected = $null
    foreach ($rel in $releases) {
        if ($rel.draft) { continue }
        $tag = [string]$rel.tag_name
        if ([string]::IsNullOrWhiteSpace($tag)) { continue }
        $ver = $tag.Trim().TrimStart('v', 'V')
        if ($CurrentTag -and $tag -eq $CurrentTag) { continue }
        if ((Compare-SemVer $ver $ExpectedVersion) -ge 0) { continue }
        $selected = $rel
        break
    }
    if ($null -eq $selected) {
        Write-Host "::notice::No prior release older than $ExpectedVersion exists in $Repo; skipping N-1 check for $AssetName."
        return $null
    }
    $prevTag = [string]$selected.tag_name
    $prevVer = $prevTag.Trim().TrimStart('v', 'V')
    $assets = @($selected.assets)
    $matchingAsset = @($assets | Where-Object { [string]$_.name -eq $AssetName })
    if ($matchingAsset.Count -eq 0) {
        Write-Host "::notice::Prior release $prevTag does not publish $AssetName (confirmed asset absence); skipping N-1 check."
        return $null
    }
    $prevDir = Join-Path $WorkDir $DownloadSubdir
    New-Item -ItemType Directory -Force -Path $prevDir | Out-Null
    $dlOut = & gh release download $prevTag --repo $Repo --pattern $AssetName --dir $prevDir --clobber 2>&1 | Out-String
    $assetPath = Join-Path $prevDir $AssetName
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $assetPath)) {
        Fail "Failed to download confirmed asset $AssetName from prior release ${prevTag}: $($dlOut.Trim())"
    }
    Write-Host "[ok] Downloaded prior release asset $AssetName ($prevTag -> $assetPath)"
    return [pscustomobject]@{
        Tag = $prevTag
        Version = $prevVer
        Path = $assetPath
    }
}

function Wait-DaemonReady([int]$TimeoutSeconds) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $null = & $InstalledCli --home $OrbitHome --json terminal ls 2>&1
        if ($LASTEXITCODE -eq 0) { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Wait-TerminalText([string]$TerminalId, [string]$Needle, [int]$TimeoutSeconds = 45) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $raw = & $InstalledCli --home $OrbitHome --json terminal capture $TerminalId --lines 200 2>&1 | Out-String
        if ($LASTEXITCODE -eq 0 -and $raw.Contains($Needle)) { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Start-DetachedProcess([string]$Exe, [string[]]$Arguments) {
    $proc = Start-Process -FilePath $Exe -ArgumentList $Arguments -WindowStyle Hidden -PassThru
    $script:BackgroundProcesses.Add($proc) | Out-Null
    return $proc
}

function Get-UninstallEntries {
    $roots = @(
        "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*"
    )
    return @(Get-ItemProperty -Path $roots -ErrorAction SilentlyContinue |
        Where-Object { $_.PSObject.Properties["DisplayName"] -and $_.DisplayName -eq "Orbit" })
}

function Get-MsiUninstallEntries {
    return @(Get-UninstallEntries | Where-Object {
        $_.PSObject.Properties["WindowsInstaller"] -and $_.WindowsInstaller -eq 1
    })
}

function Get-OrbitShortcuts {
    $dirs = @(
        (Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs"),
        (Join-Path $env:ProgramData "Microsoft\Windows\Start Menu\Programs"),
        [Environment]::GetFolderPath("Desktop"),
        [Environment]::GetFolderPath("CommonDesktopDirectory")
    ) | Select-Object -Unique
    $found = @()
    foreach ($dir in $dirs) {
        if ($dir -and (Test-Path -LiteralPath $dir)) {
            $found += @(Get-ChildItem -LiteralPath $dir -Recurse -Depth 2 -Filter "Orbit.lnk" -ErrorAction SilentlyContinue)
        }
    }
    return @($found)
}

function Assert-LayoutAt([string]$TargetDir, [string]$Label) {
    $cli = Join-Path $TargetDir "orbit.exe"
    $desktop = Join-Path $TargetDir "orbit-desktop.exe"
    Assert-True (Test-Path -LiteralPath $cli) "${Label}: $cli exists"
    Assert-True (Test-Path -LiteralPath $desktop) "${Label}: $desktop exists"
    $ver = Invoke-Native -Exe $cli -Arguments @("--version")
    Assert-True ($ver.Output.Contains($ExpectedVersion)) "${Label}: installed orbit.exe reports version $ExpectedVersion"
}

function Assert-InstalledLayout([string]$Label) {
    Assert-LayoutAt -TargetDir $InstallDir -Label $Label
}

function Save-Diagnostics {
    try {
        Get-OrbitProcesses | Select-Object ProcessId, ParentProcessId, ExecutablePath, CommandLine |
            Format-List | Out-String | Set-Content -LiteralPath (Join-Path $DiagnosticsDir "orbit-processes.txt")
        if (Test-Path -LiteralPath $InstallDir) {
            Get-ChildItem -LiteralPath $InstallDir -Recurse -ErrorAction SilentlyContinue |
                Select-Object FullName, Length, LastWriteTime | Format-Table -AutoSize | Out-String -Width 400 |
                Set-Content -LiteralPath (Join-Path $DiagnosticsDir "install-dir.txt")
        }
        $logs = Join-Path $OrbitHome "logs"
        if (Test-Path -LiteralPath $logs) {
            Copy-Item -LiteralPath $logs -Destination (Join-Path $DiagnosticsDir "orbit-logs") -Recurse -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $InstalledCli) {
            & $InstalledCli --home $OrbitHome daemon status *>&1 | Out-String | Set-Content -LiteralPath (Join-Path $DiagnosticsDir "daemon-status.txt")
        }
        & schtasks.exe /Query /FO LIST /V 2>&1 | Out-String | Set-Content -LiteralPath (Join-Path $DiagnosticsDir "schtasks.txt")
    }
    catch {
        Write-Host "Failed to collect diagnostics: $($_.Exception.Message)"
    }
}

function Stop-SmokeProcesses {
    if ($script:TerminalId -and (Test-Path -LiteralPath $InstalledCli)) {
        $null = & $InstalledCli --home $OrbitHome terminal kill $script:TerminalId 2>&1
    }
    if (Test-Path -LiteralPath $InstalledCli) {
        $null = & $InstalledCli --home $OrbitHome daemon down 2>&1
    }
    foreach ($proc in $script:BackgroundProcesses) {
        Stop-ProcessTree $proc
    }
    $script:BackgroundProcesses.Clear()
}

# --------------------------------------------------------------------------------------------
# Phase 1 (Conditional): N-1 -> N upgrade over a live legacy install (file lock + supervisor/shim continuity)
# --------------------------------------------------------------------------------------------
function Invoke-PreviousReleaseUpgrade {
    Write-Phase "Phase 1 (Conditional): N-1 -> N upgrade over a live legacy %LOCALAPPDATA%\Orbit\orbit.exe lock"
    $prev = Resolve-PreviousReleaseAsset -AssetName "Orbit-Windows-x64-setup.exe" -DownloadSubdir "previous-nsis"
    if ($null -eq $prev) {
        return $false
    }

    Invoke-SilentInstaller -Path $prev.Path -Label "N-1 ($($prev.Tag)) NSIS install"
    Assert-True (Test-Path -LiteralPath $InstalledCli) "N-1 install placed $InstalledCli"
    $prevVerOut = Invoke-Native -Exe $InstalledCli -Arguments @("--version")
    Assert-True (-not $prevVerOut.Output.Contains($ExpectedVersion)) "N-1 installed orbit.exe ($($prevVerOut.Output.Trim())) is distinct from target $ExpectedVersion"

    # Legacy layout: a long-running process executing directly from the install dir (exactly what
    # pre-fix `orbit daemon up` registered) keeps an image lock on %LOCALAPPDATA%\Orbit\orbit.exe.
    $legacyHome = Join-Path $WorkDir "legacy-home"
    New-Item -ItemType Directory -Force -Path $legacyHome | Out-Null
    $legacy = Start-DetachedProcess -Exe $InstalledCli -Arguments @("--home", "`"$legacyHome`"", "daemon", "--listen", "127.0.0.1:16868")
    Start-Sleep -Seconds 5
    Assert-True (-not $legacy.HasExited) "legacy N-1 process (pid $($legacy.Id)) is running from $InstalledCli and holds its image lock"

    # If the prior release supports supervised `daemon up` + detached terminal, exercise real
    # N-1 -> N daemon/shim preservation and supervisor migration across the version upgrade.
    $n1Supervised = $false
    $n1DaemonPid = $null
    $n1TermId = $null
    $n1Shims = @()
    $n1Up = Invoke-Orbit @("--home", $OrbitHome, "daemon", "up") -AllowFailure
    if ($n1Up.Code -eq 0 -and (Wait-DaemonReady 45)) {
        $n1Supervised = $true
        $n1Daemon = Get-DaemonProcess -TargetHome $OrbitHome
        if ($null -ne $n1Daemon) {
            $n1DaemonPid = [int]$n1Daemon.ProcessId
            Write-Host "[ok] N-1 supervised daemon started (pid=$n1DaemonPid image=$($n1Daemon.ExecutablePath))"
        }
        $n1TermRes = Invoke-Orbit @("--home", $OrbitHome, "--json", "terminal", "create", "--title", "orbit-n1-upgrade-smoke", "--cwd", $WorkDir) -AllowFailure
        if ($n1TermRes.Code -eq 0 -and -not [string]::IsNullOrWhiteSpace($n1TermRes.Output)) {
            try {
                $n1TermObj = $n1TermRes.Output | ConvertFrom-Json
                if ($n1TermObj.PSObject.Properties["terminal_id"] -and -not [string]::IsNullOrWhiteSpace([string]$n1TermObj.terminal_id)) {
                    $n1TermId = [string]$n1TermObj.terminal_id
                    $script:TerminalId = $n1TermId
                    $null = Invoke-Orbit @("--home", $OrbitHome, "terminal", "send-keys", $n1TermId, "--text", "echo orbit-n1-before-upgrade", "--key", "Enter") -AllowFailure
                    $null = Wait-TerminalText $n1TermId "orbit-n1-before-upgrade" 30
                    $n1Shims = @(Get-SmokeShimProcesses -TerminalId $n1TermId -TargetHome $OrbitHome)
                    Write-Host "[ok] N-1 detached terminal $n1TermId active with $($n1Shims.Count) scoped shim(s)"
                }
            }
            catch {
                Write-Host "N-1 terminal probe note: $($_.Exception.Message)"
            }
        }
    }

    Invoke-SilentInstaller -Path $Installer -Label "N ($ExpectedVersion) NSIS upgrade over the locked N-1 ($($prev.Tag)) install"
    Assert-InstalledLayout "N-1 ($($prev.Tag)) -> N ($ExpectedVersion) upgrade"
    if ($legacy.HasExited) {
        Write-Host "Legacy N-1 process was stopped by the installer."
    }
    else {
        Write-Host "Legacy N-1 process kept running; its locked image was replaced without a write-lock error."
        Stop-ProcessTree $legacy
    }

    if ($n1Supervised) {
        Assert-True (Wait-DaemonReady 45) "N-1 -> N upgrade kept supervised daemon reachable"
        $null = Assert-DaemonIdentity -TargetHome $OrbitHome
        Assert-RegisteredSupervisor -TargetHome $OrbitHome -ForbiddenInstallDir $InstallDir -Label "N-1 -> N supervisor migration"
        if ($null -ne $n1DaemonPid) {
            Assert-True (Test-ProcessAlive $n1DaemonPid) "N-1 supervised daemon pid $n1DaemonPid survived N-1 -> N upgrade"
        }
        foreach ($shim in $n1Shims) {
            Assert-True (Test-ProcessAlive ([int]$shim.ProcessId)) "N-1 shim pid $($shim.ProcessId) survived N-1 -> N upgrade"
        }
        if (-not [string]::IsNullOrWhiteSpace($n1TermId)) {
            $listedN1 = Invoke-Orbit @("--home", $OrbitHome, "--json", "terminal", "ls")
            Assert-True ($listedN1.Output.Contains($n1TermId)) "N-1 terminal $n1TermId remained listed after N-1 -> N upgrade"
            $null = Invoke-Orbit @("--home", $OrbitHome, "terminal", "send-keys", $n1TermId, "--text", "echo orbit-n1-after-upgrade", "--key", "Enter")
            Assert-True (Wait-TerminalText $n1TermId "orbit-n1-after-upgrade") "N-1 terminal $n1TermId remained interactive after N-1 -> N upgrade"
            $null = Invoke-Orbit @("--home", $OrbitHome, "terminal", "kill", $n1TermId) -AllowFailure
            $script:TerminalId = $null
        }
    }
    return $true
}

# --------------------------------------------------------------------------------------------
# Phase 2 (Mandatory): live supervisor daemon + shim, reinstall N over the live installation, survival checks
# --------------------------------------------------------------------------------------------
function Invoke-LiveReinstall([bool]$AlreadyInstalled) {
    Write-Phase "Phase 2 (Mandatory): live supervisor daemon + detached shim, NSIS reinstall survival"
    if (-not $AlreadyInstalled) {
        Invoke-SilentInstaller -Path $Installer -Label "N ($ExpectedVersion) fresh NSIS install"
    }
    Assert-InstalledLayout "fresh install"

    # Mandatory release gate: `orbit daemon up` supervisor installation and readiness MUST succeed.
    # Never bypass a broken Task Scheduler / SCM registration with a detached fallback here.
    $upOut = Invoke-Orbit @("--home", $OrbitHome, "--json", "daemon", "up")
    $expectedHostId = ""
    try {
        $upJson = $upOut.Output | ConvertFrom-Json
        if ($upJson.PSObject.Properties["host_id"]) {
            $expectedHostId = [string]$upJson.host_id
        }
    }
    catch {}
    Assert-True (Wait-DaemonReady $ReadyTimeoutSeconds) "supervised daemon started by 'orbit daemon up' became reachable within ${ReadyTimeoutSeconds}s"

    $statusBefore = Assert-DaemonIdentity -TargetHome $OrbitHome -ExpectedHostId $expectedHostId
    $expectedHostId = [string]$statusBefore.host_id
    Assert-RegisteredSupervisor -TargetHome $OrbitHome -ForbiddenInstallDir $InstallDir -Label "Phase 2 pre-reinstall"

    $daemon = Get-DaemonProcess -TargetHome $OrbitHome
    Assert-True ($null -ne $daemon) "located and verified live daemon process (PID + StartTime + home) for $OrbitHome"
    Write-Host "Daemon pid=$($daemon.ProcessId) image=$($daemon.ExecutablePath) cmd=$($daemon.CommandLine)"
    Assert-True (-not (Test-UnderDirectory $daemon.ExecutablePath $InstallDir)) "daemon runs from a runtime OUTSIDE $InstallDir (no installer file lock)"

    $created = Invoke-Orbit @("--home", $OrbitHome, "--json", "terminal", "create", "--title", "orbit-release-smoke", "--cwd", $WorkDir)
    $terminal = $created.Output | ConvertFrom-Json
    $script:TerminalId = [string]$terminal.terminal_id
    Assert-True (-not [string]::IsNullOrWhiteSpace($script:TerminalId)) "created detached PTY terminal $($script:TerminalId)"
    $null = Invoke-Orbit @("--home", $OrbitHome, "terminal", "send-keys", $script:TerminalId, "--text", "echo orbit-smoke-before-upgrade", "--key", "Enter")
    Assert-True (Wait-TerminalText $script:TerminalId "orbit-smoke-before-upgrade") "terminal echoes input before reinstall"

    $shimsBefore = @(Get-SmokeShimProcesses -TerminalId $script:TerminalId -TargetHome $OrbitHome)
    Assert-True ($shimsBefore.Count -gt 0) "found $($shimsBefore.Count) live detached shim process(es) strictly scoped to terminal $($script:TerminalId) and $OrbitHome"
    foreach ($shim in $shimsBefore) {
        Write-Host "Shim pid=$($shim.ProcessId) image=$($shim.ExecutablePath)"
        Assert-True (-not (Test-UnderDirectory $shim.ExecutablePath $InstallDir)) "shim $($shim.ProcessId) runs outside $InstallDir"
    }

    Invoke-SilentInstaller -Path $Installer -Label "N ($ExpectedVersion) NSIS reinstall over the live installation"
    Assert-InstalledLayout "live reinstall"

    Assert-True (Test-ProcessAlive ([int]$daemon.ProcessId)) "daemon pid $($daemon.ProcessId) survived the reinstall"
    $daemonAfter = Get-DaemonProcess -TargetHome $OrbitHome
    Assert-True ($null -ne $daemonAfter -and [int]$daemonAfter.ProcessId -eq [int]$daemon.ProcessId) "daemon.pid StartTime and PID still match surviving daemon pid $($daemon.ProcessId)"
    $null = Assert-DaemonIdentity -TargetHome $OrbitHome -ExpectedHostId $expectedHostId
    Assert-RegisteredSupervisor -TargetHome $OrbitHome -ForbiddenInstallDir $InstallDir -Label "Phase 2 post-reinstall"

    foreach ($shim in $shimsBefore) {
        Assert-True (Test-ProcessAlive ([int]$shim.ProcessId)) "shim pid $($shim.ProcessId) survived the reinstall"
    }
    Assert-True (Wait-DaemonReady 30) "daemon is still reachable after the reinstall"
    $listed = Invoke-Orbit @("--home", $OrbitHome, "--json", "terminal", "ls")
    Assert-True ($listed.Output.Contains($script:TerminalId)) "terminal $($script:TerminalId) is still listed after the reinstall"
    $null = Invoke-Orbit @("--home", $OrbitHome, "terminal", "send-keys", $script:TerminalId, "--text", "echo orbit-smoke-after-upgrade", "--key", "Enter")
    Assert-True (Wait-TerminalText $script:TerminalId "orbit-smoke-after-upgrade") "terminal is still interactive after the reinstall"
}

# --------------------------------------------------------------------------------------------
# Phase 3 (Mandatory): clean NSIS silent uninstall
# --------------------------------------------------------------------------------------------
function Invoke-CleanUninstall {
    Write-Phase "Phase 3 (Mandatory): clean NSIS silent uninstall"
    Stop-SmokeProcesses
    $uninstaller = Join-Path $InstallDir "uninstall.exe"
    Assert-True (Test-Path -LiteralPath $uninstaller) "uninstaller exists at $uninstaller"
    Assert-True (@(Get-UninstallEntries).Count -gt 0) "uninstall registry entry exists before uninstall"

    Invoke-SilentInstaller -Path $uninstaller -Label "NSIS silent uninstall"
    # The NSIS uninstaller re-launches itself from %TEMP%; wait for the files to disappear.
    $deadline = (Get-Date).AddSeconds(120)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-Path -LiteralPath $InstalledCli) -and -not (Test-Path -LiteralPath $InstalledDesktop) -and
            @(Get-UninstallEntries).Count -eq 0) { break }
        Start-Sleep -Seconds 2
    }
    Assert-True (-not (Test-Path -LiteralPath $InstalledCli)) "uninstall removed $InstalledCli"
    Assert-True (-not (Test-Path -LiteralPath $InstalledDesktop)) "uninstall removed $InstalledDesktop"
    Assert-True (@(Get-UninstallEntries).Count -eq 0) "uninstall removed the 'Orbit' uninstall registry entry"
    Assert-True (@(Get-OrbitShortcuts).Count -eq 0) "uninstall removed Orbit Start Menu / Desktop shortcuts"
    Assert-True (Test-Path -LiteralPath $OrbitHome) "user data in $OrbitHome is preserved after uninstall"
}

# --------------------------------------------------------------------------------------------
# Phase 4 (Mandatory when -MsiInstaller is supplied): MSI N-1 -> N upgrade (or clean install + repair) -> uninstall
# --------------------------------------------------------------------------------------------
function Resolve-MsiInstallDir($MsiEntries) {
    foreach ($entry in $MsiEntries) {
        if ($entry.PSObject.Properties["InstallLocation"] -and -not [string]::IsNullOrWhiteSpace([string]$entry.InstallLocation)) {
            $candidate = ([string]$entry.InstallLocation).Trim().TrimEnd('\')
            if (Test-Path -LiteralPath (Join-Path $candidate "orbit-desktop.exe")) {
                return $candidate
            }
        }
    }
    return $MsiInstallDir
}

function Invoke-MsiLifecycleSmoke {
    if ([string]::IsNullOrWhiteSpace($MsiInstaller)) {
        Write-Host "::notice::Skipping MSI lifecycle phase (no -MsiInstaller supplied)."
        return
    }
    Write-Phase "Phase 4 (Mandatory): MSI silent install/upgrade -> clean uninstall"
    $installLog = Join-Path $DiagnosticsDir "msi-install.log"
    $upgradeLog = Join-Path $DiagnosticsDir "msi-upgrade.log"
    $uninstallLog = Join-Path $DiagnosticsDir "msi-uninstall.log"

    $prevMsi = Resolve-PreviousReleaseAsset -AssetName "Orbit-Windows-x64.msi" -DownloadSubdir "previous-msi"
    if ($null -ne $prevMsi) {
        Invoke-MsiExec -ArgumentString ('/i "' + $prevMsi.Path + '" /qn /norestart /l*v "' + $installLog + '"') -Label "MSI N-1 ($($prevMsi.Tag)) silent install"
        $msiEntriesBefore = @(Get-MsiUninstallEntries)
        Assert-True ($msiEntriesBefore.Count -gt 0) "N-1 MSI install registered an 'Orbit' WindowsInstaller=1 uninstall entry"
        $detectedMsiDir = Resolve-MsiInstallDir $msiEntriesBefore
        $prevCli = Join-Path $detectedMsiDir "orbit.exe"
        Assert-True (Test-Path -LiteralPath $prevCli) "N-1 MSI install placed $prevCli"
        $prevMsiVer = Invoke-Native -Exe $prevCli -Arguments @("--version")
        Assert-True (-not $prevMsiVer.Output.Contains($ExpectedVersion)) "N-1 MSI installed version ($($prevMsiVer.Output.Trim())) is distinct from target $ExpectedVersion"

        Invoke-MsiExec -ArgumentString ('/i "' + $MsiInstaller + '" /qn /norestart /l*v "' + $upgradeLog + '"') -Label "MSI N-1 ($($prevMsi.Tag)) -> N ($ExpectedVersion) major upgrade"
        $msiEntriesAfter = @(Get-MsiUninstallEntries)
        Assert-True ($msiEntriesAfter.Count -gt 0) "N-1 -> N MSI upgrade preserved 'Orbit' WindowsInstaller=1 uninstall entry"
        $detectedMsiDir = Resolve-MsiInstallDir $msiEntriesAfter
        Assert-LayoutAt -TargetDir $detectedMsiDir -Label "MSI N-1 -> N upgrade"
    }
    else {
        Invoke-MsiExec -ArgumentString ('/i "' + $MsiInstaller + '" /qn /norestart /l*v "' + $installLog + '"') -Label "MSI ($ExpectedVersion) silent install"
        $msiEntries = @(Get-MsiUninstallEntries)
        Assert-True ($msiEntries.Count -gt 0) "MSI install registered an 'Orbit' WindowsInstaller=1 uninstall entry"
        $detectedMsiDir = Resolve-MsiInstallDir $msiEntries
        Assert-LayoutAt -TargetDir $detectedMsiDir -Label "MSI fresh install"

        Invoke-MsiExec -ArgumentString ('/i "' + $MsiInstaller + '" REINSTALL=ALL REINSTALLMODE=vomus /qn /norestart /l*v "' + $upgradeLog + '"') -Label "MSI ($ExpectedVersion) repair/reinstall"
        Assert-True (@(Get-MsiUninstallEntries).Count -gt 0) "MSI repair/reinstall preserved 'Orbit' WindowsInstaller=1 uninstall entry"
        Assert-LayoutAt -TargetDir $detectedMsiDir -Label "MSI repair/reinstall"
    }

    Invoke-MsiExec -ArgumentString ('/x "' + $MsiInstaller + '" /qn /norestart /l*v "' + $uninstallLog + '"') -Label "MSI ($ExpectedVersion) silent uninstall"
    $msiCli = Join-Path $detectedMsiDir "orbit.exe"
    $msiDesktop = Join-Path $detectedMsiDir "orbit-desktop.exe"
    Assert-True (-not (Test-Path -LiteralPath $msiCli)) "MSI uninstall removed $msiCli"
    Assert-True (-not (Test-Path -LiteralPath $msiDesktop)) "MSI uninstall removed $msiDesktop"
    Assert-True (@(Get-MsiUninstallEntries).Count -eq 0) "MSI uninstall removed the 'Orbit' MSI uninstall registry entry"
    Assert-True (@(Get-OrbitShortcuts).Count -eq 0) "MSI uninstall removed Orbit Start Menu / Desktop shortcuts"
    Assert-True (Test-Path -LiteralPath $OrbitHome) "user data in $OrbitHome is preserved after MSI uninstall"
}

$succeeded = $false
try {
    Write-Host "NSIS Installer:   $Installer"
    if (-not [string]::IsNullOrWhiteSpace($MsiInstaller)) {
        Write-Host "MSI Installer:    $MsiInstaller"
    }
    Write-Host "Expected version: $ExpectedVersion"
    Write-Host "NSIS Install dir: $InstallDir"
    Write-Host "Orbit home:       $OrbitHome"
    $upgraded = Invoke-PreviousReleaseUpgrade
    Invoke-LiveReinstall -AlreadyInstalled $upgraded
    Invoke-CleanUninstall
    Invoke-MsiLifecycleSmoke
    $succeeded = $true
}
finally {
    if (-not $succeeded) { Save-Diagnostics }
    Stop-SmokeProcesses
}

Write-Host ""
Write-Host "[windows-release-smoke] PASS: NSIS install, live daemon/shim survival, clean NSIS uninstall, and MSI lifecycle verified for $ExpectedVersion."
exit 0
