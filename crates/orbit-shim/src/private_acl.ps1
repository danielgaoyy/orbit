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
$rules = $acl.GetAccessRules($true,$true,$sid)
$ids = @($rules | ForEach-Object { $_.IdentityReference.Value })
$full = @('S-1-5-18','S-1-5-32-544')
if (!$local) { $full += $me }
if ($owner -match '^S-1-(5-21|12-1)-') { $full += $owner }
$modify = @()
if ($ids -contains $daemon -or $env:ORBIT_ACL_SERVICE -eq 'orbit-daemon') { $modify += $daemon }
if ($ids -contains $relay -or $env:ORBIT_ACL_SERVICE -eq 'orbit-relay') { $modify += $relay }
if ($local) {
    if (!$modify.Count) { throw 'Missing Orbit service grant' }
    # A protected home created while elevated may be owned by Administrators.
    # A service-created child may be owned by LocalService. Both retain the
    # designated interactive full-control grant from the installer.
    if ($owner -in @($me,'S-1-5-32-544','S-1-5-18')) {
        $interactive = @($ids | Where-Object { $_ -match '^S-1-(5-21|12-1)-' } | Select-Object -Unique)
        if ($interactive.Count -ne 1) { throw 'Ambiguous interactive Orbit owner' }
        $full += $interactive
    }
}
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
if ($acl.AreAccessRulesProtected -and (Test-Private $acl)) { exit 0 }
$acl.SetAccessRuleProtection($true,$false)
foreach ($rule in $acl.GetAccessRules($true,$false,$sid)) { $acl.RemoveAccessRuleSpecific($rule) }
foreach ($id in ($full + $modify)) {
    $rights = if ($modify -contains $id) { 'Modify' } else { 'FullControl' }
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        [Security.Principal.SecurityIdentifier]::new($id),$rights,$flags,'None','Allow'))
}
Set-Acl -LiteralPath $p -AclObject $acl
$verified = Get-Acl -LiteralPath $p
if (!$verified.AreAccessRulesProtected -or !(Test-Private $verified)) { throw 'ACL verification failed' }
