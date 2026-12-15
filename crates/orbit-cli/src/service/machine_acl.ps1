$ErrorActionPreference = 'Stop'
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'SCM runtime changes require elevation. Run Orbit as Administrator.'
}
$p = $env:ORBIT_MACHINE_PATH
$item = Get-Item -LiteralPath $p -Force
if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unsafe runtime reparse point' }
$sid = [Security.Principal.SecurityIdentifier]
$admin = 'S-1-5-32-544'
$flags = if ($item.PSIsContainer) { 'ContainerInherit,ObjectInherit' } else { 'None' }
$acl = Get-Acl -LiteralPath $p
$acl.SetOwner([Security.Principal.SecurityIdentifier]::new($admin))
$acl.SetAccessRuleProtection($true,$false)
foreach ($ace in $acl.GetAccessRules($true,$false,$sid)) { $acl.RemoveAccessRuleSpecific($ace) }
$expected = @{}
foreach ($id in @($admin,'S-1-5-18','S-1-5-19')) {
    $rights = if ($id -eq 'S-1-5-19') { 'ReadAndExecute' } else { 'FullControl' }
    $rule = [Security.AccessControl.FileSystemAccessRule]::new([Security.Principal.SecurityIdentifier]::new($id),$rights,$flags,'None','Allow')
    $expected[$id] = $rule.FileSystemRights
    $acl.AddAccessRule($rule)
}
Set-Acl -LiteralPath $p -AclObject $acl
$verified = Get-Acl -LiteralPath $p
if (!$verified.AreAccessRulesProtected -or $verified.GetOwner($sid).Value -ne $admin) { throw 'Invalid runtime owner or inheritance' }
foreach ($ace in $verified.GetAccessRules($true,$true,$sid)) {
    $id = $ace.IdentityReference.Value
    if (!$expected.ContainsKey($id) -or $ace.AccessControlType -ne 'Allow' -or $ace.IsInherited -or
        $ace.InheritanceFlags -ne [Security.AccessControl.InheritanceFlags]$flags -or
        $ace.PropagationFlags -ne 'None' -or $ace.FileSystemRights -ne $expected[$id]) { throw 'Unexpected runtime ACE' }
    $expected.Remove($id)
}
if ($expected.Count) { throw 'Incomplete runtime DACL' }
