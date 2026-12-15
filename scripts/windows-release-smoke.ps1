<#
.SYNOPSIS
  Windows release gate: NSIS install -> live daemon + shim -> reinstall over the live install ->
  survival checks -> clean NSIS uninstall -> MSI install/upgrade/uninstall smoke.
  Runs in .github/workflows/release.yml (`windows-release-smoke`) and blocks `publish-github-release`.

.DESCRIPTION
  Phase 1 (Conditional N-1 -> N, legacy lock & live upgrade): fails fast on missing `gh`/repo,
  auth/network errors, pagination errors, or repository 404, and skips ONLY after paginated GitHub
  Releases enumeration (`per_page=100&page=1..N`) exhausts all pages and confirms zero prior releases
  ship `Orbit-Windows-x64-setup.exe`. When a prior release IS
  available, installs it, holds a legacy `%LOCALAPPDATA%\Orbit\orbit.exe` image lock, requires
  supervised `daemon up`, `/healthz` identity, live daemon verification (allowing legacy numeric
  `daemon.pid` in N-1 only), detached PTY terminal creation/interaction, positive SHA-256 socket
  shim identification (`p_<16hex>.sock`), then silently upgrades to N and asserts version N-1 -> N,
  zero lock failures, daemon + shim PID/CreationEpoch/socket survival, and supervisor migration.

  Phase 2 (Mandatory N -> N over a live install): requires `orbit daemon up` supervisor setup and
  readiness to succeed (no detached fallback), mandates timestamped `pid:start_time` in `daemon.pid`
  verified to exact UTC epoch (<= 1s) against `Win32_Process.CreationDate`, `/healthz` `host_id`
  identity, and registered scheduled task XML matching current user SID, exact daemon role,
  canonical `$OrbitHome`, enabled/running state, and exact normalized executable equality with the
  live daemon outside `%LOCALAPPDATA%\Orbit`; creates a live detached PTY terminal, matches its
  exact `p_<sha256[0..8]>.sock` shim, re-runs the installer, and asserts exit code 0, daemon/shim
  PID + CreationEpoch + socket survival, and terminal continuity.

  Phase 3 (Mandatory NSIS clean uninstall): silent uninstall must remove binaries, shortcuts, and
  the uninstall registry entry while preserving user data in `%USERPROFILE%\.orbit`.

  Phase 4 (Mandatory MSI install -> upgrade -> uninstall when `-MsiInstaller` is provided):
  when a prior release ships a distinct older `Orbit-Windows-x64.msi`, exercises a real N-1 -> N
  MSI upgrade; otherwise verifies clean N MSI install -> repair/reinstall, `WindowsInstaller=1`
  registry & layout/version checks, and clean MSI uninstall while preserving `%USERPROFILE%\.orbit`.
#>
[CmdletBinding(DefaultParameterSetName = "Run")]
param(
    [Parameter(ParameterSetName = "Run", Mandatory = $true)]
    [string]$Installer = "",
    [Parameter(ParameterSetName = "Run", Mandatory = $true)]
    [string]$ExpectedVersion = "",
    [string]$MsiInstaller = "",
    [string]$CliAsset = "",
    [string]$InstallDir = "",
    [string]$MsiInstallDir = "",
    [string]$DiagnosticsDir = "",
    [string]$Repo = $env:ORBIT_SMOKE_REPO,
    [string]$CurrentTag = $env:ORBIT_SMOKE_TAG,
    [switch]$SkipPreviousRelease,
    [int]$ReadyTimeoutSeconds = 90,
    [int]$InstallerTimeoutSeconds = 300,
    [Parameter(ParameterSetName = "SelfTest", Mandatory = $true)]
    [switch]$SelfTest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if (-not $SelfTest) {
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
}
$OrbitHome = if ($env:ORBIT_HOME) { $env:ORBIT_HOME } elseif ($env:USERPROFILE) { Join-Path $env:USERPROFILE ".orbit" } else { "" }
$DefaultOrbitHome = if ($env:USERPROFILE) { Join-Path $env:USERPROFILE ".orbit" } else { "" }
$InstalledCli = if ($InstallDir) { Join-Path $InstallDir "orbit.exe" } else { "" }
$InstalledDesktop = if ($InstallDir) { Join-Path $InstallDir "orbit-desktop.exe" } else { "" }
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

function Test-ExactOrbitCliVersion([string]$RawOutput, [string]$ExpectedVersion) {
    return ($RawOutput.Trim() -match ('(?i)^orbit\s+' + [regex]::Escape($ExpectedVersion) + '$'))
}

function Normalize-WindowsPath([string]$RawPath) {
    if ([string]::IsNullOrWhiteSpace($RawPath)) { return "" }
    $trimmed = $RawPath.Trim().Trim('"').Trim("'")
    if ($trimmed.StartsWith('\\?\UNC\', [StringComparison]::OrdinalIgnoreCase)) {
        $trimmed = '\\' + $trimmed.Substring(8)
    }
    elseif ($trimmed.StartsWith('\\?\')) {
        $trimmed = $trimmed.Substring(4)
    }
    try {
        $full = [IO.Path]::GetFullPath($trimmed).TrimEnd('\')
        if ($full.Length -eq 2 -and $full[1] -eq ':') { return $full + '\' }
        return $full
    }
    catch {
        $fallback = $trimmed.Replace('/', '\').TrimEnd('\')
        if ($fallback.Length -eq 2 -and $fallback[1] -eq ':') { return $fallback + '\' }
        return $fallback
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

function Split-OrbitWindowsCommandLine([string]$CommandLine) {
    $tokens = New-Object System.Collections.Generic.List[string]
    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return @() }
    $len = $CommandLine.Length
    $i = 0
    while ($i -lt $len) {
        while ($i -lt $len -and [char]::IsWhiteSpace($CommandLine[$i])) { $i++ }
        if ($i -ge $len) { break }
        $sb = New-Object System.Text.StringBuilder
        $inQuotes = $false
        while ($i -lt $len) {
            $c = $CommandLine[$i]
            if (-not $inQuotes -and [char]::IsWhiteSpace($c)) { break }
            if ($c -eq '\') {
                $slashes = 0
                while ($i -lt $len -and $CommandLine[$i] -eq '\') {
                    $slashes++
                    $i++
                }
                if ($i -lt $len -and $CommandLine[$i] -eq '"') {
                    $half = [int][Math]::Floor($slashes / 2)
                    if ($half -gt 0) { [void]$sb.Append([char]'\', $half) }
                    if (($slashes % 2) -eq 1) {
                        [void]$sb.Append('"')
                    }
                    else {
                        $inQuotes = -not $inQuotes
                    }
                    $i++
                }
                else {
                    [void]$sb.Append([char]'\', $slashes)
                }
            }
            elseif ($c -eq '"') {
                $inQuotes = -not $inQuotes
                $i++
            }
            else {
                [void]$sb.Append($c)
                $i++
            }
        }
        $tokens.Add($sb.ToString())
    }
    return @($tokens.ToArray())
}

function Get-OrbitTokenBasenameLower([string]$Token) {
    if ([string]::IsNullOrWhiteSpace($Token)) { return "" }
    $trimmed = $Token.Trim().Trim('"')
    $idx = $trimmed.LastIndexOfAny([char[]]@('\', '/'))
    if ($idx -ge 0) { return $trimmed.Substring($idx + 1).ToLowerInvariant() }
    return $trimmed.ToLowerInvariant()
}

function Test-OrbitDaemonExecutionCommand([string]$Text) {
    # Exact token-based CLI grammar matching `crates/orbit-cli/src/service/windows.rs:daemon_execution`.
    # Rejects all management subcommands (`up`, `down`, `status`, `restart`, `windows-lifecycle`, etc.)
    # regardless of intervening global flags (e.g. `orbit daemon --json status`).
    $tokens = @(Split-OrbitWindowsCommandLine $Text)
    if ($tokens.Count -eq 0) { return $false }
    $i = 0
    $firstBase = Get-OrbitTokenBasenameLower $tokens[0]
    if ($firstBase -eq 'conhost.exe' -or $firstBase -eq 'conhost') {
        $i++
        if ($i -ge $tokens.Count -or -not $tokens[$i].Equals('--headless', [StringComparison]::OrdinalIgnoreCase)) { return $false }
        $i++
        if ($i -ge $tokens.Count) { return $false }
        $wrappedBase = Get-OrbitTokenBasenameLower $tokens[$i]
        if ($wrappedBase -ne 'orbit.exe' -and $wrappedBase -ne 'orbit') { return $false }
        $i++
    }
    elseif ($firstBase -eq 'orbit.exe' -or $firstBase -eq 'orbit') {
        $i++
        if ($i -lt $tokens.Count -and $tokens[$i].Equals('--headless', [StringComparison]::OrdinalIgnoreCase)) {
            $i++
            if ($i -ge $tokens.Count) { return $false }
            $wrappedBase = Get-OrbitTokenBasenameLower $tokens[$i]
            if ($wrappedBase -ne 'orbit.exe' -and $wrappedBase -ne 'orbit') { return $false }
            $i++
        }
    }
    elseif ($tokens[0].Equals('--headless', [StringComparison]::OrdinalIgnoreCase)) {
        $i++
        if ($i -ge $tokens.Count) { return $false }
        $wrappedBase = Get-OrbitTokenBasenameLower $tokens[$i]
        if ($wrappedBase -ne 'orbit.exe' -and $wrappedBase -ne 'orbit') { return $false }
        $i++
    }

    $daemon = $false
    $service = $false
    while ($i -lt $tokens.Count) {
        $flag = $tokens[$i]
        $i++
        if ($flag -ceq '--home' -or $flag -ceq '--server') {
            if ($i -ge $tokens.Count) { return $false }
            $i++
        }
        elseif ($flag -ceq '--json' -or $flag -ceq '--via-relay') {
            continue
        }
        elseif ($flag.StartsWith('--home=') -or $flag.StartsWith('--server=')) {
            continue
        }
        elseif ($flag -ceq 'service-run' -and -not $service -and -not $daemon) {
            $service = $true
        }
        elseif ($flag -ceq 'daemon' -and -not $daemon) {
            $daemon = $true
        }
        elseif ($daemon -and -not $service -and ($flag -ceq '--listen' -or $flag -ceq '--serve-web' -or $flag -ceq '--relay')) {
            if ($i -ge $tokens.Count) { return $false }
            $i++
        }
        elseif ($daemon -and -not $service -and ($flag.StartsWith('--listen=') -or $flag.StartsWith('--serve-web=') -or $flag.StartsWith('--relay='))) {
            continue
        }
        else {
            return $false
        }
    }
    return $daemon
}

function Test-DaemonProcessMatchesHome($Proc, [string]$ExpectedHome) {
    if ($null -eq $Proc) { return $false }
    $exe = [string]$Proc.ExecutablePath
    if ([string]::IsNullOrWhiteSpace($exe) -or -not $exe.EndsWith("\orbit.exe", [StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    $cmd = [string]$Proc.CommandLine
    if (-not (Test-OrbitDaemonExecutionCommand $cmd)) { return $false }

    $expectedNorm = Normalize-WindowsPath $ExpectedHome
    $defaultNorm = Normalize-WindowsPath $DefaultOrbitHome
    $homeMatch = [regex]::Match($cmd, '(?i)(?:^|\s)--home(?:=|\s+)(?:"([^"]+)"|''([^'']+)''|(\S+))')
    if ($homeMatch.Success) {
        $actualHome = if ($homeMatch.Groups[1].Success) { $homeMatch.Groups[1].Value } elseif ($homeMatch.Groups[2].Success) { $homeMatch.Groups[2].Value } else { $homeMatch.Groups[3].Value }
        return (Normalize-WindowsPath $actualHome).Equals($expectedNorm, [StringComparison]::OrdinalIgnoreCase)
    }
    return $expectedNorm.Equals($defaultNorm, [StringComparison]::OrdinalIgnoreCase)
}

function Get-ProcessCreationUnixSeconds($Proc) {
    if ($null -eq $Proc -or $null -eq $Proc.CreationDate) { return $null }
    try {
        $dt = [DateTime]$Proc.CreationDate
        return [DateTimeOffset]::new($dt.ToUniversalTime()).ToUnixTimeSeconds()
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

function Get-DaemonProcess([string]$TargetHome = $OrbitHome, [switch]$AllowLegacyNumericPid) {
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
    if ($null -eq $parsed.StartTime -and -not $AllowLegacyNumericPid) {
        Write-Host "Get-DaemonProcess: daemon.pid '$raw' missing required StartTime epoch timestamp"
        return $null
    }
    $proc = Get-CimInstance Win32_Process -Filter "ProcessId = $($parsed.Pid)" -ErrorAction SilentlyContinue
    if ($null -eq $proc) {
        Write-Host "Get-DaemonProcess: PID $($parsed.Pid) from daemon.pid is not running"
        return $null
    }
    if (-not (Test-DaemonProcessMatchesHome -Proc $proc -ExpectedHome $TargetHome)) {
        Write-Host "Get-DaemonProcess: PID $($parsed.Pid) does not match expected daemon role & home $TargetHome (cmd=$($proc.CommandLine))"
        return $null
    }
    $procStartSec = Get-ProcessCreationUnixSeconds $proc
    if ($null -eq $procStartSec) {
        Write-Host "Get-DaemonProcess: could not read UTC CreationDate for PID $($parsed.Pid)"
        return $null
    }
    if ($null -ne $parsed.StartTime) {
        $deltaSec = [Math]::Abs([int64]$procStartSec - [int64]$parsed.StartTime)
        if ($deltaSec -gt 1) {
            Write-Host "Get-DaemonProcess: PID $($parsed.Pid) UTC CreationDate ($procStartSec) disagrees with daemon.pid StartTime ($($parsed.StartTime)) by ${deltaSec}s (max allowed: 1s)"
            return $null
        }
    }
    return [pscustomobject]@{
        ProcessId = [int]$proc.ProcessId
        CreationEpoch = [int64]$procStartSec
        RecordedStartTime = $parsed.StartTime
        ExecutablePath = [string]$proc.ExecutablePath
        CommandLine = [string]$proc.CommandLine
    }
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
    Assert-True (-not [string]::IsNullOrWhiteSpace($listenAddr)) "daemon status reports non-empty listen_addr ($listenAddr)"
    $health = Invoke-RestMethod -Uri "http://$listenAddr/healthz" -TimeoutSec 10
    Assert-True ([string]$health.status -eq "ok") "daemon /healthz reports status=ok"
    Assert-True ([string]$health.host_id -eq $actualHostId) "daemon /healthz host_id ($($health.host_id)) matches daemon status host_id ($actualHostId)"
    return $status
}

function Get-Sha256ShortHex([string]$Value) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Value)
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

function Get-OrbitHomeHash([string]$TargetHome) {
    return Get-Sha256ShortHex ((Normalize-WindowsPath $TargetHome).ToLowerInvariant())
}

function Get-TerminalShimSocketPath([string]$TerminalId, [string]$TargetHome) {
    # Matches `AgentOrchestrator::shim_socket_path("p", &term_id)` in
    # `crates/orbit-daemon/src/manager/driver_supervisor.rs` + `orbit_shim::resolve_private_shim_socket_path`.
    $shortId = Get-Sha256ShortHex $TerminalId
    $shimsDir = Join-Path (Normalize-WindowsPath $TargetHome) "shims"
    return Normalize-WindowsPath (Join-Path $shimsDir "p_${shortId}.sock")
}

function Extract-ShimSocketPath([string]$CommandLine) {
    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return $null }
    if ($CommandLine -notmatch '(?i)(?:^|\s)shim(?:\s|$)') { return $null }
    $sockMatch = [regex]::Match($CommandLine, '(?i)(?:^|\s)--socket(?:=|\s+)(?:"([^"]+)"|''([^'']+)''|(\S+))')
    if (-not $sockMatch.Success) { return $null }
    $rawSock = if ($sockMatch.Groups[1].Success) { $sockMatch.Groups[1].Value } elseif ($sockMatch.Groups[2].Success) { $sockMatch.Groups[2].Value } else { $sockMatch.Groups[3].Value }
    if ([string]::IsNullOrWhiteSpace($rawSock)) { return $null }
    return Normalize-WindowsPath $rawSock
}

function Assert-RegisteredSupervisor(
    [string]$TargetHome,
    [string]$ForbiddenInstallDir,
    [string]$Label,
    [string]$ExpectedDaemonExe = "",
    [switch]$RequireRunning
) {
    $expectedNorm = Normalize-WindowsPath $TargetHome
    $defaultNorm = Normalize-WindowsPath $DefaultOrbitHome
    $expectedHash = Get-OrbitHomeHash $TargetHome
    $currentSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    Assert-True (-not [string]::IsNullOrWhiteSpace($currentSid)) "${Label}: resolved current user SID ($currentSid)"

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
    $matchedPrincipalSid = $null
    foreach ($tn in $taskNames) {
        $xmlRaw = (& schtasks.exe /Query /TN $tn /XML 2>$null) -join "`n"
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($xmlRaw)) { continue }
        $decoded = $xmlRaw.Replace('&quot;', '"').Replace('&apos;', "'").Replace('&amp;', '&')

        $principalBlock = [regex]::Match($decoded, '(?is)<Principals\b[^>]*>.*?</Principals>')
        if (-not $principalBlock.Success) { continue }
        $userIdMatch = [regex]::Match($principalBlock.Value, '(?is)<UserId>\s*([^<]+?)\s*</UserId>')
        if (-not $userIdMatch.Success) { continue }
        $taskUserId = $userIdMatch.Groups[1].Value.Trim()
        if (-not $taskUserId.Equals($currentSid, [StringComparison]::OrdinalIgnoreCase)) { continue }

        $settingsBlock = [regex]::Match($decoded, '(?is)<Settings\b[^>]*>.*?</Settings>')
        if ($settingsBlock.Success -and $settingsBlock.Value -match '(?is)<Enabled>\s*false\s*</Enabled>') {
            continue
        }

        $cmdMatch = [regex]::Match($decoded, '(?is)<Command>\s*([^<]+?)\s*</Command>')
        if (-not $cmdMatch.Success) { continue }
        $cmdVal = $cmdMatch.Groups[1].Value.Trim().Trim('"')
        $argsMatch = [regex]::Match($decoded, '(?is)<Arguments>\s*([^<]*?)\s*</Arguments>')
        $argsVal = if ($argsMatch.Success) { $argsMatch.Groups[1].Value.Trim() } else { "" }

        $resolvedExe = $cmdVal
        $orbitArgs = $argsVal
        if ($cmdVal -match '(?i)(?:^|\\)conhost\.exe$') {
            $exeMatch = [regex]::Match($argsVal, '(?i)^\s*--headless\s+(?:"([^"]+)"|(\S+))(?:\s+(.*))?$')
            if (-not $exeMatch.Success) { continue }
            $resolvedExe = if ($exeMatch.Groups[1].Success) { $exeMatch.Groups[1].Value } else { $exeMatch.Groups[2].Value }
            $orbitArgs = if ($exeMatch.Groups[3].Success) { $exeMatch.Groups[3].Value } else { "" }
        }
        $expandedExe = Normalize-WindowsPath ([Environment]::ExpandEnvironmentVariables($resolvedExe))
        if (-not $expandedExe.EndsWith("\orbit.exe", [StringComparison]::OrdinalIgnoreCase)) { continue }

        # Verify exact daemon execution role (excluding management subcommands like `daemon --json status` or `daemon up/down/status`).
        if (-not (Test-OrbitDaemonExecutionCommand $orbitArgs)) { continue }

        $homeMatch = [regex]::Match($orbitArgs, '(?i)(?:^|\s)--home(?:=|\s+)(?:"([^"]+)"|''([^'']+)''|(\S+))')
        $belongsToHome = $false
        if ($homeMatch.Success) {
            $taskHome = if ($homeMatch.Groups[1].Success) { $homeMatch.Groups[1].Value } elseif ($homeMatch.Groups[2].Success) { $homeMatch.Groups[2].Value } else { $homeMatch.Groups[3].Value }
            $belongsToHome = (Normalize-WindowsPath $taskHome).Equals($expectedNorm, [StringComparison]::OrdinalIgnoreCase)
        }
        elseif ($tn -match '(?i)^Orbit-Daemon-(S-[0-9-]+)-([0-9a-f]{16})$') {
            $belongsToHome = $Matches[1].Equals($currentSid, [StringComparison]::OrdinalIgnoreCase) -and ($Matches[2].ToLowerInvariant() -eq $expectedHash)
        }
        else {
            $belongsToHome = $expectedNorm.Equals($defaultNorm, [StringComparison]::OrdinalIgnoreCase)
        }
        if (-not $belongsToHome) { continue }

        $matchedTask = $tn
        $matchedExe = $expandedExe
        $matchedPrincipalSid = $taskUserId
        break
    }
    Assert-True (-not [string]::IsNullOrWhiteSpace($matchedTask)) "${Label}: found registered scheduled task matching SID $currentSid, daemon role, and home $TargetHome"
    Assert-True ($matchedPrincipalSid.Equals($currentSid, [StringComparison]::OrdinalIgnoreCase)) "${Label}: scheduled task $matchedTask Principal UserId ($matchedPrincipalSid) matches current user SID ($currentSid)"
    Assert-True (-not [string]::IsNullOrWhiteSpace($matchedExe) -and (Test-Path -LiteralPath $matchedExe)) "${Label}: scheduled task $matchedTask executable exists ($matchedExe)"
    Assert-True (-not (Test-UnderDirectory $matchedExe $ForbiddenInstallDir)) "${Label}: scheduled task $matchedTask points to independent runtime outside $ForbiddenInstallDir ($matchedExe)"

    if (-not [string]::IsNullOrWhiteSpace($ExpectedDaemonExe)) {
        $expectedExeNorm = Normalize-WindowsPath $ExpectedDaemonExe
        Assert-True ($matchedExe.Equals($expectedExeNorm, [StringComparison]::OrdinalIgnoreCase)) "${Label}: scheduled task $matchedTask executable ($matchedExe) equals live daemon ExecutablePath ($expectedExeNorm)"
    }

    # Verify enabled & runtime state via Task Scheduler COM API (locale-independent: 3=Ready, 4=Running).
    $schedSvc = New-Object -ComObject Schedule.Service
    $schedSvc.Connect()
    $comTask = $schedSvc.GetFolder('\').GetTask($matchedTask)
    Assert-True ($null -ne $comTask) "${Label}: Schedule.Service resolved task $matchedTask"
    Assert-True ([bool]$comTask.Enabled) "${Label}: scheduled task $matchedTask is enabled"
    $taskState = [int]$comTask.State
    if ($RequireRunning) {
        $waitEnd = (Get-Date).AddSeconds(5)
        while ($taskState -ne 4 -and (Get-Date) -lt $waitEnd) {
            Start-Sleep -Milliseconds 250
            $comTask = $schedSvc.GetFolder('\').GetTask($matchedTask)
            $taskState = [int]$comTask.State
        }
        Assert-True ($taskState -eq 4) "${Label}: scheduled task $matchedTask is Running (state=$taskState, expected 4)"
    }
    else {
        Assert-True ($taskState -eq 3 -or $taskState -eq 4) "${Label}: scheduled task $matchedTask is Ready or Running (state=$taskState)"
    }
}

function Get-SmokeShimProcesses([string]$TerminalId, [string]$TargetHome = $OrbitHome) {
    if ([string]::IsNullOrWhiteSpace($TerminalId) -or [string]::IsNullOrWhiteSpace($TargetHome)) {
        return @()
    }
    $expectedSock = Get-TerminalShimSocketPath -TerminalId $TerminalId -TargetHome $TargetHome
    $matches = @()
    foreach ($proc in @(Get-OrbitProcesses)) {
        $exe = [string]$proc.ExecutablePath
        if ([string]::IsNullOrWhiteSpace($exe) -or -not $exe.EndsWith("\orbit.exe", [StringComparison]::OrdinalIgnoreCase)) {
            continue
        }
        $actualSock = Extract-ShimSocketPath ([string]$proc.CommandLine)
        if ([string]::IsNullOrWhiteSpace($actualSock)) { continue }
        if (-not $actualSock.Equals($expectedSock, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $epoch = Get-ProcessCreationUnixSeconds $proc
        if ($null -eq $epoch) { continue }
        $matches += [pscustomobject]@{
            ProcessId = [int]$proc.ProcessId
            CreationEpoch = [int64]$epoch
            SocketPath = $actualSock
            ExecutablePath = $exe
            CommandLine = [string]$proc.CommandLine
        }
    }
    return @($matches)
}

function Assert-SurvivingShim($RecordedShim, [string]$Label) {
    $proc = Get-CimInstance Win32_Process -Filter "ProcessId = $($RecordedShim.ProcessId)" -ErrorAction SilentlyContinue
    Assert-True ($null -ne $proc) "${Label}: shim pid $($RecordedShim.ProcessId) is still running"
    $exe = [string]$proc.ExecutablePath
    Assert-True (-not [string]::IsNullOrWhiteSpace($exe) -and $exe.EndsWith("\orbit.exe", [StringComparison]::OrdinalIgnoreCase)) "${Label}: surviving shim pid $($RecordedShim.ProcessId) executable is orbit.exe ($exe)"
    $afterEpoch = Get-ProcessCreationUnixSeconds $proc
    Assert-True ($null -ne $afterEpoch -and ([Math]::Abs([int64]$afterEpoch - [int64]$RecordedShim.CreationEpoch) -le 1)) "${Label}: surviving shim pid $($RecordedShim.ProcessId) creation epoch ($afterEpoch) matches pre-upgrade epoch ($($RecordedShim.CreationEpoch))"
    $afterSock = Extract-ShimSocketPath ([string]$proc.CommandLine)
    Assert-True (-not [string]::IsNullOrWhiteSpace($afterSock) -and $afterSock.Equals($RecordedShim.SocketPath, [StringComparison]::OrdinalIgnoreCase)) "${Label}: surviving shim pid $($RecordedShim.ProcessId) socket path ($afterSock) matches expected $($RecordedShim.SocketPath)"
}

function Find-PreviousReleaseInList(
    [object[]]$Releases,
    [string]$AssetName,
    [string]$TargetVersion,
    [string]$SkipTag = ""
) {
    foreach ($rel in @($Releases)) {
        if ($null -eq $rel) { continue }
        if ($rel.draft) { continue }
        $tag = [string]$rel.tag_name
        if ([string]::IsNullOrWhiteSpace($tag)) { continue }
        $ver = $tag.Trim().TrimStart('v', 'V')
        if ($SkipTag -and $tag -eq $SkipTag) { continue }
        if ((Compare-SemVer $ver $TargetVersion) -ge 0) { continue }
        $assets = if ($null -eq $rel.assets) { @() } else { @($rel.assets | Where-Object { $null -ne $_ }) }
        $matchingAsset = @($assets | Where-Object { [string]$_.name -eq $AssetName })
        if ($matchingAsset.Count -gt 0) {
            return $rel
        }
    }
    return $null
}

function Find-PreviousReleaseAssetPaginated(
    [scriptblock]$FetchPage,
    [string]$AssetName,
    [string]$TargetVersion,
    [string]$SkipTag = "",
    [int]$PerPage = 100
) {
    $page = 1
    $totalReleases = 0
    while ($true) {
        $rawPage = & $FetchPage $page $PerPage
        $releases = @($rawPage | Where-Object { $null -ne $_ })
        if ($releases.Count -eq 0) {
            return [pscustomobject]@{
                Selected = $null
                PagesScanned = $page
                TotalReleases = $totalReleases
            }
        }
        $totalReleases += $releases.Count
        $hit = Find-PreviousReleaseInList -Releases $releases -AssetName $AssetName -TargetVersion $TargetVersion -SkipTag $SkipTag
        if ($null -ne $hit) {
            return [pscustomobject]@{
                Selected = $hit
                PagesScanned = $page
                TotalReleases = $totalReleases
            }
        }
        if ($releases.Count -lt $PerPage) {
            return [pscustomobject]@{
                Selected = $null
                PagesScanned = $page
                TotalReleases = $totalReleases
            }
        }
        $page += 1
    }
}

function Resolve-PreviousReleaseAsset([string]$AssetName, [string]$DownloadSubdir) {
    if ($SkipPreviousRelease) {
        Write-Host "::notice::Skipping previous release lookup for $AssetName (-SkipPreviousRelease)."
        return $null
    }
    if ([string]::IsNullOrWhiteSpace($Repo)) {
        Fail "Cannot resolve prior release asset ${AssetName}: -Repo / ORBIT_SMOKE_REPO is required for mandatory release runs."
    }
    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
        Fail "Cannot resolve prior release asset ${AssetName}: required 'gh' CLI is not installed or missing from PATH."
    }

    $fetchPage = {
        param([int]$PageNum, [int]$PageSize)
        $apiOut = & gh api "repos/$Repo/releases?per_page=$PageSize&page=$PageNum" 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            # Never skip on missing auth, network errors, pagination errors, or repository-level 404;
            # only an exhausted paginated GitHub Releases lookup can confirm zero applicable prior releases exist.
            Fail "GitHub Releases lookup failed for ${Repo} (page $PageNum) while resolving ${AssetName} (exit $LASTEXITCODE): $($apiOut.Trim())"
        }
        try {
            $parsed = $apiOut | ConvertFrom-Json
            if ($null -eq $parsed) { return @() }
            return @($parsed | Where-Object { $null -ne $_ })
        }
        catch {
            Fail "Failed to parse GitHub Releases JSON for ${Repo} (page $PageNum): $($_.Exception.Message)"
        }
    }

    $discovery = Find-PreviousReleaseAssetPaginated `
        -FetchPage $fetchPage `
        -AssetName $AssetName `
        -TargetVersion $ExpectedVersion `
        -SkipTag $CurrentTag `
        -PerPage 100

    if ($discovery.TotalReleases -eq 0) {
        Write-Host "::notice::Confirmed via GitHub Releases API that $Repo has zero published releases; skipping N-1 check for $AssetName."
        return $null
    }
    $selected = $discovery.Selected
    if ($null -eq $selected) {
        Write-Host "::notice::Confirmed across $($discovery.PagesScanned) page(s) ($($discovery.TotalReleases) releases) via GitHub Releases API that zero prior releases older than $ExpectedVersion in $Repo publish $AssetName; skipping N-1 check."
        return $null
    }
    $prevTag = [string]$selected.tag_name
    $prevVer = $prevTag.Trim().TrimStart('v', 'V')
    $prevDir = Join-Path $WorkDir $DownloadSubdir
    New-Item -ItemType Directory -Force -Path $prevDir | Out-Null
    $dlOut = & gh release download $prevTag --repo $Repo --pattern $AssetName --dir $prevDir --clobber 2>&1 | Out-String
    $assetPath = Join-Path $prevDir $AssetName
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $assetPath)) {
        Fail "Failed to download confirmed asset $AssetName from prior release ${prevTag}: $($dlOut.Trim())"
    }
    Write-Host "[ok] Downloaded prior release asset $AssetName ($prevTag from page $($discovery.PagesScanned) -> $assetPath)"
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

function Parse-TerminalCapturedJson([string]$RawOutput) {
    if ([string]::IsNullOrWhiteSpace($RawOutput)) {
        return $null
    }
    try {
        $parsed = $RawOutput | ConvertFrom-Json
        if ($null -ne $parsed -and $parsed.PSObject.Properties["text"] -and ($parsed.text -is [string])) {
            return [string]$parsed.text
        }
    }
    catch {}
    return $null
}

function Get-TerminalCapturedText([string]$TerminalId) {
    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $raw = (& $InstalledCli --home $OrbitHome --json terminal capture $TerminalId --lines 200 2>&1 | ForEach-Object { "$_" }) -join "`n"
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prevEap
    }
    if ($code -ne 0) {
        return $null
    }
    return (Parse-TerminalCapturedJson $raw)
}

function Wait-TerminalOutput([string]$TerminalId, [int]$TimeoutSeconds = 15) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $text = Get-TerminalCapturedText $TerminalId
        if (-not [string]::IsNullOrWhiteSpace($text)) { return $true }
        Start-Sleep -Seconds 1
    }
    return $false
}

function Wait-TerminalText([string]$TerminalId, [string]$Needle, [int]$TimeoutSeconds = 45) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $text = Get-TerminalCapturedText $TerminalId
        if ($null -ne $text -and $text.Contains($Needle)) { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Send-AndWaitTerminalEcho(
    [string]$TerminalId,
    [string]$Token,
    [int]$TimeoutSeconds = 45,
    [switch]$AllowLegacyConPtyDsrUnblock
) {
    if ($AllowLegacyConPtyDsrUnblock) {
        # Prior releases before `orbit-shim`'s ConPTY startup DSR responder wait for a CPR reply
        # (`\x1b[1;1R`) before rendering headless PTY output. Only send it if the N-1 terminal
        # stays blank, so future N-1 releases that self-unblock are exercised unmodified.
        if (-not (Wait-TerminalOutput $TerminalId 3)) {
            $cpr = "$([char]27)[1;1R"
            $null = Invoke-Orbit @("--home", $OrbitHome, "terminal", "send-keys", $TerminalId, "--text", $cpr)
            $null = Wait-TerminalOutput $TerminalId 12
        }
    }
    else {
        # Target release N MUST emit initial shell output autonomously without any client CPR.
        Assert-True (Wait-TerminalOutput $TerminalId 20) "headless terminal $TerminalId emitted initial shell output without client CPR"
    }

    $null = Invoke-Orbit @("--home", $OrbitHome, "terminal", "send-keys", $TerminalId, "--text", "echo $Token", "--key", "Enter")
    if (Wait-TerminalText $TerminalId $Token 15) {
        return $true
    }
    # Cold Windows PowerShell / PSReadLine startup can swallow keys sent right as the prompt renders;
    # re-send once and wait for the remaining timeout budget.
    $null = Invoke-Orbit @("--home", $OrbitHome, "terminal", "send-keys", $TerminalId, "--text", "echo $Token", "--key", "Enter")
    return (Wait-TerminalText $TerminalId $Token ([Math]::Max(15, $TimeoutSeconds - 15)))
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
    Assert-True (Test-ExactOrbitCliVersion $ver.Output $ExpectedVersion) "${Label}: installed orbit.exe reports version $ExpectedVersion"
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
            if ($script:TerminalId) {
                & $InstalledCli --home $OrbitHome --json terminal capture $script:TerminalId --lines 200 *>&1 |
                    Out-String | Set-Content -LiteralPath (Join-Path $DiagnosticsDir "terminal-capture.txt")
            }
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
    Assert-True (-not (Test-ExactOrbitCliVersion $prevVerOut.Output $ExpectedVersion)) "N-1 installed orbit.exe ($($prevVerOut.Output.Trim())) is distinct from target $ExpectedVersion"

    # Legacy layout: a long-running process executing directly from the install dir (exactly what
    # pre-fix `orbit daemon up` registered) keeps an image lock on %LOCALAPPDATA%\Orbit\orbit.exe.
    $legacyHome = Join-Path $WorkDir "legacy-home"
    New-Item -ItemType Directory -Force -Path $legacyHome | Out-Null
    $legacy = Start-DetachedProcess -Exe $InstalledCli -Arguments @("--home", "`"$legacyHome`"", "daemon", "--listen", "127.0.0.1:16868")
    Start-Sleep -Seconds 5
    Assert-True (-not $legacy.HasExited) "legacy N-1 process (pid $($legacy.Id)) is running from $InstalledCli and holds its image lock"

    # Mandatory whenever a prior release is available: exercise real N-1 -> N daemon/shim
    # preservation and supervisor migration across the version upgrade (zero silent skips).
    $null = Invoke-Orbit @("--home", $OrbitHome, "daemon", "up")
    Assert-True (Wait-DaemonReady $ReadyTimeoutSeconds) "N-1 supervised daemon started by 'orbit daemon up' became reachable within ${ReadyTimeoutSeconds}s"
    $n1StatusBefore = Assert-DaemonIdentity -TargetHome $OrbitHome
    $n1HostId = [string]$n1StatusBefore.host_id
    # Legacy numeric-only daemon.pid is permitted ONLY in the N-1 phase and is verified via live
    # UTC creation time, exact daemon role, canonical $OrbitHome, and /healthz host identity.
    $n1Daemon = Get-DaemonProcess -TargetHome $OrbitHome -AllowLegacyNumericPid
    Assert-True ($null -ne $n1Daemon) "located and verified live N-1 daemon process (PID + UTC CreationEpoch + role + home) for $OrbitHome"
    Write-Host "[ok] N-1 supervised daemon started (pid=$($n1Daemon.ProcessId) epoch=$($n1Daemon.CreationEpoch) image=$($n1Daemon.ExecutablePath))"

    $n1TermRes = Invoke-Orbit @("--home", $OrbitHome, "--json", "terminal", "create", "--title", "orbit-n1-upgrade-smoke", "--cwd", $WorkDir)
    $n1TermObj = $n1TermRes.Output | ConvertFrom-Json
    $n1TermId = [string]$n1TermObj.terminal_id
    Assert-True (-not [string]::IsNullOrWhiteSpace($n1TermId)) "N-1 created detached PTY terminal $n1TermId"
    $script:TerminalId = $n1TermId
    Assert-True (Send-AndWaitTerminalEcho -TerminalId $n1TermId -Token "orbit-n1-before-upgrade" -TimeoutSeconds 45 -AllowLegacyConPtyDsrUnblock) "N-1 terminal $n1TermId echoed input before upgrade"
    $n1Shims = @(Get-SmokeShimProcesses -TerminalId $n1TermId -TargetHome $OrbitHome)
    Assert-True ($n1Shims.Count -gt 0) "N-1 positively identified $($n1Shims.Count) detached shim(s) matching exact SHA-256 socket path for $n1TermId"
    foreach ($shim in $n1Shims) {
        Write-Host "[ok] N-1 shim pid=$($shim.ProcessId) epoch=$($shim.CreationEpoch) socket=$($shim.SocketPath)"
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

    Assert-True (Wait-DaemonReady 45) "N-1 -> N upgrade kept supervised daemon reachable"
    $null = Assert-DaemonIdentity -TargetHome $OrbitHome -ExpectedHostId $n1HostId
    Assert-RegisteredSupervisor -TargetHome $OrbitHome -ForbiddenInstallDir $InstallDir -Label "N-1 -> N supervisor migration"
    $n1DaemonAfter = Get-DaemonProcess -TargetHome $OrbitHome -AllowLegacyNumericPid
    Assert-True ($null -ne $n1DaemonAfter -and $n1DaemonAfter.ProcessId -eq $n1Daemon.ProcessId) "N-1 supervised daemon pid $($n1Daemon.ProcessId) survived N-1 -> N upgrade"
    Assert-True ([Math]::Abs([int64]$n1DaemonAfter.CreationEpoch - [int64]$n1Daemon.CreationEpoch) -le 1) "N-1 supervised daemon creation epoch ($($n1DaemonAfter.CreationEpoch)) matches pre-upgrade epoch ($($n1Daemon.CreationEpoch))"
    foreach ($shim in $n1Shims) {
        Assert-SurvivingShim -RecordedShim $shim -Label "N-1 -> N upgrade"
    }
    $listedN1 = Invoke-Orbit @("--home", $OrbitHome, "--json", "terminal", "ls")
    Assert-True ($listedN1.Output.Contains($n1TermId)) "N-1 terminal $n1TermId remained listed after N-1 -> N upgrade"
    $null = Invoke-Orbit @("--home", $OrbitHome, "terminal", "send-keys", $n1TermId, "--text", "echo orbit-n1-after-upgrade", "--key", "Enter")
    Assert-True (Wait-TerminalText $n1TermId "orbit-n1-after-upgrade") "N-1 terminal $n1TermId remained interactive after N-1 -> N upgrade"
    $null = Invoke-Orbit @("--home", $OrbitHome, "terminal", "kill", $n1TermId) -AllowFailure
    $script:TerminalId = $null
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

    # Current release MUST write timestamped `pid:start_time` in daemon.pid verified to exact UTC epoch (<= 1s).
    $daemon = Get-DaemonProcess -TargetHome $OrbitHome
    Assert-True ($null -ne $daemon) "located and verified live daemon process (PID + exact StartTime + daemon role + home) for $OrbitHome"
    Write-Host "Daemon pid=$($daemon.ProcessId) epoch=$($daemon.CreationEpoch) image=$($daemon.ExecutablePath) cmd=$($daemon.CommandLine)"
    Assert-True (-not (Test-UnderDirectory $daemon.ExecutablePath $InstallDir)) "daemon runs from a runtime OUTSIDE $InstallDir (no installer file lock)"
    Assert-RegisteredSupervisor -TargetHome $OrbitHome -ForbiddenInstallDir $InstallDir -ExpectedDaemonExe $daemon.ExecutablePath -RequireRunning -Label "Phase 2 pre-reinstall"

    $created = Invoke-Orbit @("--home", $OrbitHome, "--json", "terminal", "create", "--title", "orbit-release-smoke", "--cwd", $WorkDir)
    $terminal = $created.Output | ConvertFrom-Json
    $script:TerminalId = [string]$terminal.terminal_id
    Assert-True (-not [string]::IsNullOrWhiteSpace($script:TerminalId)) "created detached PTY terminal $($script:TerminalId)"
    Assert-True (Send-AndWaitTerminalEcho -TerminalId $script:TerminalId -Token "orbit-smoke-before-upgrade" -TimeoutSeconds 45) "terminal echoes input before reinstall"

    $shimsBefore = @(Get-SmokeShimProcesses -TerminalId $script:TerminalId -TargetHome $OrbitHome)
    Assert-True ($shimsBefore.Count -gt 0) "found $($shimsBefore.Count) live detached shim process(es) matching exact SHA-256 socket path for terminal $($script:TerminalId) under $OrbitHome"
    foreach ($shim in $shimsBefore) {
        Write-Host "Shim pid=$($shim.ProcessId) epoch=$($shim.CreationEpoch) socket=$($shim.SocketPath) image=$($shim.ExecutablePath)"
        Assert-True (-not (Test-UnderDirectory $shim.ExecutablePath $InstallDir)) "shim $($shim.ProcessId) runs outside $InstallDir"
    }

    Invoke-SilentInstaller -Path $Installer -Label "N ($ExpectedVersion) NSIS reinstall over the live installation"
    Assert-InstalledLayout "live reinstall"

    Assert-True (Test-ProcessAlive $daemon.ProcessId) "daemon pid $($daemon.ProcessId) survived the reinstall"
    $daemonAfter = Get-DaemonProcess -TargetHome $OrbitHome
    Assert-True ($null -ne $daemonAfter -and $daemonAfter.ProcessId -eq $daemon.ProcessId) "daemon.pid StartTime and PID still match surviving daemon pid $($daemon.ProcessId)"
    Assert-True ([Math]::Abs([int64]$daemonAfter.CreationEpoch - [int64]$daemon.CreationEpoch) -le 1) "surviving daemon creation epoch ($($daemonAfter.CreationEpoch)) matches pre-reinstall epoch ($($daemon.CreationEpoch))"
    $null = Assert-DaemonIdentity -TargetHome $OrbitHome -ExpectedHostId $expectedHostId
    Assert-RegisteredSupervisor -TargetHome $OrbitHome -ForbiddenInstallDir $InstallDir -ExpectedDaemonExe $daemonAfter.ExecutablePath -RequireRunning -Label "Phase 2 post-reinstall"

    foreach ($shim in $shimsBefore) {
        Assert-SurvivingShim -RecordedShim $shim -Label "Phase 2 post-reinstall"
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
        Assert-True (-not (Test-ExactOrbitCliVersion $prevMsiVer.Output $ExpectedVersion)) "N-1 MSI installed version ($($prevMsiVer.Output.Trim())) is distinct from target $ExpectedVersion"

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

function Invoke-SmokeSelfTest {
    Write-Phase "Self-test: paginated previous-release discovery & exact CLI grammar role matcher"

    # 1. Page-2 asset discovery: page 1 has 100 ineligible releases (drafts, newer versions, missing asset),
    #    page 2 carries the newest eligible older release with the requested Windows asset.
    $page1 = @()
    for ($idx = 0; $idx -lt 100; $idx++) {
        if ($idx -lt 5) {
            $page1 += [pscustomobject]@{ draft = $true; tag_name = "v0.15.$idx"; assets = @([pscustomobject]@{ name = "Orbit-Windows-x64-setup.exe" }) }
        }
        elseif ($idx -lt 10) {
            $page1 += [pscustomobject]@{ draft = $false; tag_name = "v0.16.$idx"; assets = @([pscustomobject]@{ name = "Orbit-Windows-x64-setup.exe" }) }
        }
        else {
            $page1 += [pscustomobject]@{ draft = $false; tag_name = "v0.15.20"; assets = @([pscustomobject]@{ name = "orbit-linux-x64" }) }
        }
    }
    $page2 = @(
        [pscustomobject]@{ draft = $false; tag_name = "v0.14.9"; assets = @([pscustomobject]@{ name = "Orbit-Windows-x64-setup.exe" }) }
        [pscustomobject]@{ draft = $false; tag_name = "v0.14.8"; assets = @([pscustomobject]@{ name = "Orbit-Windows-x64-setup.exe" }) }
    )
    $pages = @{ 1 = $page1; 2 = $page2 }
    $hit = Find-PreviousReleaseAssetPaginated `
        -FetchPage { param($p, $s) if ($pages.ContainsKey($p)) { return $pages[$p] } else { return @() } } `
        -AssetName "Orbit-Windows-x64-setup.exe" `
        -TargetVersion "0.15.26" `
        -SkipTag "v0.15.26" `
        -PerPage 100
    Assert-True ($null -ne $hit.Selected -and [string]$hit.Selected.tag_name -eq "v0.14.9") "paginated discovery finds eligible older asset on page 2"
    Assert-True ($hit.PagesScanned -eq 2) "paginated discovery stopped after scanning page 2"

    # 2. Pagination exhaustion: returns $null only after final short page is checked.
    $shortPage2 = @(
        [pscustomobject]@{ draft = $false; tag_name = "v0.14.7"; assets = @([pscustomobject]@{ name = "orbit-linux-x64" }) }
    )
    $exhausted = Find-PreviousReleaseAssetPaginated `
        -FetchPage { param($p, $s) if ($p -eq 1) { return $page1 } elseif ($p -eq 2) { return $shortPage2 } else { return @() } } `
        -AssetName "Orbit-Windows-x64-setup.exe" `
        -TargetVersion "0.15.26" `
        -PerPage 100
    Assert-True ($null -eq $exhausted.Selected -and $exhausted.PagesScanned -eq 2 -and $exhausted.TotalReleases -eq 101) "paginated exhaustion scans all pages before confirming absence"

    foreach ($count in @(0, 1, 100, 200)) {
        $result = Find-PreviousReleaseAssetPaginated -AssetName 'Orbit-Windows-x64-setup.exe' -TargetVersion '0.15.26' -FetchPage {
            param($p, $s)
            if ($count -eq 1) { return $shortPage2 }
            if ($p * $s -le $count) { return $page1 }
            return @()
        }
        Assert-True ($null -eq $result.Selected -and $result.TotalReleases -eq $count -and $result.PagesScanned -eq (1 + [Math]::Floor($count / 100))) "exhaustion after $count releases"
    }
    Assert-True (Test-ExactOrbitCliVersion " orbit 0.15.28`r`n" '0.15.28') 'exact CLI version'
    foreach ($bad in @('orbit 0.15.280', 'orbit 0.15.28-rc.1', 'other 0.15.28')) {
        Assert-True (-not (Test-ExactOrbitCliVersion $bad '0.15.28')) "reject $bad"
    }

    # Windows PowerShell 5.1 wraps redirected stderr in NativeCommandError.
    $shell = (Get-Process -Id $PID).Path
    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $migrateOut = (& $shell -NoProfile -NonInteractive -Command "[Console]::Error.WriteLine('ORBIT_ELEVATION_REQUIRED'); exit 5" 2>&1 | ForEach-Object { "$_" }) -join '; '
        $migrateCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    Assert-True ($migrateCode -eq 5 -and $migrateOut -match 'ORBIT_ELEVATION_REQUIRED' -and $ErrorActionPreference -eq 'Stop') 'native stderr preserves elevation exit code and restores Stop'

    # 3. Pagination error on page 2 must propagate as a hard failure.
    $threw = $false
    try {
        $null = Find-PreviousReleaseAssetPaginated `
            -FetchPage { param($p, $s) if ($p -eq 1) { return $page1 } else { throw "simulated page-2 API error" } } `
            -AssetName "Orbit-Windows-x64-setup.exe" `
            -TargetVersion "0.15.26" `
            -PerPage 100
    }
    catch {
        $threw = $true
    }
    Assert-True $threw "pagination error on page 2 fails hard instead of skipping"

    # 4. Exact CLI grammar role matcher fixtures.
    foreach ($case in (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'windows-daemon-roles.txt'))) {
        $expected, $cmd = $case -split ' ', 2
        Assert-True ((Test-OrbitDaemonExecutionCommand $cmd) -eq ($expected -eq 'yes')) "shared role fixture: $cmd"
    }
    $positiveCmds = @(
        'orbit daemon',
        'orbit daemon --listen 127.0.0.1:6868',
        'orbit --home C:\x daemon --listen 127.0.0.1:6868',
        'orbit --headless "C:\bin\orbit.exe" daemon',
        'conhost.exe --headless "C:\bin\orbit.exe" --home "C:\Users\Alice\.orbit" daemon',
        '--home "C:\Users\Alice\.orbit" daemon',
        'orbit service-run daemon',
        '"C:\ProgramData\Orbit\bin\orbit.exe" --home "C:\Users\Alice\.orbit" service-run daemon'
    )
    foreach ($cmd in $positiveCmds) {
        Assert-True (Test-OrbitDaemonExecutionCommand $cmd) "role matcher accepts daemon command: $cmd"
    }

    $negativeCmds = @(
        'orbit daemon --json status',
        'orbit --json daemon --home C:\a status',
        'orbit daemon --listen 127.0.0.1:6868 up',
        'orbit daemon --via-relay down',
        'orbit daemon --home=C:\a restart',
        'orbit daemon --json windows-lifecycle status --install-dir C:\Orbit',
        'orbit service-run',
        'orbit service-run relay',
        'orbit service-run daemon up',
        'orbit shim --socket C:\a\shims\p_0123456789abcdef.sock',
        'orbit run daemon',
        'orbit daemon --home',
        'cmd.exe /c orbit daemon'
    )
    foreach ($cmd in $negativeCmds) {
        Assert-True (-not (Test-OrbitDaemonExecutionCommand $cmd)) "role matcher rejects non-daemon command: $cmd"
    }

    # 5. Terminal capture JSON parser must fail closed on malformed or missing-text payloads.
    Assert-True ((Parse-TerminalCapturedJson '{"text":"PS C:\\> "}') -eq 'PS C:\> ') 'capture parser extracts text property'
    Assert-True ((Parse-TerminalCapturedJson '{"text":""}') -eq '') 'capture parser returns empty string for blank screen'
    Assert-True ($null -eq (Parse-TerminalCapturedJson 'not-json error line')) 'capture parser fails closed on malformed JSON'
    Assert-True ($null -eq (Parse-TerminalCapturedJson '{"error":"terminal not found"}')) 'capture parser fails closed when text property is absent'
    Assert-True ($null -eq (Parse-TerminalCapturedJson '{"text":123}')) 'capture parser fails closed when text property is non-string'
    Assert-True ($null -eq (Parse-TerminalCapturedJson '   ')) 'capture parser fails closed on whitespace-only output'
}

if ($SelfTest) {
    Invoke-SmokeSelfTest
    Write-Host "[windows-release-smoke] SELF-TEST PASS."
    exit 0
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
