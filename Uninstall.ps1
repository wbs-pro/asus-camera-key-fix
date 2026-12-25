# Removes F11CameraToggle: stops and deletes the sign-in task, turns Windows camera access back
# on and deletes the installed files. Asks for elevation if needed. The log is kept.
$ErrorActionPreference = 'Continue'
$task = 'F11CameraToggle'
$dest = Join-Path $env:ProgramFiles 'F11CameraToggle'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host 'Asking for administrator rights...'
    Start-Process powershell.exe -Verb RunAs -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-NoExit', '-File', "`"$($MyInvocation.MyCommand.Path)`""
    return   # the elevated window shows the result
}

Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
  Where-Object { $_.CommandLine -match 'F11CameraToggle\.ps1' } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue

# Turn "Camera access" back on the same way Settings does, so the camera is not left off.
$script = Join-Path $dest 'F11CameraToggle.ps1'
if (-not (Test-Path $script)) { $script = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'F11CameraToggle.ps1' }
if (Test-Path $script) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script -Mode On
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script -Mode ResetLights   # undo -InvertLights
}

# Leave the folder before deleting it, in case this script runs from there.
Set-Location $env:SystemRoot
Remove-Item $dest -Recurse -Force -ErrorAction SilentlyContinue
"F11CameraToggle removed; camera access is on."
"Log kept at $env:ProgramData\F11CameraToggle\watcher.log (delete it if you like)."
