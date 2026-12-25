# Installs F11CameraToggle: copies the watcher to Program Files (admin-only write) and registers
# a sign-in task that runs it elevated, hidden, for the given user. Asks for elevation if needed.
#   .\Install.ps1                 install for the current user
#   .\Install.ps1 -User DOMAIN\me install for another account (run from an admin session)
#   .\Install.ps1 -InvertLights   key lights on = camera/microphone on (ASUS does the opposite)
param([string]$User = "$env:USERDOMAIN\$env:USERNAME", [switch]$InvertLights)

$ErrorActionPreference = 'Stop'
$src  = Split-Path -Parent $MyInvocation.MyCommand.Path
$dest = Join-Path $env:ProgramFiles 'F11CameraToggle'
$task = 'F11CameraToggle'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host 'Asking for administrator rights...'
    $relaunch = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-NoExit', '-File', "`"$($MyInvocation.MyCommand.Path)`"", '-User', "`"$User`"")
    if ($InvertLights) { $relaunch += '-InvertLights' }
    Start-Process powershell.exe -Verb RunAs -ArgumentList $relaunch
    return   # the elevated window shows the result
}

if (-not (Get-CimClass -Namespace root\wmi -ClassName AsusAtkWmiEvent -ErrorAction SilentlyContinue)) {
    throw 'AsusAtkWmiEvent was not found. This tool needs an ASUS laptop with the ASUS System Control Interface (ATK) driver installed.'
}

# Stop any running copy so a reinstall picks up the new script.
Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
  Where-Object { $_.CommandLine -match 'F11CameraToggle\.ps1' } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

New-Item -ItemType Directory -Path $dest -Force | Out-Null
Copy-Item (Join-Path $src 'F11CameraToggle.ps1') $dest -Force
Copy-Item (Join-Path $src 'Uninstall.ps1') $dest -Force

# The watcher writes its log as administrator, so only administrators may change the log folder.
$logDir = Join-Path $env:ProgramData 'F11CameraToggle'
$dir = New-Item -ItemType Directory -Path $logDir -Force
if ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "$logDir is a link to another folder. Remove it and run this again." }
$acl = New-Object Security.AccessControl.DirectorySecurity
$acl.SetAccessRuleProtection($true, $false)
$acl.SetOwner([Security.Principal.SecurityIdentifier]'S-1-5-32-544')
foreach ($r in @(@('S-1-5-18', 'FullControl'), @('S-1-5-32-544', 'FullControl'), @('S-1-5-32-545', 'ReadAndExecute'))) {   # SYSTEM, Administrators, Users
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule(
        [Security.Principal.SecurityIdentifier]$r[0], $r[1], 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
}
Set-Acl -Path $logDir -AclObject $acl

$ps     = Join-Path $env:windir 'System32\WindowsPowerShell\v1.0\powershell.exe'
# Start from the ASUS meaning, in case an earlier install had the lights inverted.
& $ps -NoProfile -ExecutionPolicy Bypass -File "$dest\F11CameraToggle.ps1" -Mode ResetLights | Out-Null
$lights = if ($InvertLights) { ' -InvertLights' } else { '' }

# conhost --headless keeps a console window from flashing up at sign-in.
$action = New-ScheduledTaskAction -Execute (Join-Path $env:windir 'System32\conhost.exe') `
            -Argument "--headless `"$ps`" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$dest\F11CameraToggle.ps1`"$lights"
$trigger   = New-ScheduledTaskTrigger -AtLogOn -User $User
$principal = New-ScheduledTaskPrincipal -UserId $User -LogonType Interactive -RunLevel Highest
$settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
               -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) `
               -MultipleInstances IgnoreNew -StartWhenAvailable

Register-ScheduledTask -TaskName $task -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
  -Description 'Makes the ASUS camera key switch Windows camera access off/on. Remove with Uninstall.ps1 in the same folder.' -Force | Out-Null
Start-ScheduledTask -TaskName $task
Start-Sleep -Seconds 3
"Installed to $dest for $User"
"Task state: $((Get-ScheduledTask -TaskName $task).State)"
"Log: $env:ProgramData\F11CameraToggle\watcher.log"
