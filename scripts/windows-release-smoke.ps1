<#
.SYNOPSIS
  Windows release gate: NSIS install -> live daemon + shim -> reinstall over the live install ->
  survival checks -> clean uninstall. Runs in .github/workflows/release.yml (`windows-release-smoke`)
  and blocks `publish-github-release`.

.DESCRIPTION
  Phase 1 (N-1 -> N, legacy lock): when a previous GitHub release ships `Orbit-Windows-x64-setup.exe`,
  install it, keep a process running straight from `%LOCALAPPDATA%\Orbit\orbit.exe` (the legacy
  file-lock layout), then silently install the new build over it. The installer must exit 0 and the
  installed `orbit.exe --version` must report the new version (proving the locked file was replaced).

  Phase 2 (N -> N over a live install): `orbit daemon up`, create a live detached PTY terminal (shim),
  then re-run the installer. It must exit 0 with zero file-write-lock failures, the daemon must keep
  running from a runtime OUTSIDE `%LOCALAPPDATA%\Orbit`, and the same shim processes / terminal must
  survive and stay interactive.

  Phase 3: silent uninstall must remove binaries, shortcuts, and the uninstall registry entry while
  preserving user data in `%USERPROFILE%\.orbit`.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Installer,
    [Parameter(Mandatory = $true)]
    [string]$ExpectedVersion,
    [string]$CliAsset = "",
    [string]$InstallDir = "",
    [string]$DiagnosticsDir = "",
    [string]$Repo = $env:ORBIT_SMOKE_REPO,
    [string]$CurrentTag = $env:ORBIT_SMOKE_TAG,
    [switch]$SkipPreviousRelease,
    [int]$ReadyTimeoutSeconds = 90,
    [int]$InstallerTimeoutSeconds = 300
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if (-not $IsWindows) {
    throw "windows-release-smoke.ps1 must run on Windows."
}

$ExpectedVersion = $ExpectedVersion.Trim().TrimStart("v")
if ([string]::IsNullOrWhiteSpace($InstallDir)) { $InstallDir = Join-Path $env:LOCALAPPDATA "Orbit" }
if ([string]::IsNullOrWhiteSpace($DiagnosticsDir)) { $DiagnosticsDir = Join-Path ([IO.Path]::GetTempPath()) "orbit-release-smoke" }
$TempRoot = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [IO.Path]::GetTempPath() }
$WorkDir = Join-Path $TempRoot "orbit-release-smoke-work"
New-Item -ItemType Directory -Force -Path $WorkDir, $DiagnosticsDir | Out-Null

$Installer = (Resolve-Path -LiteralPath $Installer).Path
$OrbitHome = if ($env:ORBIT_HOME) { $env:ORBIT_HOME } else { Join-Path $env:USERPROFILE ".orbit" }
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

function Test-UnderDirectory([string]$Child, [string]$Parent) {
    if ([string]::IsNullOrWhiteSpace($Child)) { return $false }
    $c = [IO.Path]::GetFullPath($Child).TrimEnd('\') + '\'
    $p = [IO.Path]::GetFullPath($Parent).TrimEnd('\') + '\'
    return $c.StartsWith($p, [StringComparison]::OrdinalIgnoreCase)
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
        try { $proc.Kill() } catch { Write-Host "Failed to kill hung installer: $($_.Exception.Message)" }
        Fail "$Label did not finish within ${InstallerTimeoutSeconds}s (possible hidden file-in-use prompt)"
    }
    $code = $proc.ExitCode
    Assert-True ($code -eq 0) "$Label exited with code 0 (got $code)"
}

function Get-OrbitProcesses {
    return @(Get-CimInstance Win32_Process -Filter "Name = 'orbit.exe'" -ErrorAction SilentlyContinue)
}

function Test-ProcessAlive([int]$ProcessId) {
    return [bool](Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)
}

function Get-DaemonProcess {
    $pidFile = Join-Path $OrbitHome "daemon.pid"
    if (Test-Path -LiteralPath $pidFile) {
        $raw = (Get-Content -LiteralPath $pidFile -Raw).Trim()
        $daemonPid = 0
        if ([int]::TryParse(($raw -split '\s+')[0], [ref]$daemonPid) -and $daemonPid -gt 0) {
            $proc = Get-CimInstance Win32_Process -Filter "ProcessId = $daemonPid" -ErrorAction SilentlyContinue
            if ($proc) { return $proc }
        }
    }
    $candidates = Get-OrbitProcesses | Where-Object {
        $_.CommandLine -match '(?i)\s(daemon|service-run)(\s|$)' -and
        $_.CommandLine -notmatch '(?i)\sdaemon\s+(up|down|status|restart)\b' -and
        $_.CommandLine -notmatch '127\.0\.0\.1:16868'
    }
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

function Get-OrbitShortcuts {
    $dirs = @(
        (Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs"),
        [Environment]::GetFolderPath("Desktop")
    )
    $found = @()
    foreach ($dir in $dirs) {
        if ($dir -and (Test-Path -LiteralPath $dir)) {
            $found += @(Get-ChildItem -LiteralPath $dir -Recurse -Depth 2 -Filter "Orbit.lnk" -ErrorAction SilentlyContinue)
        }
    }
    return $found
}

function Assert-InstalledLayout([string]$Label) {
    Assert-True (Test-Path -LiteralPath $InstalledCli) "${Label}: $InstalledCli exists"
    Assert-True (Test-Path -LiteralPath $InstalledDesktop) "${Label}: $InstalledDesktop exists"
    $ver = Invoke-Orbit @("--version")
    Assert-True ($ver.Output.Contains($ExpectedVersion)) "${Label}: installed orbit.exe reports version $ExpectedVersion"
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
        try { if (-not $proc.HasExited) { $proc.Kill($true) } } catch { Write-Host "cleanup: $($_.Exception.Message)" }
    }
    $script:BackgroundProcesses.Clear()
}

# --------------------------------------------------------------------------------------------
# Phase 1: N-1 -> N upgrade while a legacy `%LOCALAPPDATA%\Orbit\orbit.exe` process holds the lock
# --------------------------------------------------------------------------------------------
function Invoke-PreviousReleaseUpgrade {
    Write-Phase "Phase 1: N-1 -> N upgrade over a live legacy %LOCALAPPDATA%\Orbit\orbit.exe lock"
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
        try { $legacy.Kill($true) } catch { Write-Host "cleanup: $($_.Exception.Message)" }
    }
    return $true
}

# --------------------------------------------------------------------------------------------
# Phase 2: live daemon + shim, reinstall N over the live installation, survival checks
# --------------------------------------------------------------------------------------------
function Invoke-LiveReinstall([bool]$AlreadyInstalled) {
    Write-Phase "Phase 2: live daemon + detached shim, reinstall over the live installation"
    if (-not $AlreadyInstalled) {
        Invoke-SilentInstaller -Path $Installer -Label "N ($ExpectedVersion) fresh NSIS install"
    }
    Assert-InstalledLayout "fresh install"

    $up = Invoke-Orbit @("daemon", "up") -AllowFailure
    $ready = ($up.Code -eq 0) -and (Wait-DaemonReady $ReadyTimeoutSeconds)
    if (-not $ready) {
        # GitHub-hosted runners may not start interactive-token Task Scheduler tasks. Fall back to a
        # detached daemon running from a runtime copy outside the install dir (the migrated layout).
        Write-Host "::warning::'orbit daemon up' did not produce a reachable daemon on this runner (exit $($up.Code)); falling back to a detached runtime daemon outside $InstallDir."
        $runtimeDir = Join-Path $WorkDir "runtime"
        New-Item -ItemType Directory -Force -Path $runtimeDir | Out-Null
        $runtimeExe = Join-Path $runtimeDir "orbit.exe"
        $source = if ($CliAsset -and (Test-Path -LiteralPath $CliAsset)) { $CliAsset } else { $InstalledCli }
        Copy-Item -LiteralPath $source -Destination $runtimeExe -Force
        $null = Start-DetachedProcess -Exe $runtimeExe -Arguments @("daemon")
        Assert-True (Wait-DaemonReady $ReadyTimeoutSeconds) "fallback runtime daemon became reachable"
    }

    $daemon = Get-DaemonProcess
    Assert-True ($null -ne $daemon) "located the live daemon process"
    Write-Host "Daemon pid=$($daemon.ProcessId) image=$($daemon.ExecutablePath)"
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
# Phase 3: clean uninstall
# --------------------------------------------------------------------------------------------
function Invoke-CleanUninstall {
    Write-Phase "Phase 3: clean silent uninstall"
    Stop-SmokeProcesses
    $uninstaller = Join-Path $InstallDir "uninstall.exe"
    Assert-True (Test-Path -LiteralPath $uninstaller) "uninstaller exists at $uninstaller"
    Assert-True ((Get-UninstallEntries).Count -gt 0) "uninstall registry entry exists before uninstall"

    Invoke-SilentInstaller -Path $uninstaller -Label "NSIS silent uninstall"
    # The NSIS uninstaller re-launches itself from %TEMP%; wait for the files to disappear.
    $deadline = (Get-Date).AddSeconds(120)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-Path -LiteralPath $InstalledCli) -and -not (Test-Path -LiteralPath $InstalledDesktop) -and
            (Get-UninstallEntries).Count -eq 0) { break }
        Start-Sleep -Seconds 2
    }
    Assert-True (-not (Test-Path -LiteralPath $InstalledCli)) "uninstall removed $InstalledCli"
    Assert-True (-not (Test-Path -LiteralPath $InstalledDesktop)) "uninstall removed $InstalledDesktop"
    Assert-True ((Get-UninstallEntries).Count -eq 0) "uninstall removed the 'Orbit' uninstall registry entry"
    Assert-True ((Get-OrbitShortcuts).Count -eq 0) "uninstall removed Orbit Start Menu / Desktop shortcuts"
    Assert-True (Test-Path -LiteralPath $OrbitHome) "user data in $OrbitHome is preserved after uninstall"
}

$succeeded = $false
try {
    Write-Host "Installer:        $Installer"
    Write-Host "Expected version: $ExpectedVersion"
    Write-Host "Install dir:      $InstallDir"
    Write-Host "Orbit home:       $OrbitHome"
    $upgraded = Invoke-PreviousReleaseUpgrade
    Invoke-LiveReinstall -AlreadyInstalled $upgraded
    Invoke-CleanUninstall
    $succeeded = $true
}
finally {
    if (-not $succeeded) { Save-Diagnostics }
    Stop-SmokeProcesses
}

Write-Host ""
Write-Host "[windows-release-smoke] PASS: install, live daemon/shim reinstall survival, and clean uninstall verified for $ExpectedVersion."
exit 0
