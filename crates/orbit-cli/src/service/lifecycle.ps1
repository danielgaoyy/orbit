$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$sid = $identity.User.Value
$mode = $env:ORBIT_ACTION
$dev = '[\\/]target[\\/](debug|release)[\\/]'
function Normal([string]$path) {
    if (!$path) { return '' }
    $path = $path.Replace('/','\') -replace '^\\\\\?\\',''
    if ($path -notmatch '^[a-z]:\\') { return '' }
    [IO.Path]::GetFullPath($path).TrimEnd('\')
}
function Same-Home([string]$arguments,[bool]$machine) {
    $tokens = @([regex]::Matches($arguments,'(?:[^"\s]|"[^"]*")+') | ForEach-Object { $_.Value.Replace('"','') })
    $homeArg = $null
    $positional = @()
    for ($i=0; $i -lt $tokens.Count; $i++) {
        $arg = $tokens[$i]
        if ($arg -eq '--home' -or $arg.StartsWith('--home=')) {
            if ($null -ne $homeArg) { return $false }
            if ($arg -eq '--home') {
                $i++
                if ($i -ge $tokens.Count) { return $false }
                $homeArg = $tokens[$i]
            } else { $homeArg = $arg.Substring(7) }
        } else { $positional += $arg }
    }
    if ($null -eq $homeArg) { $homeArg = Join-Path $env:USERPROFILE '.orbit' }
    if ((Normal $homeArg) -ne $env:ORBIT_REQUEST_HOME) { return $false }
    if ($machine) { return ($positional.Count -ge 2 -and $positional[0] -eq 'service-run' -and $positional[1] -eq $env:ORBIT_ROLE) }
    return ($positional.Count -ge 1 -and $positional[0] -eq 'daemon')
}
function Principal-Sid([string]$name) {
    if (!$name) { return '' }
    if ($name -like 'S-1-*') { return $name }
    try { return [Security.Principal.NTAccount]::new($name).Translate([Security.Principal.SecurityIdentifier]).Value }
    catch [Security.Principal.IdentityNotMappedException] { return '' }
}
$service = Get-CimInstance Win32_Service -Filter ("Name='" + $env:ORBIT_SCM + "'")
$matched = $false
if ($service -and $service.PathName -match '^\s*(?:"([^"]+)"|(\S+))(\s+.+)$') {
    $source = Normal ($Matches[1] + $Matches[2])
    $suffix = $Matches[3]
    $key = 'HKLM:\SYSTEM\CurrentControlSet\Services\' + $env:ORBIT_SCM
    $registration = Get-ItemProperty -LiteralPath $key
    $owner = $registration.OrbitOwnerSid
    $account = $service.StartName
    $systemService = $account -in @('NT AUTHORITY\LocalService','NT AUTHORITY\LOCAL SERVICE','LocalSystem','NT AUTHORITY\SYSTEM','S-1-5-18','S-1-5-19')
    if (!$systemService) {
        $accountSid = Principal-Sid $account
        if ($accountSid -ne $sid) { $owner = 'conflict' }
        elseif (!$owner) { $owner = $accountSid }
    }
    if ($registration.OrbitHome -and (Normal $registration.OrbitHome) -ne $env:ORBIT_REQUEST_HOME) { $owner = 'conflict' }
    if (!$owner -and (Test-Path -LiteralPath $env:ORBIT_REQUEST_HOME)) {
        $owner = (Get-Acl -LiteralPath $env:ORBIT_REQUEST_HOME).GetOwner([Security.Principal.SecurityIdentifier]).Value
    }
    $matched = $owner -eq $sid -and $source -like '*\orbit.exe' -and (Same-Home $suffix $true)
}
if ($mode -eq 'inspect') {
    if (!$service) { 'absent' }
    elseif ($matched -and $source -eq (Normal $env:ORBIT_INSTALL)) { 'match' }
    else { 'conflict' }
    exit 0
}
if ($mode -eq 'scm-migrate') {
    if (!$matched -or $source -ne (Normal $env:ORBIT_INSTALL)) { throw 'SCM registration changed' }
    $result = Invoke-CimMethod -InputObject $service -MethodName Change -Arguments @{PathName=('"'+$env:ORBIT_STABLE+'"'+$suffix)}
    if ($result.ReturnValue -ne 0) { throw "SCM migration failed ($($result.ReturnValue)). Run as Administrator." }
    exit 0
}
$scheduler = New-Object -ComObject Schedule.Service
$scheduler.Connect()
$folder = $scheduler.GetFolder('\')
if ($mode -eq 'list' -or $mode -eq 'dev-check') {
    $tasks = @()
    foreach ($task in $folder.GetTasks(1)) {
        $pattern = '^'+[regex]::Escape($env:ORBIT_PREFIX+$sid+'-')+'[0-9a-f]{16}$'
        if ($task.Name -ne $env:ORBIT_LEGACY -and $task.Name -notmatch $pattern) { continue }
        $def = $task.Definition
        if ($def.Actions.Count -ne 1 -or $def.Actions.Item(1).Type -ne 0) { continue }
        $user = Principal-Sid $def.Principal.UserId
        if ($user -ne $sid) { continue }
        $a = $def.Actions.Item(1)
        $exe = $a.Path.Trim('"')
        $arguments = $a.Arguments
        if ($exe -match '(^|\\)conhost\.exe$' -and $arguments -match '^--headless\s+"([^"]+)"\s+(.+)$') {
            $exe = $Matches[1]
            $arguments = $Matches[2]
        }
        if ($exe -notmatch '[\\/]orbit\.exe$' -or !(Same-Home $arguments $false)) { continue }
        if ($mode -eq 'dev-check' -and $exe -match $dev) { 'dev'; exit 0 }
        $tasks += ,@($task.Name,$user,$task.Xml)
    }
    if ($mode -eq 'dev-check') {
        if ($matched -and $source -match $dev) { 'dev' } else { 'prod' }
    } else { ConvertTo-Json -InputObject $tasks -Compress -Depth 4 }
    exit 0
}
$task = $folder.GetTask($env:ORBIT_TASK)
if ($task.Xml -cne [Console]::In.ReadToEnd()) { throw 'Task changed during migration' }
if ($mode -eq 'uninstall-cleanup') {
    $folder.DeleteTask($task.Name,0)
    exit 0
}
$def = $task.Definition
$a = $def.Actions.Item(1)
if ($a.Path.Trim('"') -eq $env:ORBIT_INSTALL) {
    $a.Path = $env:ORBIT_STABLE
} else {
    $prefix = '--headless "' + $env:ORBIT_INSTALL + '"'
    if (!$a.Arguments.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)) { throw 'Unexpected task action' }
    $a.Arguments = '--headless "' + $env:ORBIT_STABLE + '"' + $a.Arguments.Substring($prefix.Length)
}
$null = $folder.RegisterTaskDefinition($task.Name,$def,4,$def.Principal.UserId,$null,$def.Principal.LogonType)
