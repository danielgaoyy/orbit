<#
.SYNOPSIS
  Windows release gate: NSIS install -> live daemon + shim -> reinstall over the live install ->
  survival checks -> clean NSIS uninstall -> MSI install/upgrade/uninstall smoke.
  Runs in .github/workflows/release.yml (`windows-release-smoke`) and blocks `publish-github-release`.

.DESCRIPTION
  Phase 1 (Conditional N-1 -> N, legacy lock): when a previous GitHub release ships
  `Orbit-Windows-x64-setup.exe`, install it, keep a process running straight from
  `%LOCALAPPDATA%\Orbit\orbit.exe` (the legacy file-lock layout), then silently install the new
  build over it. The installer must exit 0 and the installed `orbit.exe --version` must report the
  new version (proving the locked file was replaced). Skipped with a notice if no prior release
  ships that asset.

  Phase 2 (Mandatory N -> N over a live install): requires `orbit daemon up` supervisor setup and
  readiness to succeed (no detached fallback), creates a live detached PTY terminal (shim), then
  re-runs the installer. It must exit 0 with zero file-write-lock failures, the daemon must keep
  running from a runtime OUTSIDE `%LOCALAPPDATA%\Orbit`, and the same shim processes / terminal
  must survive and stay interactive.

  Phase 3 (Mandatory NSIS clean uninstall): silent uninstall must remove binaries, shortcuts, and
  the uninstall registry entry while preserving user data in `%USERPROFILE%\.orbit`.

  Phase 4 (Mandatory MSI install -> upgrade -> uninstall when `-MsiInstaller` is provided):
  verifies silent MSI installation, in-place upgrade/reinstall, version/layout/registry checks,
  and clean MSI uninstall while preserving `%USERPROFILE%\.orbit`.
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

function Get-DaemonProcess {
    $pidFile = Join-Path $OrbitHome "daemon.pid"
    if (Test-Path -LiteralPath $pidFile) {
        $raw = (Get-Content -LiteralPath $pidFile -Raw)
        $parsed = Parse-DaemonPidRecord $raw
        if ($null -ne $parsed) {
            $proc = Get-CimInstance Win32_Process -Filter "ProcessId = $($parsed.Pid)" -ErrorAction SilentlyContinue
            if (Test-DaemonProcessMatchesHome -Proc $proc -ExpectedHome $OrbitHome) {
                return $proc
            }
        }
    }
    $candidates = @(Get-OrbitProcesses | Where-Object {
        (Test-DaemonProcessMatchesHome -Proc $_ -ExpectedHome $OrbitHome) -and
        $_.CommandLine -notmatch '127\.0\.0\.1:16868'
    })
    return ($candidates | Select-Object -First 1)
}

function Get-ShimProcesses {
    return @(Get-OrbitProcesses | Where-Object { $_.CommandLine -match '(?i)\sshim(\s|$)' })
}

function Wait-DaemonReady([int]$TimeoutSeconds) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $null = & $InstalledCli --json terminal ls 2>&1
        if ($LASTEXITCODE -eq 0) { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Wait-TerminalText([string]$TerminalId, [string]$Needle, [int]$TimeoutSeconds = 45) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $raw = & $InstalledCli --json terminal capture $TerminalId --lines 200 2>&1 | Out-String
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
            & $InstalledCli daemon status *>&1 | Out-String | Set-Content -LiteralPath (Join-Path $DiagnosticsDir "daemon-status.txt")
        }
        & schtasks.exe /Query /FO LIST /V 2>&1 | Out-String | Set-Content -LiteralPath (Join-Path $DiagnosticsDir "schtasks.txt")
    }
    catch {
        Write-Host "Failed to collect diagnostics: $($_.Exception.Message)"
    }
}

function Stop-SmokeProcesses {
    if ($script:TerminalId -and (Test-Path -LiteralPath $InstalledCli)) {
        $null = & $InstalledCli terminal kill $script:TerminalId 2>&1
    }
    if (Test-Path -LiteralPath $InstalledCli) {
        $null = & $InstalledCli daemon down 2>&1
    }
    foreach ($proc in $script:BackgroundProcesses) {
        Stop-ProcessTree $proc
    }
    $script:BackgroundProcesses.Clear()
}

# --------------------------------------------------------------------------------------------
# Phase 1 (Conditional): N-1 -> N upgrade while a legacy `%LOCALAPPDATA%\Orbit\orbit.exe` process holds the lock
# --------------------------------------------------------------------------------------------
function Invoke-PreviousReleaseUpgrade {
    Write-Phase "Phase 1 (Conditional): N-1 -> N upgrade over a live legacy %LOCALAPPDATA%\Orbit\orbit.exe lock"
    if ($SkipPreviousRelease) {
        Write-Host "::notice::Skipping N-1 upgrade phase (-SkipPreviousRelease)."
        return $false
    }
    if ([string]::IsNullOrWhiteSpace($Repo) -or -not (Get-Command gh -ErrorAction SilentlyContinue)) {
        Write-Host "::notice::Skipping N-1 upgrade phase (no repository / gh CLI available)."
        return $false
    }
    $latest = (& gh release view --repo $Repo --json tagName --jq .tagName 2>$null | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($latest)) {
        Write-Host "::notice::Skipping N-1 upgrade phase (no published release found in $Repo)."
        return $false
    }
    if ($latest.TrimStart("v") -eq $ExpectedVersion -or ($CurrentTag -and $latest -eq $CurrentTag)) {
        Write-Host "::notice::Latest published release $latest already equals this build; skipping N-1 upgrade phase."
        return $false
    }
    $prevDir = Join-Path $WorkDir "previous"
    New-Item -ItemType Directory -Force -Path $prevDir | Out-Null
    & gh release download $latest --repo $Repo --pattern "Orbit-Windows-x64-setup.exe" --dir $prevDir --clobber 2>&1 | Out-Host
    $prevInstaller = Join-Path $prevDir "Orbit-Windows-x64-setup.exe"
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $prevInstaller)) {
        Write-Host "::notice::Release $latest has no Orbit-Windows-x64-setup.exe; skipping N-1 upgrade phase."
        return $false
    }

    Invoke-SilentInstaller -Path $prevInstaller -Label "N-1 ($latest) NSIS install"
    Assert-True (Test-Path -LiteralPath $InstalledCli) "N-1 install placed $InstalledCli"

    # Legacy layout: a long-running process executing directly from the install dir (exactly what
    # pre-fix `orbit daemon up` registered) keeps an image lock on %LOCALAPPDATA%\Orbit\orbit.exe.
    $legacyHome = Join-Path $WorkDir "legacy-home"
    New-Item -ItemType Directory -Force -Path $legacyHome | Out-Null
    $legacy = Start-DetachedProcess -Exe $InstalledCli -Arguments @("--home", "`"$legacyHome`"", "daemon", "--listen", "127.0.0.1:16868")
    Start-Sleep -Seconds 5
    Assert-True (-not $legacy.HasExited) "legacy N-1 process (pid $($legacy.Id)) is running from $InstalledCli and holds its image lock"

    Invoke-SilentInstaller -Path $Installer -Label "N ($ExpectedVersion) NSIS upgrade over the locked N-1 install"
    Assert-InstalledLayout "N-1 -> N upgrade"
    if ($legacy.HasExited) {
        Write-Host "Legacy N-1 process was stopped by the installer (expected for the legacy layout)."
    }
    else {
        Write-Host "Legacy N-1 process kept running; its locked image was replaced without a write-lock error."
        Stop-ProcessTree $legacy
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
    $null = Invoke-Orbit @("daemon", "up")
    Assert-True (Wait-DaemonReady $ReadyTimeoutSeconds) "supervised daemon started by 'orbit daemon up' became reachable within ${ReadyTimeoutSeconds}s"

    $daemon = Get-DaemonProcess
    Assert-True ($null -ne $daemon) "located and verified live daemon process for home $OrbitHome"
    Write-Host "Daemon pid=$($daemon.ProcessId) image=$($daemon.ExecutablePath) cmd=$($daemon.CommandLine)"
    Assert-True (-not (Test-UnderDirectory $daemon.ExecutablePath $InstallDir)) "daemon runs from a runtime OUTSIDE $InstallDir (no installer file lock)"

    $created = Invoke-Orbit @("--json", "terminal", "create", "--title", "orbit-release-smoke", "--cwd", $WorkDir)
    $terminal = $created.Output | ConvertFrom-Json
    $script:TerminalId = [string]$terminal.terminal_id
    Assert-True (-not [string]::IsNullOrWhiteSpace($script:TerminalId)) "created detached PTY terminal $($script:TerminalId)"
    $null = Invoke-Orbit @("terminal", "send-keys", $script:TerminalId, "--text", "echo orbit-smoke-before-upgrade", "--key", "Enter")
    Assert-True (Wait-TerminalText $script:TerminalId "orbit-smoke-before-upgrade") "terminal echoes input before reinstall"

    $shimsBefore = @(Get-ShimProcesses)
    Assert-True ($shimsBefore.Count -gt 0) "found $($shimsBefore.Count) live detached shim process(es)"
    foreach ($shim in $shimsBefore) {
        Write-Host "Shim pid=$($shim.ProcessId) image=$($shim.ExecutablePath)"
        Assert-True (-not (Test-UnderDirectory $shim.ExecutablePath $InstallDir)) "shim $($shim.ProcessId) runs outside $InstallDir"
    }

    Invoke-SilentInstaller -Path $Installer -Label "N ($ExpectedVersion) NSIS reinstall over the live installation"
    Assert-InstalledLayout "live reinstall"

    Assert-True (Test-ProcessAlive ([int]$daemon.ProcessId)) "daemon pid $($daemon.ProcessId) survived the reinstall"
    foreach ($shim in $shimsBefore) {
        Assert-True (Test-ProcessAlive ([int]$shim.ProcessId)) "shim pid $($shim.ProcessId) survived the reinstall"
    }
    Assert-True (Wait-DaemonReady 30) "daemon is still reachable after the reinstall"
    $listed = Invoke-Orbit @("--json", "terminal", "ls")
    Assert-True ($listed.Output.Contains($script:TerminalId)) "terminal $($script:TerminalId) is still listed after the reinstall"
    $null = Invoke-Orbit @("terminal", "send-keys", $script:TerminalId, "--text", "echo orbit-smoke-after-upgrade", "--key", "Enter")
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
# Phase 4 (Mandatory when -MsiInstaller is supplied): MSI install -> upgrade -> uninstall
# --------------------------------------------------------------------------------------------
function Invoke-MsiLifecycleSmoke {
    if ([string]::IsNullOrWhiteSpace($MsiInstaller)) {
        Write-Host "::notice::Skipping MSI lifecycle phase (no -MsiInstaller supplied)."
        return
    }
    Write-Phase "Phase 4 (Mandatory): MSI silent install -> in-place upgrade -> clean uninstall"
    $installLog = Join-Path $DiagnosticsDir "msi-install.log"
    $upgradeLog = Join-Path $DiagnosticsDir "msi-upgrade.log"
    $uninstallLog = Join-Path $DiagnosticsDir "msi-uninstall.log"

    Invoke-MsiExec -ArgumentString ('/i "' + $MsiInstaller + '" /qn /norestart /l*v "' + $installLog + '"') -Label "MSI ($ExpectedVersion) silent install"

    $msiEntries = @(Get-MsiUninstallEntries)
    Assert-True ($msiEntries.Count -gt 0) "MSI install registered an 'Orbit' WindowsInstaller uninstall entry"
    $detectedMsiDir = $MsiInstallDir
    foreach ($entry in $msiEntries) {
        if ($entry.PSObject.Properties["InstallLocation"] -and -not [string]::IsNullOrWhiteSpace([string]$entry.InstallLocation)) {
            $candidate = ([string]$entry.InstallLocation).Trim().TrimEnd('\')
            if (Test-Path -LiteralPath (Join-Path $candidate "orbit-desktop.exe")) {
                $detectedMsiDir = $candidate
                break
            }
        }
    }
    Assert-LayoutAt -TargetDir $detectedMsiDir -Label "MSI fresh install"

    Invoke-MsiExec -ArgumentString ('/i "' + $MsiInstaller + '" REINSTALL=ALL REINSTALLMODE=vomus /qn /norestart /l*v "' + $upgradeLog + '"') -Label "MSI ($ExpectedVersion) in-place upgrade/reinstall"
    Assert-LayoutAt -TargetDir $detectedMsiDir -Label "MSI in-place upgrade"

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
