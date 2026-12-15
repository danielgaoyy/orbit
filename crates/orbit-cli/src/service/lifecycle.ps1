$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
$scheduler = New-Object -ComObject Schedule.Service
$scheduler.Connect()
$folder = $scheduler.GetFolder('\')
$mode = $env:ORBIT_ACTION
if ($mode -eq 'list' -or $mode -eq 'dev-check') {
    $tasks = @()
    $dev = '[\\/]target[\\/](debug|release)[\\/]'
    foreach ($task in $folder.GetTasks(1)) {
        if ($task.Name -ne $env:ORBIT_LEGACY -and !$task.Name.StartsWith($env:ORBIT_PREFIX,[StringComparison]::OrdinalIgnoreCase)) { continue }
        $def = $task.Definition
        if ($mode -eq 'dev-check') {
            foreach ($a in $def.Actions) {
                if ($a.Path -match $dev -or $a.Arguments -match $dev) { 'dev'; exit 0 }
            }
            continue
        }
        if ($def.Actions.Count -ne 1 -or $def.Actions.Item(1).Type -ne 0) { continue }
        $user = $def.Principal.UserId
        if (!$user) { continue }
        if ($user -notlike 'S-1-*') {
            $user = [Security.Principal.NTAccount]::new($user).Translate([Security.Principal.SecurityIdentifier]).Value
        }
        $tasks += ,@($task.Name,$user,$task.Xml)
    }
    if ($mode -eq 'dev-check') {
        $service = Get-CimInstance Win32_Service -Filter ("Name='" + $env:ORBIT_SCM + "'")
        if ($service -and $service.PathName -match $dev) { 'dev' } else { 'prod' }
    } else {
        ConvertTo-Json -InputObject $tasks -Compress -Depth 4
    }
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
# TASK_UPDATE, preserving the original principal, triggers and home. Never stop the job.
$null = $folder.RegisterTaskDefinition($task.Name,$def,4,$def.Principal.UserId,$null,$def.Principal.LogonType)
