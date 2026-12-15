<#
.SYNOPSIS
  Optional Windows Authenticode signing helper for Orbit release artifacts.

.DESCRIPTION
  Mirrors the optional Apple signing pattern in .github/workflows/release.yml:
  every secret is optional, and unsigned builds fall back cleanly.

  Modes (resolved from secrets by -Probe, then passed back via ORBIT_WINDOWS_SIGNING_MODE):
    pfx    WINDOWS_CERTIFICATE_BASE64 + WINDOWS_CERTIFICATE_PASSWORD (OV/EV code-signing .pfx)
    azure  AZURE_TENANT_ID + AZURE_CLIENT_ID + AZURE_CLIENT_SECRET +
           AZURE_TRUSTED_SIGNING_ENDPOINT + AZURE_TRUSTED_SIGNING_ACCOUNT + AZURE_TRUSTED_SIGNING_PROFILE
    none   no signing secrets configured (SmartScreen guidance goes into the release notes)

  Optional: WINDOWS_TIMESTAMP_URL (RFC 3161, defaults to http://timestamp.digicert.com for pfx,
  http://timestamp.acs.microsoft.com for Azure Trusted Signing).

  Credentials are never passed on a process command line: the .pfx password only reaches the
  .NET X509 API in-process, and Azure credentials are read by the Trusted Signing dlib from the
  environment (EnvironmentCredential).

.EXAMPLE
  ./scripts/windows-sign.ps1 -Probe                    # writes mode/signed to $GITHUB_OUTPUT
  ./scripts/windows-sign.ps1 -Setup                    # import cert / install Trusted Signing dlib
  ./scripts/windows-sign.ps1 -Path a.exe, b.msi        # sign + timestamp + verify (Tauri signCommand: -Path %1)
  ./scripts/windows-sign.ps1 -Verify -Path a.exe       # signtool verify /pa only
  ./scripts/windows-sign.ps1 -Cleanup                  # remove imported cert & temp material
#>
[CmdletBinding(DefaultParameterSetName = "Sign")]
param(
    [Parameter(ParameterSetName = "Probe", Mandatory = $true)]
    [switch]$Probe,
    [Parameter(ParameterSetName = "Setup", Mandatory = $true)]
    [switch]$Setup,
    [Parameter(ParameterSetName = "Cleanup", Mandatory = $true)]
    [switch]$Cleanup,
    [Parameter(ParameterSetName = "Verify", Mandatory = $true)]
    [switch]$Verify,
    [Parameter(ParameterSetName = "Sign", Mandatory = $true, Position = 0)]
    [Parameter(ParameterSetName = "Verify", Mandatory = $true, Position = 0)]
    [string[]]$Path
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$TrustedSigningPackage = "Microsoft.Trusted.Signing.Client"
$DefaultPfxTimestampUrl = "http://timestamp.digicert.com"
$DefaultAzureTimestampUrl = "http://timestamp.acs.microsoft.com"

function Get-TempRoot {
    if ($env:RUNNER_TEMP) { return $env:RUNNER_TEMP }
    return [System.IO.Path]::GetTempPath()
}

function Get-SigningWorkDir {
    return (Join-Path (Get-TempRoot) "orbit-windows-signing")
}

function Test-NonEmpty([string]$Name) {
    $value = [Environment]::GetEnvironmentVariable($Name)
    return -not [string]::IsNullOrWhiteSpace($value)
}

function Write-GitHubKeyValue([string]$File, [string]$Key, [string]$Value) {
    if ([string]::IsNullOrEmpty($File)) {
        Write-Host "$Key=$Value"
        return
    }
    Add-Content -LiteralPath $File -Value "$Key=$Value" -Encoding utf8
}

function Resolve-SigningMode {
    $pfx = (Test-NonEmpty "WINDOWS_CERTIFICATE_BASE64")
    $azureKeys = @(
        "AZURE_TENANT_ID", "AZURE_CLIENT_ID", "AZURE_CLIENT_SECRET",
        "AZURE_TRUSTED_SIGNING_ENDPOINT", "AZURE_TRUSTED_SIGNING_ACCOUNT", "AZURE_TRUSTED_SIGNING_PROFILE"
    )
    $azureSet = @($azureKeys | Where-Object { Test-NonEmpty $_ })
    if ($pfx) {
        if (-not (Test-NonEmpty "WINDOWS_CERTIFICATE_PASSWORD")) {
            throw "WINDOWS_CERTIFICATE_BASE64 is set, but WINDOWS_CERTIFICATE_PASSWORD is missing."
        }
        return "pfx"
    }
    if ($azureSet.Count -eq $azureKeys.Count) {
        return "azure"
    }
    if ($azureSet.Count -gt 0) {
        $missing = @($azureKeys | Where-Object { -not (Test-NonEmpty $_) }) -join ", "
        Write-Host "::warning::Azure Trusted Signing secrets are partially configured (missing: $missing); building unsigned Windows artifacts."
    }
    return "none"
}

function Get-SigningMode {
    $mode = $env:ORBIT_WINDOWS_SIGNING_MODE
    if ([string]::IsNullOrWhiteSpace($mode)) {
        $mode = Resolve-SigningMode
    }
    if ($mode -notin @("pfx", "azure", "none")) {
        throw "Unknown ORBIT_WINDOWS_SIGNING_MODE '$mode' (expected pfx | azure | none)."
    }
    return $mode
}

function Find-SignTool {
    if ($env:ORBIT_SIGNTOOL -and (Test-Path -LiteralPath $env:ORBIT_SIGNTOOL)) {
        return $env:ORBIT_SIGNTOOL
    }
    $onPath = Get-Command "signtool.exe" -ErrorAction SilentlyContinue
    if ($onPath) { return $onPath.Source }
    $programFilesX86 = ${env:ProgramFiles(x86)}
    if ($programFilesX86) {
        $kitsRoot = Join-Path $programFilesX86 "Windows Kits\10\bin"
    }
    else {
        $kitsRoot = $null
    }
    if ($kitsRoot -and (Test-Path -LiteralPath $kitsRoot)) {
        $candidate = Get-ChildItem -Path $kitsRoot -Recurse -Filter "signtool.exe" -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -match '\\x64\\signtool\.exe$' } |
            Sort-Object -Property FullName -Descending |
            Select-Object -First 1
        if ($candidate) { return $candidate.FullName }
    }
    throw "signtool.exe not found (install the Windows 10/11 SDK or set ORBIT_SIGNTOOL)."
}

function Invoke-SignTool([string[]]$Arguments) {
    $signtool = Find-SignTool
    & $signtool @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "signtool $($Arguments[0]) failed with exit code $LASTEXITCODE"
    }
}

function Invoke-Probe {
    $mode = Resolve-SigningMode
    $signed = if ($mode -eq "none") { "false" } else { "true" }
    Write-GitHubKeyValue $env:GITHUB_OUTPUT "mode" $mode
    Write-GitHubKeyValue $env:GITHUB_OUTPUT "signed" $signed
    switch ($mode) {
        "pfx" { Write-Host "::notice::Windows Authenticode signing enabled via WINDOWS_CERTIFICATE_BASE64 (.pfx)." }
        "azure" { Write-Host "::notice::Windows Authenticode signing enabled via Azure Trusted Signing." }
        default {
            Write-Host "::notice::Windows signing secrets are not configured; building unsigned Windows artifacts. Configure WINDOWS_CERTIFICATE_BASE64 or Azure Trusted Signing secrets (see docs/engineering/release-signing.md) to avoid SmartScreen warnings."
        }
    }
}

function Invoke-SetupPfx {
    $work = Get-SigningWorkDir
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    $bytes = [Convert]::FromBase64String(($env:WINDOWS_CERTIFICATE_BASE64 -replace '\s', ''))
    $flags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::UserKeySet -bor `
        [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::PersistKeySet
    $collection = [System.Security.Cryptography.X509Certificates.X509Certificate2Collection]::new()
    $collection.Import($bytes, $env:WINDOWS_CERTIFICATE_PASSWORD, $flags)
    $signing = $collection | Where-Object { $_.HasPrivateKey } | Select-Object -First 1
    if (-not $signing) {
        throw "WINDOWS_CERTIFICATE_BASE64 does not contain a certificate with a private key."
    }
    $store = [System.Security.Cryptography.X509Certificates.X509Store]::new("My", "CurrentUser")
    $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
    try {
        foreach ($cert in $collection) { $store.Add($cert) }
    }
    finally {
        $store.Close()
    }
    $thumb = $signing.Thumbprint
    Set-Content -LiteralPath (Join-Path $work "thumbprint.txt") -Value $thumb -Encoding ascii
    Write-GitHubKeyValue $env:GITHUB_ENV "ORBIT_WINDOWS_CERT_THUMBPRINT" $thumb
    $env:ORBIT_WINDOWS_CERT_THUMBPRINT = $thumb
    Write-Host "Imported Authenticode certificate '$($signing.Subject)' (expires $($signing.NotAfter.ToString('yyyy-MM-dd')))."
}

function Invoke-SetupAzure {
    $work = Get-SigningWorkDir
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    $pkgDir = Join-Path $work "packages"
    $dlib = Get-ChildItem -Path $pkgDir -Recurse -Filter "Azure.CodeSigning.Dlib.dll" -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -match '\\x64\\' } | Select-Object -First 1
    if (-not $dlib) {
        $nuget = Get-Command "nuget.exe" -ErrorAction SilentlyContinue
        if ($nuget) {
            & $nuget.Source install $TrustedSigningPackage -OutputDirectory $pkgDir -NonInteractive -Verbosity quiet
            if ($LASTEXITCODE -ne 0) { throw "nuget install $TrustedSigningPackage failed ($LASTEXITCODE)" }
        }
        else {
            $nupkg = Join-Path $work "trusted-signing.nupkg"
            Invoke-WebRequest -Uri "https://www.nuget.org/api/v2/package/$TrustedSigningPackage" -OutFile $nupkg
            Expand-Archive -LiteralPath $nupkg -DestinationPath (Join-Path $pkgDir $TrustedSigningPackage) -Force
        }
        $dlib = Get-ChildItem -Path $pkgDir -Recurse -Filter "Azure.CodeSigning.Dlib.dll" |
            Where-Object { $_.FullName -match '\\x64\\' } | Select-Object -First 1
    }
    if (-not $dlib) { throw "Azure.CodeSigning.Dlib.dll not found after installing $TrustedSigningPackage." }
    $metadata = [ordered]@{
        Endpoint               = $env:AZURE_TRUSTED_SIGNING_ENDPOINT
        CodeSigningAccountName = $env:AZURE_TRUSTED_SIGNING_ACCOUNT
        CertificateProfileName = $env:AZURE_TRUSTED_SIGNING_PROFILE
        ExcludeCredentials     = @(
            "ManagedIdentityCredential", "WorkloadIdentityCredential", "SharedTokenCacheCredential",
            "VisualStudioCredential", "VisualStudioCodeCredential", "AzureCliCredential",
            "AzurePowerShellCredential", "AzureDeveloperCliCredential", "InteractiveBrowserCredential"
        )
    }
    $metadataPath = Join-Path $work "trusted-signing-metadata.json"
    $metadata | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $metadataPath -Encoding utf8
    Write-GitHubKeyValue $env:GITHUB_ENV "ORBIT_WINDOWS_TS_DLIB" $dlib.FullName
    Write-GitHubKeyValue $env:GITHUB_ENV "ORBIT_WINDOWS_TS_METADATA" $metadataPath
    $env:ORBIT_WINDOWS_TS_DLIB = $dlib.FullName
    $env:ORBIT_WINDOWS_TS_METADATA = $metadataPath
    Write-Host "Prepared Azure Trusted Signing client ($($dlib.FullName))."
}

function Invoke-Setup {
    $mode = Get-SigningMode
    switch ($mode) {
        "pfx" { Invoke-SetupPfx }
        "azure" { Invoke-SetupAzure }
        default { Write-Host "Windows signing mode 'none': nothing to set up." }
    }
}

function Get-TimestampUrl([string]$Mode) {
    if (Test-NonEmpty "WINDOWS_TIMESTAMP_URL") { return $env:WINDOWS_TIMESTAMP_URL.Trim() }
    if ($Mode -eq "azure") { return $DefaultAzureTimestampUrl }
    return $DefaultPfxTimestampUrl
}

function Invoke-VerifyFile([string]$File) {
    if (-not (Test-Path -LiteralPath $File)) { throw "File to verify not found: $File" }
    Invoke-SignTool @("verify", "/pa", "/v", $File)
    $sig = Get-AuthenticodeSignature -LiteralPath $File
    if ($sig.Status -ne "Valid") {
        throw "Authenticode signature for $File is '$($sig.Status)': $($sig.StatusMessage)"
    }
    if (-not $sig.TimeStamperCertificate) {
        throw "Authenticode signature for $File is missing an RFC 3161 timestamp."
    }
    Write-Host "[windows-sign] Verified Authenticode + timestamp: $File ($($sig.SignerCertificate.Subject))"
}

function Invoke-SignFile([string]$File, [string]$Mode) {
    if (-not (Test-Path -LiteralPath $File)) { throw "File to sign not found: $File" }
    $resolved = (Resolve-Path -LiteralPath $File).Path
    $timestamp = Get-TimestampUrl $Mode
    $signArgs = @("sign", "/v", "/fd", "SHA256", "/tr", $timestamp, "/td", "SHA256", "/d", "Orbit", "/du", "https://github.com/danielgaoyy/orbit")
    switch ($Mode) {
        "pfx" {
            if (-not $env:ORBIT_WINDOWS_CERT_THUMBPRINT) {
                $thumbFile = Join-Path (Get-SigningWorkDir) "thumbprint.txt"
                if (Test-Path -LiteralPath $thumbFile) {
                    $env:ORBIT_WINDOWS_CERT_THUMBPRINT = (Get-Content -LiteralPath $thumbFile -Raw).Trim()
                }
                else {
                    Invoke-SetupPfx
                }
            }
            $signArgs += @("/sha1", $env:ORBIT_WINDOWS_CERT_THUMBPRINT, "/s", "My")
        }
        "azure" {
            if (-not $env:ORBIT_WINDOWS_TS_DLIB -or -not $env:ORBIT_WINDOWS_TS_METADATA) { Invoke-SetupAzure }
            $signArgs += @("/dlib", $env:ORBIT_WINDOWS_TS_DLIB, "/dmdf", $env:ORBIT_WINDOWS_TS_METADATA)
        }
    }
    $signArgs += $resolved
    # Resolve signtool up front so a missing SDK fails fast instead of being retried.
    $env:ORBIT_SIGNTOOL = Find-SignTool

    # Timestamp servers are occasionally flaky; retry with backoff before failing the release.
    $attempt = 0
    while ($true) {
        $attempt += 1
        try {
            Invoke-SignTool $signArgs
            break
        }
        catch {
            if ($attempt -ge 3) { throw }
            Write-Host "::warning::signtool sign attempt $attempt failed for $resolved; retrying in $(5 * $attempt)s ($($_.Exception.Message))"
            Start-Sleep -Seconds (5 * $attempt)
        }
    }
    Invoke-VerifyFile $resolved
}

function Invoke-Cleanup {
    $work = Get-SigningWorkDir
    $thumbFile = Join-Path $work "thumbprint.txt"
    $thumb = $env:ORBIT_WINDOWS_CERT_THUMBPRINT
    if (-not $thumb -and (Test-Path -LiteralPath $thumbFile)) {
        $thumb = (Get-Content -LiteralPath $thumbFile -Raw).Trim()
    }
    if ($thumb) {
        try {
            $store = [System.Security.Cryptography.X509Certificates.X509Store]::new("My", "CurrentUser")
            $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
            try {
                $found = $store.Certificates.Find(
                    [System.Security.Cryptography.X509Certificates.X509FindType]::FindByThumbprint, $thumb, $false)
                foreach ($cert in $found) { $store.Remove($cert) }
            }
            finally {
                $store.Close()
            }
            Write-Host "Removed imported Authenticode certificate $thumb from CurrentUser\My."
        }
        catch {
            Write-Host "::warning::Failed to remove imported signing certificate: $($_.Exception.Message)"
        }
    }
    if (Test-Path -LiteralPath $work) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

switch ($PSCmdlet.ParameterSetName) {
    "Probe" { Invoke-Probe }
    "Setup" { Invoke-Setup }
    "Cleanup" { Invoke-Cleanup }
    "Verify" {
        foreach ($file in $Path) { Invoke-VerifyFile $file }
    }
    "Sign" {
        $mode = Get-SigningMode
        if ($mode -eq "none") {
            Write-Host "[windows-sign] Signing mode 'none': leaving $($Path -join ', ') unsigned."
            exit 0
        }
        foreach ($file in $Path) { Invoke-SignFile $file $mode }
    }
}
