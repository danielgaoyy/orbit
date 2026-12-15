# Inputs arrive as data through the environment. Never interpolate paths into commands.
$ErrorActionPreference = 'Stop'
$p = $env:ORBIT_ACL_PATH
$item = Get-Item -Force -LiteralPath $p
if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Refusing reparse point' }
$acl = Get-Acl -LiteralPath $p
$sid = [Security.Principal.SecurityIdentifier]
$me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$owner = $acl.GetOwner($sid).Value
$local = $me -eq 'S-1-5-19'
# Stable NT SERVICE SIDs (SHA1 of uppercase UTF-16 service name, as in sc showsid).
$daemon = 'S-1-5-80-193592288-2875899419-1040574037-731920331-2216513003'
$relay = 'S-1-5-80-1308913816-1658725882-3234027781-3888551443-82362252'
$full = @('S-1-5-18','S-1-5-32-544')
$modify = @()
$role = $env:ORBIT_ACL_SERVICE
$reclaim = $false
if (!$local -and ($role -like 'registered-*' -or $role -like 'revoke-*' -or $owner -eq 'S-1-5-19')) {
    # Trust only the elevated installer's explicit registration, never existing file ACEs.
    $serviceName = $role -replace '^(registered-|revoke-)',''
    if ($serviceName -notin @('orbit-daemon','orbit-relay')) { throw 'Unexpected private service owner' }
    $key = 'HKLM:\SYSTEM\CurrentControlSet\Services\'+$serviceName
    $registration = if (Test-Path -LiteralPath $key) { Get-ItemProperty -LiteralPath $key }
    $root = $registration.OrbitHome
    $inScope = $root -and $registration.OrbitOwnerSid -eq $me -and
        ($p -eq $root -or $p.StartsWith(($root+'\'),[StringComparison]::OrdinalIgnoreCase))
    if ($serviceName -eq 'orbit-relay') {
        $inScope = $inScope -and ($p -eq ($root+'\relay.json') -or $p.StartsWith(($root+'\relay.json.tmp.'),[StringComparison]::OrdinalIgnoreCase))
    }
    if ($owner -eq 'S-1-5-19' -and $inScope) { $reclaim = $true }
    if ($role -like 'revoke-*' -or !$inScope) { $role = '' } else { $role = $serviceName }
}
if ($local) {
    # A service cannot choose its identity from the object's existing DACL.
    $groups = [Security.Principal.WindowsIdentity]::GetCurrent().Groups.Value
    if ($groups -contains $daemon) { $role = 'orbit-daemon' }
    elseif ($groups -contains $relay) { $role = 'orbit-relay' }
    else { throw 'No authenticated Orbit service SID' }
    $expected = (Get-ItemProperty -LiteralPath ('HKLM:\SYSTEM\CurrentControlSet\Services\'+$role) -Name OrbitOwnerSid).OrbitOwnerSid
    if ($expected -notmatch '^S-1-(5-21|12-1)-[0-9-]+$') { throw 'Missing installed owner SID' }
    $full += $expected
} else { $full += $me }
if ($role -eq 'orbit-daemon') { $modify += $daemon }
elseif ($role -eq 'orbit-relay') { $modify += $relay }
elseif ($role) { throw 'Unexpected service role' }
if ($reclaim) { $acl.SetOwner([Security.Principal.SecurityIdentifier]::new($me)) }
if (!$reclaim -and $owner -notin $full -and !($local -and $owner -eq $me)) { throw 'Unexpected foreign Orbit owner' }
$full = @($full | Select-Object -Unique)
$flags = if ($item.PSIsContainer) { 'ContainerInherit,ObjectInherit' } else { 'None' }
function Test-Private($descriptor) {
    $seen = @()
    foreach ($ace in $descriptor.GetAccessRules($true,$true,$sid)) {
        $id = $ace.IdentityReference.Value
        if ($ace.AccessControlType -ne 'Allow' -or $ace.PropagationFlags -ne 'None') { return $false }
        if ($full -contains $id) {
            if ($ace.FileSystemRights -ne [Security.AccessControl.FileSystemRights]::FullControl) { return $false }
        } elseif ($modify -contains $id) {
            if ([int]$ace.FileSystemRights -ne 0x1301bf) { return $false }
        } else { return $false }
        if ($ace.InheritanceFlags -ne [Security.AccessControl.InheritanceFlags]$flags) { return $false }
        $seen += $id
    }
    foreach ($id in ($full + $modify)) { if ($seen -notcontains $id) { return $false } }
    return $true
}
# LocalService has Modify, not WRITE_DAC. Verify the installed ACL without rewriting it.
if ($local) {
    if (!(Test-Private $acl)) { throw 'Invalid service ACL. Reinstall the Orbit service as Administrator.' }
    exit 0
}
if (!$reclaim -and $acl.AreAccessRulesProtected -and (Test-Private $acl)) { exit 0 }
$acl.SetAccessRuleProtection($true,$false)
foreach ($rule in $acl.GetAccessRules($true,$false,$sid)) { $acl.RemoveAccessRuleSpecific($rule) }
foreach ($id in ($full + $modify)) {
    $rights = if ($modify -contains $id) { 'Modify' } else { 'FullControl' }
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        [Security.Principal.SecurityIdentifier]::new($id),$rights,$flags,'None','Allow'))
}
Set-Acl -LiteralPath $p -AclObject $acl
$verified = Get-Acl -LiteralPath $p
if ($verified.GetOwner($sid).Value -notin $full -or !$verified.AreAccessRulesProtected -or !(Test-Private $verified)) { throw 'ACL verification failed' }
