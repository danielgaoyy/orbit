# Orbit CLI / Daemon / Relay one-line installer for Windows (PowerShell 5.1+ and PowerShell 7+).
#
# Usage (PowerShell):
#   irm https://raw.githubusercontent.com/danielgaoyy/orbit/main/deploy/install.ps1 | iex
#
# Parameterized usage:
#   & ([scriptblock]::Create((irm https://raw.githubusercontent.com/danielgaoyy/orbit/main/deploy/install.ps1))) -Version 0.15.25 -Arch arm64
#   .\install.ps1 [-Version <x.y.z>] [-Arch x64|arm64] [-InstallDir <dir>] [-NoPath]
#
# Environment overrides (handy with `irm | iex`, where parameters cannot be passed):
#   ORBIT_VERSION, ORBIT_ARCH, ORBIT_INSTALL_DIR, ORBIT_NO_PATH=1,
#   ORBIT_GITHUB_REPO=owner/repo (default: danielgaoyy/orbit)
#
# The installer:
#   1. Detects x64 vs ARM64 (native OS architecture, even from an emulated x64 shell).
#   2. Resolves the latest GitHub release (or -Version) and downloads SHA256SUMS.txt over HTTPS.
#   3. Downloads `orbit-windows-<arch>.exe` (gzip-compressed when available) and verifies SHA-256.
#   4. Installs atomically as %USERPROFILE%\.local\bin\orbit.exe; a running orbit.exe is renamed to
#      orbit.exe.old.<pid> first (Windows allows renaming a running image), so live daemons/shims survive.
#   5. Adds the install directory to the user PATH (HKCU\Environment) idempotently and broadcasts
#      WM_SETTINGCHANGE so new terminals pick it up without signing out.
#
# This script never calls `exit` so `irm | iex` cannot close your PowerShell window on failure.

param(
    [string]$Version = "",
    [string]$Arch = "",
    [string]$InstallDir = "",
    [switch]$NoPath
)

function Install-Orbit {
    [CmdletBinding()]
    param(
        [string]$Version,
        [string]$Arch,
        [string]$InstallDir,
        [bool]$NoPath
    )

    Set-StrictMode -Version 2.0
    $ErrorActionPreference = "Stop"

    $isWin = ($env:OS -eq "Windows_NT")
    if (-not $isWin) {
        throw "This installer targets Windows. On macOS / Linux run: curl -fsSL https://raw.githubusercontent.com/danielgaoyy/orbit/main/deploy/install.sh | sh"
    }

    # PowerShell 5.1 defaults to TLS 1.0/1.1 on older .NET Framework builds; GitHub requires TLS 1.2+.
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    }
    catch {
        Write-Verbose "Unable to force TLS 1.2: $($_.Exception.Message)"
    }

    # ---------------------------------------------------------------- inputs & validation
    $repo = $env:ORBIT_GITHUB_REPO
    if ([string]::IsNullOrWhiteSpace($repo)) { $repo = $env:ORBIT_REPO }
    if ([string]::IsNullOrWhiteSpace($repo)) { $repo = "danielgaoyy/orbit" }
    $repo = $repo.Trim()
    if ($repo -notmatch '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' -or $repo.Contains("..")) {
        throw "Invalid Orbit GitHub repository '$repo' (expected owner/repo)."
    }

    if ([string]::IsNullOrWhiteSpace($Version)) { $Version = $env:ORBIT_VERSION }
    if ([string]::IsNullOrWhiteSpace($Arch)) { $Arch = $env:ORBIT_ARCH }
    if ([string]::IsNullOrWhiteSpace($InstallDir)) { $InstallDir = $env:ORBIT_INSTALL_DIR }
    if ([string]::IsNullOrWhiteSpace($InstallDir)) { $InstallDir = Join-Path $env:USERPROFILE ".local\bin" }
    if (-not $NoPath -and ($env:ORBIT_NO_PATH -match '^(1|true|yes)$')) { $NoPath = $true }

    # ---------------------------------------------------------------- architecture
    if ([string]::IsNullOrWhiteSpace($Arch)) {
        $native = $null
        try {
            # The machine-wide value always reports the native OS architecture, even when this
            # PowerShell process runs under x64 emulation on Windows on ARM.
            $native = (Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment" -Name PROCESSOR_ARCHITECTURE -ErrorAction Stop).PROCESSOR_ARCHITECTURE
        }
        catch {
            $native = $null
        }
        if ([string]::IsNullOrWhiteSpace($native)) {
            if ($env:PROCESSOR_ARCHITEW6432) { $native = $env:PROCESSOR_ARCHITEW6432 } else { $native = $env:PROCESSOR_ARCHITECTURE }
        }
        switch -Regex ($native) {
            '^(?i)ARM64$' { $Arch = "arm64"; break }
            '^(?i)(AMD64|x64|EM64T)$' { $Arch = "x64"; break }
            default { throw "Unsupported Windows architecture '$native'. Orbit ships x64 and ARM64 binaries; build from source with 'cargo build --release -p orbit-cli'." }
        }
    }
    switch -Regex ($Arch.Trim()) {
        '^(?i)(x64|amd64|x86_64)$' { $Arch = "x64"; break }
        '^(?i)(arm64|aarch64)$' { $Arch = "arm64"; break }
        default { throw "Invalid -Arch '$Arch' (expected x64 or arm64)." }
    }
    $assetByArch = @{ "x64" = "orbit-windows-x86_64.exe"; "arm64" = "orbit-windows-aarch64.exe" }
    $asset = $assetByArch[$Arch]

    # ---------------------------------------------------------------- release tag
    if (-not [string]::IsNullOrWhiteSpace($Version)) {
        $tag = $Version.Trim()
        if ($tag -match '^[vV]') { $tag = "v" + $tag.Substring(1) } else { $tag = "v" + $tag }
    }
    else {
        $tag = Resolve-OrbitLatestTag -Repo $repo
    }
    if ($tag -notmatch '^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$') {
        throw "Invalid Orbit release tag '$tag'."
    }

    $releaseBase = "https://github.com/$repo/releases/download/$tag"
    $sumsUrl = "$releaseBase/SHA256SUMS.txt"

    New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
    $InstallDir = (Resolve-Path -LiteralPath $InstallDir).Path
    $target = Join-Path $InstallDir "orbit.exe"
    $stamp = "$PID.$([Guid]::NewGuid().ToString('N').Substring(0, 8))"
    $tmpSums = Join-Path $InstallDir "orbit.sha256.$stamp"
    $tmpGz = Join-Path $InstallDir "orbit.exe.gz.$stamp"
    $tmpBin = Join-Path $InstallDir "orbit.exe.download.$stamp"

    $oldProgress = $ProgressPreference
    $ProgressPreference = "SilentlyContinue" # Invoke-WebRequest progress rendering is extremely slow on 5.1
    try {
        Write-Host "Fetching SHA-256 checksums for Orbit $tag from $sumsUrl ..."
        Invoke-OrbitDownload -Url $sumsUrl -OutFile $tmpSums
        $sums = Get-Content -LiteralPath $tmpSums

        $expected = Get-OrbitSha256Entry -Lines $sums -Asset $asset
        if (-not $expected -and $Arch -eq "arm64") {
            Write-Warning "Release $tag has no native ARM64 CLI ($asset); falling back to the x64 build (runs under Windows on ARM emulation)."
            $Arch = "x64"
            $asset = $assetByArch["x64"]
            $expected = Get-OrbitSha256Entry -Lines $sums -Asset $asset
        }
        if (-not $expected) {
            throw "Valid SHA-256 entry for $asset not found in $sumsUrl."
        }

        $usedGz = $false
        $expectedGz = Get-OrbitSha256Entry -Lines $sums -Asset "$asset.gz"
        if ($expectedGz) {
            try {
                Write-Host "Downloading Orbit $tag (windows/$Arch, gzip) from $releaseBase/$asset.gz ..."
                Invoke-OrbitDownload -Url "$releaseBase/$asset.gz" -OutFile $tmpGz
                $null = Assert-OrbitSha256 -Path $tmpGz -Expected $expectedGz -Label "$asset.gz"
                Expand-OrbitGzip -Source $tmpGz -Destination $tmpBin
                $usedGz = $true
            }
            catch {
                Write-Warning "Compressed asset $asset.gz unavailable or invalid ($($_.Exception.Message)); falling back to $asset ..."
                Remove-Item -LiteralPath $tmpBin -Force -ErrorAction SilentlyContinue
            }
        }
        if (-not $usedGz) {
            Write-Host "Downloading Orbit $tag (windows/$Arch) from $releaseBase/$asset ..."
            Invoke-OrbitDownload -Url "$releaseBase/$asset" -OutFile $tmpBin
        }
        $actual = Assert-OrbitSha256 -Path $tmpBin -Expected $expected -Label $asset
        Write-Host "[OK] Verified SHA-256 checksum for $asset ($actual)"

        Install-OrbitBinary -Source $tmpBin -Target $target
    }
    finally {
        $ProgressPreference = $oldProgress
        foreach ($tmp in @($tmpSums, $tmpGz, $tmpBin)) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    }

    $installedVersion = ""
    try {
        $installedVersion = ((& $target --version) | Out-String).Trim()
    }
    catch {
        Write-Warning "Installed $target but could not run it: $($_.Exception.Message)"
    }

    if (-not $NoPath) {
        $changed = Add-OrbitUserPath -Directory $InstallDir
        if ($changed) {
            Write-Host "[OK] Added $InstallDir to your user PATH (open a new terminal to pick it up everywhere)."
        }
        else {
            Write-Host "[OK] $InstallDir is already on your user PATH."
        }
    }
    else {
        Write-Host "Skipping PATH update (-NoPath). Add $InstallDir to PATH manually to run 'orbit' from any terminal."
    }

    Write-Host "[OK] Installed orbit -> $target ($installedVersion)"
    Write-Host ""
    Write-Host "Next steps:"
    Write-Host "  orbit doctor      # verify host keys, sandbox backend and installed AI CLIs"
    Write-Host "  orbit daemon up   # start the loopback daemon on 127.0.0.1:6868 (Task Scheduler)"
    Write-Host "  orbit pair        # print an orbit://pair/... URI and terminal QR code"
    Write-Host "If a daemon was already running, run 'orbit daemon restart' to switch to the new version (running sessions survive)."
}

function Resolve-OrbitLatestTag {
    param([string]$Repo)
    $latestUrl = "https://github.com/$Repo/releases/latest"
    try {
        # Follow the /releases/latest redirect (no GitHub API rate limit) and read the final URL.
        $request = [System.Net.HttpWebRequest]::Create($latestUrl)
        $request.Method = "HEAD"
        $request.AllowAutoRedirect = $true
        $request.UserAgent = "orbit-install.ps1"
        $response = $request.GetResponse()
        try {
            $final = $response.ResponseUri.AbsoluteUri
        }
        finally {
            $response.Close()
        }
        if ($final -notmatch '^https://github\.com/') {
            throw "unexpected redirect target '$final'"
        }
        $clean = ($final -split '\?')[0].TrimEnd('/')
        $tag = $clean.Substring($clean.LastIndexOf('/') + 1)
        if ($tag -and $tag -ne "latest") { return $tag }
    }
    catch {
        Write-Verbose "Redirect lookup failed: $($_.Exception.Message)"
    }
    $api = Invoke-RestMethod -UseBasicParsing -Uri "https://api.github.com/repos/$Repo/releases/latest" -Headers @{ "User-Agent" = "orbit-install.ps1" }
    return [string]$api.tag_name
}

function Invoke-OrbitDownload {
    param([string]$Url, [string]$OutFile)
    if ($Url -notmatch '^https://') { throw "Refusing non-HTTPS download: $Url" }
    $attempt = 0
    while ($true) {
        $attempt += 1
        try {
            Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $OutFile -Headers @{ "User-Agent" = "orbit-install.ps1" } -TimeoutSec 900
            return
        }
        catch {
            if ($attempt -ge 3) { throw "Download failed for ${Url}: $($_.Exception.Message)" }
            Start-Sleep -Seconds (2 * $attempt)
        }
    }
}

function Get-OrbitSha256Entry {
    param([string[]]$Lines, [string]$Asset)
    $found = $null
    foreach ($raw in $Lines) {
        $line = $raw.Trim()
        if ($line.Length -eq 0 -or $line.StartsWith("#")) { continue }
        $parts = $line -split '\s+', 2
        if ($parts.Count -lt 2) { continue }
        $file = $parts[1].Trim().TrimStart('*')
        if ($file.StartsWith("./")) { $file = $file.Substring(2) }
        if ($file -ne $Asset) { continue }
        $hash = $parts[0].ToLowerInvariant()
        if ($hash -notmatch '^[0-9a-f]{64}$') { throw "Malformed SHA-256 digest for $Asset in SHA256SUMS.txt." }
        if ($found -and $found -ne $hash) { throw "Conflicting duplicate SHA-256 entries for $Asset in SHA256SUMS.txt." }
        $found = $hash
    }
    return $found
}

function Assert-OrbitSha256 {
    param([string]$Path, [string]$Expected, [string]$Label)
    $actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $Expected) {
        throw "SHA-256 checksum mismatch for $Label! expected: $Expected actual: $actual"
    }
    return $actual
}

function Expand-OrbitGzip {
    param([string]$Source, [string]$Destination)
    $in = [System.IO.File]::OpenRead($Source)
    try {
        $gzip = New-Object System.IO.Compression.GZipStream($in, [System.IO.Compression.CompressionMode]::Decompress)
        try {
            $out = [System.IO.File]::Create($Destination)
            try { $gzip.CopyTo($out) } finally { $out.Dispose() }
        }
        finally {
            $gzip.Dispose()
        }
    }
    finally {
        $in.Dispose()
    }
}

function Install-OrbitBinary {
    param([string]$Source, [string]$Target)
    $dir = Split-Path -Parent $Target
    # Best-effort cleanup of images left behind by previous upgrades whose processes have exited.
    Get-ChildItem -LiteralPath $dir -Filter "orbit.exe.old.*" -ErrorAction SilentlyContinue | ForEach-Object {
        Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
    }
    if (-not (Test-Path -LiteralPath $Target)) {
        Move-Item -LiteralPath $Source -Destination $Target
        return
    }
    # A live daemon / shim may be executing orbit.exe. Windows refuses to overwrite or delete a running
    # image but allows renaming it, so always move the old binary aside (same volume, near-atomic)
    # and drop the new one into place, rolling back if the second rename fails.
    $aside = Join-Path $dir ("orbit.exe.old." + $PID + "." + [Guid]::NewGuid().ToString("N").Substring(0, 8))
    Move-Item -LiteralPath $Target -Destination $aside
    try {
        Move-Item -LiteralPath $Source -Destination $Target
    }
    catch {
        Move-Item -LiteralPath $aside -Destination $Target -Force
        throw "Failed to install new orbit.exe (restored the previous binary): $($_.Exception.Message)"
    }
    try {
        Remove-Item -LiteralPath $aside -Force -ErrorAction Stop
    }
    catch {
        Write-Host "Previous orbit.exe is still running; it was kept as $aside and will be cleaned up on the next install."
    }
}

function Test-OrbitPathEntry {
    param([string]$Entry, [string]$Directory)
    if ([string]::IsNullOrWhiteSpace($Entry)) { return $false }
    $normalize = {
        param([string]$p)
        [Environment]::ExpandEnvironmentVariables($p.Trim().Trim('"')).TrimEnd('\').ToLowerInvariant()
    }
    return ((& $normalize $Entry) -eq (& $normalize $Directory))
}

function Add-OrbitUserPath {
    param([string]$Directory)
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("Environment", $true)
    if ($null -eq $key) { $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey("Environment") }
    try {
        # Read the raw value so %VARIABLE% references in the user PATH are preserved verbatim.
        $raw = [string]$key.GetValue("Path", "", [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString
        if ($key.GetValueNames() -contains "Path") { $kind = $key.GetValueKind("Path") }
        if ($kind -ne [Microsoft.Win32.RegistryValueKind]::String) { $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString }

        $entries = @($raw -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        $present = $false
        foreach ($entry in $entries) {
            if (Test-OrbitPathEntry -Entry $entry -Directory $Directory) { $present = $true }
        }

        $sessionEntries = @($env:Path -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        $inSession = $false
        foreach ($entry in $sessionEntries) {
            if (Test-OrbitPathEntry -Entry $entry -Directory $Directory) { $inSession = $true }
        }
        if (-not $inSession) { $env:Path = "$Directory;$env:Path" }

        if ($present) { return $false }
        $newPath = (@($Directory) + $entries) -join ';'
        $key.SetValue("Path", $newPath, $kind)
    }
    finally {
        $key.Close()
    }
    Send-OrbitSettingChange
    return $true
}

function Send-OrbitSettingChange {
    # Broadcast WM_SETTINGCHANGE("Environment") so Explorer and new terminals reload the user PATH.
    try {
        if (-not ("OrbitInstaller.NativeMethods" -as [type])) {
            Add-Type -Namespace OrbitInstaller -Name NativeMethods -MemberDefinition @'
[DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
'@
        }
        $result = [UIntPtr]::Zero
        $HWND_BROADCAST = [IntPtr]0xffff
        $WM_SETTINGCHANGE = 0x1A
        $SMTO_ABORTIFHUNG = 0x2
        [void][OrbitInstaller.NativeMethods]::SendMessageTimeout($HWND_BROADCAST, $WM_SETTINGCHANGE, [UIntPtr]::Zero, "Environment", $SMTO_ABORTIFHUNG, 5000, [ref]$result)
    }
    catch {
        # Constrained Language Mode blocks Add-Type; .NET broadcasts WM_SETTINGCHANGE itself whenever a
        # user-scoped environment variable is written, so touch a throwaway variable instead.
        [Environment]::SetEnvironmentVariable("ORBIT_INSTALLER_REFRESH", "1", "User")
        [Environment]::SetEnvironmentVariable("ORBIT_INSTALLER_REFRESH", $null, "User")
    }
}

Install-Orbit -Version $Version -Arch $Arch -InstallDir $InstallDir -NoPath:$NoPath.IsPresent
