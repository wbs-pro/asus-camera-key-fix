# Prints the ASUS firmware event code (AsusAtkWmiEvent EventID) of each special key you press,
# so you can check which code your camera key sends. Press Ctrl+C to stop.
# On most ASUS laptops the camera key is 0x85. If yours differs, set $CameraKeyEventId in
# F11CameraToggle.ps1. Run from an ordinary PowerShell window; no admin needed.
param([int]$Seconds = 60)

$w = New-Object System.Management.ManagementEventWatcher ('root\wmi', 'SELECT * FROM AsusAtkWmiEvent')
$w.Options.Timeout = [TimeSpan]::FromSeconds(1)
$end = (Get-Date).AddSeconds($Seconds)
"Press the camera key (and any other Fn keys) within $Seconds s..."
while ((Get-Date) -lt $end) {
    try {
        $e = $w.WaitForNextEvent()
        '{0:HH:mm:ss.fff}  EventID 0x{1:X2}' -f (Get-Date), [int]$e['EventID']
    } catch [System.Management.ManagementException] {
        if ($_.Exception.ErrorCode -ne 'Timedout') { throw }
    }
}
$w.Stop()
