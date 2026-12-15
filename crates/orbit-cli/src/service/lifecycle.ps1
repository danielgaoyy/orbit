$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$sid = $identity.User.Value
$mode = $env:ORBIT_ACTION
$dev = '[\\/]target[\\/](debug|release)[\\/]'
function Normal([string]$path) {
    if (!$path) { return '' }
    $path = $path.Trim().Replace('/','\')
    $isUnc = $false
    if ($path -match '^\\\\\?\\UNC\\(.+)$') {
        $path = '\\' + $Matches[1]
        $isUnc = $true
    } else {
        $path = $path -replace '^\\\\\?\\',''
    }
    if ($path -match '^([a-zA-Z]:)\\(.*)$') {
        $prefix = $Matches[1].ToUpperInvariant()
        $rest = $Matches[2]
    } elseif ($path -match '^\\\\([^\\]+)\\([^\\]+)(?:\\(.*))?$') {
        $prefix = '\\' + $Matches[1] + '\' + $Matches[2]
        $rest = $Matches[3]
        $isUnc = $true
    } else {
        return ''
    }
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($seg in ($rest -split '\\')) {
        if (!$seg -or $seg -eq '.') { continue }
        if ($seg -eq '..') {
            if ($parts.Count -gt 0) { $parts.RemoveAt($parts.Count - 1) }
            continue
        }
        $parts.Add($seg)
    }
    if ($parts.Count -eq 0) {
        if ($isUnc) { return $prefix }
        return $prefix + '\'
    }
    return $prefix + '\' + ($parts -join '\')
}
function Split-WinArgs([string]$cmd) {
    $argsOut = New-Object System.Collections.Generic.List[string]
    if (!$cmd) { return ,@() }
    $len = $cmd.Length
    $i = 0
    while ($i -lt $len) {
        while ($i -lt $len -and [char]::IsWhiteSpace($cmd[$i])) { $i++ }
        if ($i -ge $len) { break }
        $sb = New-Object System.Text.StringBuilder
        $inQuotes = $false
        while ($i -lt $len) {
            $c = $cmd[$i]
            if ($c -eq '\') {
                $slashes = 0
                while ($i -lt $len -and $cmd[$i] -eq '\') { $slashes++; $i++ }
                if ($i -lt $len -and $cmd[$i] -eq '"') {
                    $null = $sb.Append('\', [int][Math]::Floor($slashes / 2))
                    if (($slashes % 2) -eq 1) {
                        $null = $sb.Append('"')
                    } else {
                        $inQuotes = !$inQuotes
                    }
                    $i++
                } else {
                    $null = $sb.Append('\', $slashes)
                }
            } elseif ($c -eq '"') {
                if ($inQuotes -and ($i + 1) -lt $len -and $cmd[$i + 1] -eq '"') {
                    $null = $sb.Append('"')
                    $i += 2
                } else {
                    $inQuotes = !$inQuotes
                    $i++
                }
            } elseif (!$inQuotes -and [char]::IsWhiteSpace($c)) {
                break
            } else {
                $null = $sb.Append($c)
                $i++
            }
        }
        $argsOut.Add($sb.ToString())
    }
    return ,$argsOut.ToArray()
}
function Same-Home([string]$arguments,[bool]$machine) {
    $tokens = Split-WinArgs $arguments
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
        } elseif ($arg -notin @('--json','--via-relay')) { $positional += $arg }
    }
    if ($null -eq $homeArg) { $homeArg = Join-Path $env:USERPROFILE '.orbit' }
    if ((Normal $homeArg) -ne (Normal $env:ORBIT_REQUEST_HOME)) { return $false }
    if ($machine) { return ($positional.Count -eq 2 -and $positional[0] -eq 'service-run' -and $positional[1] -eq $env:ORBIT_ROLE) }
    return ($positional.Count -eq 1 -and $positional[0] -eq 'daemon')
}
function Principal-Sid([string]$name) {
    if (!$name) { return '' }
    if ($name -like 'S-1-*') { return $name }
    try { return [Security.Principal.NTAccount]::new($name).Translate([Security.Principal.SecurityIdentifier]).Value }
    catch [Security.Principal.IdentityNotMappedException] { return '' }
}
# Read-only discovery deliberately bypasses the owner, name and role filters used for mutation.
function Matches-InstallExe([string]$image, [string]$arguments, [string]$target) {
    $expandedImage = [Environment]::ExpandEnvironmentVariables($image.Trim().Trim('"'))
    if ((Normal $expandedImage) -eq $target) { return $true }
    $expandedArgs = [Environment]::ExpandEnvironmentVariables($arguments)
    if (!$expandedArgs) { return $false }
    foreach ($tok in (Split-WinArgs $expandedArgs)) {
        $cand = $tok.Trim("'")
        if ((Normal $cand) -eq $target) { return $true }
        $eqIdx = $cand.IndexOf('=')
        if ($eqIdx -gt 0 -and (Normal $cand.Substring($eqIdx + 1).Trim("'`"")) -eq $target) { return $true }
    }
    # Also detect unquoted, verbatim-prefixed, apostrophe-containing, and nested-quoted executable spans.
    $spanPatterns = @(
        '(?:^|[\s"=])((?:(?:\\\\\?\\)?[a-zA-Z]:[\\/]|\\\\\?\\UNC\\[^\\\s":]+\\|\\\\[^\\\s":]+\\)[^":\r\n]*?\.exe)(?=$|[\s"''])',
        '''((?:(?:\\\\\?\\)?[a-zA-Z]:[\\/]|\\\\\?\\UNC\\[^\\\s"'':]+\\|\\\\[^\\\s"'':]+\\)[^"'':\r\n]*?\.exe)'''
    )
    foreach ($pat in $spanPatterns) {
        foreach ($m in [regex]::Matches($expandedArgs, $pat, [Text.RegularExpressions.RegexOptions]::IgnoreCase)) {
            if ((Normal $m.Groups[1].Value) -eq $target) { return $true }
        }
    }
    return $false
}
function Install-Reference([string]$image, [string]$arguments, [string]$registration, [string]$principal) {
    $target = Normal $env:ORBIT_INSTALL
    if (!$target) { throw 'Cannot verify installation path for registration discovery' }
    if (!(Matches-InstallExe $image $arguments $target)) { return }
    # Never expose unrelated command-line arguments in diagnostics.
    $homeLabel = 'default'
    $expandedArgs = [Environment]::ExpandEnvironmentVariables($arguments)
    $homeSources = @($expandedArgs)
    if ($expandedArgs -match '(?i)(?:^|\s)/(?:c|k)\s+"(.+)"\s*$') {
        $homeSources += $Matches[1]
    }
    foreach ($src in $homeSources) {
        $tokens = Split-WinArgs $src
        for ($i = 0; $i -lt $tokens.Count; $i++) {
            $tok = $tokens[$i]
            if ($tok -eq '--home' -and ($i + 1) -lt $tokens.Count) {
                $homeLabel = $tokens[$i + 1].Trim("'")
                break
            } elseif ($tok.StartsWith('--home=')) {
                $homeLabel = $tok.Substring(7).Trim("'")
                break
            }
        }
        if ($homeLabel -ne 'default') { break }
    }
    "$registration (principal=$principal, home=$homeLabel)"
}
function Install-References {
    foreach ($svc in (Get-CimInstance Win32_Service -ErrorAction Stop)) {
        if ($svc.PathName -match '^\s*(?:"([^"]+)"|(\S+))') {
            Install-Reference ($Matches[1] + $Matches[2]) $svc.PathName "service $($svc.Name)" $svc.StartName
        }
    }
    # Query all folders and all actions, including hidden and multi-action tasks.
    foreach ($scheduled in (Get-ScheduledTask -ErrorAction Stop)) {
        $principal = $scheduled.Principal.UserId
        if (!$principal) { $principal = $scheduled.Principal.GroupId }
        foreach ($action in $scheduled.Actions) {
            if (!$action.Execute) { continue }
            $ref = Install-Reference $action.Execute $action.Arguments "task $($scheduled.TaskPath)$($scheduled.TaskName)" $principal
            if ($ref) { $ref; break }
        }
    }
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
if ($mode -in @('list','dev-check','status')) {
    $names = @()
    $isDev = $matched -and $source -match $dev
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
        if ($exe -match '(^|[\\/])conhost\.exe$') {
            $parts = Split-WinArgs $arguments
            if ($parts.Count -ge 2 -and $parts[0] -eq '--headless') {
                $exe = $parts[1]
                if ($arguments -match '^\s*--headless\s+(?:"(?:\\"|[^"])*"|\S+)\s*(.*)$') {
                    $arguments = $Matches[1]
                }
            }
        }
        if ($exe -notmatch '[\\/]orbit\.exe$' -or !(Same-Home $arguments $false)) { continue }
        if ($mode -eq 'dev-check' -and $exe -match $dev) { 'dev'; exit 0 }
        if ($mode -eq 'status') {
            $image = Normal $exe
            if (!$image -or !(Test-Path -LiteralPath $image -PathType Leaf)) { continue }
            $names += $task.Name
            if ($image -match $dev) { $isDev = $true }
        } else { $tasks += ,@($task.Name,$user,$task.Xml) }
    }
    if ($mode -eq 'status') {
        $refs = @()
        if ($env:ORBIT_INSTALL) { $refs = @(Install-References) }
        $sameInstall = $matched -and $env:ORBIT_INSTALL -and $source -eq (Normal $env:ORBIT_INSTALL)
        $admin = [Security.Principal.WindowsPrincipal]::new($identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        $live = $false
        if ($env:ORBIT_VERIFIED_PID -match '^[1-9][0-9]*$') {
            $proc = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $env:ORBIT_VERIFIED_PID)
            if ($proc -and [DateTimeOffset]::new($proc.CreationDate).ToUnixTimeSeconds() -eq [long]$env:ORBIT_VERIFIED_START) {
                $principal = Invoke-CimMethod -InputObject $proc -MethodName GetOwnerSid
                $live = ($principal.ReturnValue -eq 0 -and $principal.Sid -eq $sid) -or ($matched -and $service.ProcessId -eq $proc.ProcessId)
                if ($live -and $proc.ExecutablePath -match $dev) { $isDev = $true }
            }
        }
        [ordered]@{
            has_supervisor = ($matched -or $names.Count -gt 0)
            has_live_daemon = $live
            is_dev = $isDev
            scm_matches_install_dir = $sameInstall
            install_dir_refs_remaining = ($refs.Count -gt 0)
            install_dir_ref_count = $refs.Count
            install_dir_refs = $refs
            requires_elevation_for_install_dir = ($sameInstall -and !$admin)
            task_names = $names
        } | ConvertTo-Json -Compress
    } elseif ($mode -eq 'dev-check') {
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
$installNorm = Normal $env:ORBIT_INSTALL
if ((Normal $a.Path.Trim('"')) -eq $installNorm) {
    $a.Path = $env:ORBIT_STABLE
} else {
    $parts = Split-WinArgs $a.Arguments
    if ($parts.Count -lt 2 -or $parts[0] -ne '--headless' -or (Normal $parts[1]) -ne $installNorm) { throw 'Unexpected task action' }
    if ($a.Arguments -notmatch '^(\s*--headless\s+)(?:"(?:\\"|[^"])*"|\S+)(.*)$') { throw 'Unexpected task action' }
    $a.Arguments = $Matches[1] + '"' + $env:ORBIT_STABLE + '"' + $Matches[2]
}
$null = $folder.RegisterTaskDefinition($task.Name,$def,4,$def.Principal.UserId,$null,$def.Principal.LogonType)
