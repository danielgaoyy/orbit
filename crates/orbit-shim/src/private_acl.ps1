# Inputs arrive as data through the environment or stdin. Never interpolate paths into commands.
$ErrorActionPreference = 'Stop'
$hasBatch = -not [string]::IsNullOrWhiteSpace($env:ORBIT_ACL_PATHS_B64)
$hasSingle = -not [string]::IsNullOrWhiteSpace($env:ORBIT_ACL_PATH)
if ($hasBatch -and $hasSingle) { throw 'Ambiguous ACL path input' }
$requireDir = $false
if ($hasBatch) {
    if ($env:ORBIT_ACL_PATHS_B64 -ne 'stdin') { throw 'Unsupported ACL batch mode' }
    $raw = [Console]::In.ReadToEnd().Trim()
    if ([string]::IsNullOrWhiteSpace($raw)) { throw 'Missing ACL paths' }
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $decoded = $utf8.GetString([Convert]::FromBase64String($raw))
    $parsed = ConvertFrom-Json -InputObject $decoded
    if ($null -eq $parsed -or $parsed -isnot [System.Array]) { throw 'Expected JSON array of ACL paths' }
    $entries = @($parsed)
    if ($entries.Count -eq 0) { throw 'Empty ACL paths' }
    $requireDir = $true
} else {
    if (!$hasSingle) { throw 'Missing ACL path' }
    $entries = @([pscustomobject]@{ path = $env:ORBIT_ACL_PATH; dir = $null })
}
$sid = [Security.Principal.SecurityIdentifier]
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$me = $identity.User.Value
$local = $me -eq 'S-1-5-19'
# Stable NT SERVICE SIDs (SHA1 of uppercase UTF-16 service name, as in sc showsid).
$daemon = 'S-1-5-80-193592288-2875899419-1040574037-731920331-2216513003'
$relay = 'S-1-5-80-1308913816-1658725882-3234027781-3888551443-82362252'
$baseRole = $env:ORBIT_ACL_SERVICE
$localRole = ''
$localExpected = ''
if ($local) {
    # A service cannot choose its identity from the object's existing DACL.
    $groups = $identity.Groups.Value
    if ($groups -contains $daemon) { $localRole = 'orbit-daemon' }
    elseif ($groups -contains $relay) { $localRole = 'orbit-relay' }
    else { throw 'No authenticated Orbit service SID' }
    $localExpected = (Get-ItemProperty -LiteralPath ('HKLM:\SYSTEM\CurrentControlSet\Services\'+$localRole) -Name OrbitOwnerSid).OrbitOwnerSid
    if ($localExpected -notmatch '^S-1-(5-21|12-1)-[0-9-]+$') { throw 'Missing installed owner SID' }
}
function Test-Private($descriptor, $expectedFull, $expectedModify, $expectedFlags) {
    $seen = @()
    foreach ($ace in $descriptor.GetAccessRules($true,$true,$sid)) {
        $id = $ace.IdentityReference.Value
        if ($ace.AccessControlType -ne 'Allow' -or $ace.PropagationFlags -ne 'None') { return $false }
        if ($expectedFull -contains $id) {
            if ($ace.FileSystemRights -ne [Security.AccessControl.FileSystemRights]::FullControl) { return $false }
        } elseif ($expectedModify -contains $id) {
            if ([int]$ace.FileSystemRights -ne 0x1301bf) { return $false }
        } else { return $false }
        if ($ace.InheritanceFlags -ne [Security.AccessControl.InheritanceFlags]$expectedFlags) { return $false }
        $seen += $id
    }
    foreach ($id in ($expectedFull + $expectedModify)) { if ($seen -notcontains $id) { return $false } }
    return $true
}
$regCache = @{}
foreach ($entry in $entries) {
    if ($null -eq $entry -or $null -eq $entry.PSObject.Properties['path']) { throw 'Invalid ACL path entry' }
    $p = $entry.path
    if ($p -isnot [string] -or [string]::IsNullOrWhiteSpace($p)) { throw 'Invalid ACL path entry' }
    $item = Get-Item -Force -LiteralPath $p
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Refusing reparse point' }
    $expectedDirProp = $entry.PSObject.Properties['dir']
    if ($requireDir) {
        if ($null -eq $expectedDirProp -or $expectedDirProp.Value -isnot [bool]) {
            throw 'Invalid ACL entry dir flag'
        }
        if ([bool]$item.PSIsContainer -ne $expectedDirProp.Value) {
            throw 'Unexpected private path type'
        }
    } elseif ($null -ne $expectedDirProp -and $null -ne $expectedDirProp.Value) {
        if ($expectedDirProp.Value -isnot [bool] -or [bool]$item.PSIsContainer -ne $expectedDirProp.Value) {
            throw 'Unexpected private path type'
        }
    }
    $acl = Get-Acl -LiteralPath $p
    $owner = $acl.GetOwner($sid).Value
    $full = @('S-1-5-18','S-1-5-32-544')
    $modify = @()
    $role = $baseRole
    $reclaim = $false
    if (!$local -and ($role -like 'registered-*' -or $role -like 'revoke-*' -or $owner -eq 'S-1-5-19')) {
        # Trust only the elevated installer's explicit registration, never existing file ACEs.
        $serviceName = $role -replace '^(registered-|revoke-)',''
        if ($serviceName -notin @('orbit-daemon','orbit-relay')) { throw 'Unexpected private service owner' }
        if (!$regCache.ContainsKey($serviceName)) {
            $key = 'HKLM:\SYSTEM\CurrentControlSet\Services\'+$serviceName
            $regCache[$serviceName] = if (Test-Path -LiteralPath $key) { Get-ItemProperty -LiteralPath $key } else { $null }
        }
        $registration = $regCache[$serviceName]
        $root = if ($null -ne $registration -and $null -ne $registration.PSObject.Properties['OrbitHome']) { $registration.OrbitHome } else { $null }
        $regOwner = if ($null -ne $registration -and $null -ne $registration.PSObject.Properties['OrbitOwnerSid']) { $registration.OrbitOwnerSid } else { $null }
        $inScope = $root -and $regOwner -eq $me -and
            ($p -eq $root -or $p.StartsWith(($root+'\'),[StringComparison]::OrdinalIgnoreCase))
        if ($serviceName -eq 'orbit-relay') {
            $inScope = $inScope -and ($p -eq ($root+'\relay.json') -or $p.StartsWith(($root+'\relay.json.tmp.'),[StringComparison]::OrdinalIgnoreCase))
        }
        if ($owner -eq 'S-1-5-19' -and $inScope) { $reclaim = $true }
        if ($role -like 'revoke-*' -or !$inScope) { $role = '' } else { $role = $serviceName }
    }
    if ($local) {
        $role = $localRole
        $full += $localExpected
    } else { $full += $me }
    if ($role -eq 'orbit-daemon') { $modify += $daemon }
    elseif ($role -eq 'orbit-relay') { $modify += $relay }
    elseif ($role) { throw 'Unexpected service role' }
    if ($reclaim) { $acl.SetOwner([Security.Principal.SecurityIdentifier]::new($me)) }
    if (!$reclaim -and $owner -notin $full -and !($local -and $owner -eq $me)) { throw 'Unexpected foreign Orbit owner' }
    $full = @($full | Select-Object -Unique)
    $flags = if ($item.PSIsContainer) { 'ContainerInherit,ObjectInherit' } else { 'None' }
    # LocalService has Modify, not WRITE_DAC. Verify the installed ACL without rewriting it.
    if ($local) {
        if (!(Test-Private $acl $full $modify $flags)) { throw 'Invalid service ACL. Reinstall the Orbit service as Administrator.' }
        continue
    }
    if (!$reclaim -and $acl.AreAccessRulesProtected -and (Test-Private $acl $full $modify $flags)) { continue }
    $acl.SetAccessRuleProtection($true,$false)
    foreach ($rule in $acl.GetAccessRules($true,$false,$sid)) { $acl.RemoveAccessRuleSpecific($rule) }
    foreach ($id in ($full + $modify)) {
        $rights = if ($modify -contains $id) { 'Modify' } else { 'FullControl' }
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($id),$rights,$flags,'None','Allow'))
    }
    Set-Acl -LiteralPath $p -AclObject $acl
    $verified = Get-Acl -LiteralPath $p
    if ($verified.GetOwner($sid).Value -notin $full -or !$verified.AreAccessRulesProtected -or !(Test-Private $verified $full $modify $flags)) { throw 'ACL verification failed' }
}
