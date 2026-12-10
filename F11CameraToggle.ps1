# F11CameraToggle - makes the ASUS camera key (F11 on many models) turn the camera off and on.
# https://github.com/wbs-pro/asus-camera-key-fix  -  MIT licence. Not affiliated with ASUS.
#
# On some ASUS laptops (found on a ProArt Studiobook H7600ZX) the ASUS helper
# (AsusHotkey.exe -MFCameraCommand) only READS Windows' "Camera access" privacy setting and
# shows a matching popup; it never changes it, and the camera has no hardware privacy control
# for it to use. This watcher listens for the camera key's firmware event (AsusAtkWmiEvent,
# EventID 0x85) and flips "Camera access" (Settings > Privacy & security > Camera) through the
# same interface the Settings app uses, so apps lose (or regain) camera access at once.
#
# The ASUS popup comes from AsusHotkey.exe, which starts on the key press and reads the
# registry mirror of that setting (HKLM ...\ConsentStore\webcam Value) about 0.7 s later.
# Applying the setting takes 0.2-0.6 s, so to make the popup reliably match, the new value is
# first written straight to that registry value (instant; on its own it changes nothing),
# then applied for real through the Settings interface.
#
# Runs elevated as the signed-in user (needed to write the HKLM value).
#   -Mode Watch   (default) listen for the camera key
#   -Mode On      turn camera access on and exit
#   -Mode Off     turn camera access off and exit
#   -Mode Status  print whether camera access is on and exit
param([ValidateSet('Watch', 'On', 'Off', 'Status')][string]$Mode = 'Watch')

$ErrorActionPreference = 'Stop'
$LogDir     = Join-Path $env:ProgramData 'F11CameraToggle'
$LogFile    = Join-Path $LogDir 'watcher.log'
$DebounceMs = 800
$CameraKeyEventId = 0x85   # ASUS camera key; use tools\Find-AsusKeyEvent.ps1 if yours differs
$SettingId  = 'SystemSettings_CapabilityAccess_Camera_SystemGlobal'
$MirrorKey  = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\webcam'

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

// Wraps the Settings app's handler for Privacy & security > Camera > "Camera access".
public static class CameraAccess {
  [DllImport("combase.dll")] static extern int WindowsCreateString([MarshalAs(UnmanagedType.LPWStr)] string s, int len, out IntPtr h);
  [DllImport("combase.dll")] static extern int WindowsDeleteString(IntPtr h);
  [DllImport("combase.dll")] static extern IntPtr WindowsGetStringRawBuffer(IntPtr h, out int len);
  [DllImport("combase.dll")] static extern int RoGetActivationFactory(IntPtr cls, ref Guid iid, out IntPtr f);
  [DllImport("combase.dll")] static extern int RoInitialize(int t);
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern IntPtr LoadLibraryW(string p);
  [DllImport("kernel32.dll", CharSet = CharSet.Ansi)] static extern IntPtr GetProcAddress(IntPtr m, string n);

  [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int GetSettingFn(IntPtr id, out IntPtr item);
  [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int GetHstrFn(IntPtr self, out IntPtr h);
  [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int GetIntFn(IntPtr self, out int v);
  [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int GetBoolFn(IntPtr self, [MarshalAs(UnmanagedType.U1)] out bool v);
  [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int GetValueFn(IntPtr self, IntPtr name, out IntPtr val);
  [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int SetValueFn(IntPtr self, IntPtr name, IntPtr val);
  [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int QIFn(IntPtr self, ref Guid iid, out IntPtr o);
  [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int ReleaseFn(IntPtr self);
  [UnmanagedFunctionPointer(CallingConvention.StdCall)] delegate int CreateBoolFn(IntPtr self, [MarshalAs(UnmanagedType.U1)] bool v, out IntPtr o);

  static GetSettingFn getSetting;
  static IntPtr propertyValueStatics;

  static T Slot<T>(IntPtr obj, int i) where T : class {
    IntPtr vt = Marshal.ReadIntPtr(obj);
    return Marshal.GetDelegateForFunctionPointer(Marshal.ReadIntPtr(vt, i * IntPtr.Size), typeof(T)) as T;
  }
  static void Release(IntPtr p) { if (p != IntPtr.Zero) Slot<ReleaseFn>(p, 2)(p); }
  static IntPtr H(string s) { IntPtr h; Check(WindowsCreateString(s, s.Length, out h), "WindowsCreateString"); return h; }
  static string S(IntPtr h) { int l; IntPtr p = WindowsGetStringRawBuffer(h, out l); return Marshal.PtrToStringUni(p, l); }
  static void Check(int hr, string what) { if (hr != 0) throw new Exception(what + " failed: 0x" + hr.ToString("X8")); }

  static void Init() {
    if (getSetting != null) return;
    RoInitialize(1);
    IntPtr mod = LoadLibraryW(Environment.SystemDirectory + "\\SettingsHandlers_CapabilityAccess.dll");
    if (mod == IntPtr.Zero) throw new Exception("SettingsHandlers_CapabilityAccess.dll not loadable");
    IntPtr fn = GetProcAddress(mod, "GetSetting");
    if (fn == IntPtr.Zero) throw new Exception("GetSetting export not found");
    getSetting = Marshal.GetDelegateForFunctionPointer(fn, typeof(GetSettingFn)) as GetSettingFn;
    Guid pvsIid = new Guid("629bdbc8-d932-4ff4-96b9-8d96c5c1e858");   // IPropertyValueStatics
    IntPtr cls = H("Windows.Foundation.PropertyValue");
    Check(RoGetActivationFactory(cls, ref pvsIid, out propertyValueStatics), "RoGetActivationFactory");
    WindowsDeleteString(cls);
  }

  // ISettingItem (IInspectable): slot 6 get_Id, 13 GetValue, 14 SetValue.
  static IntPtr OpenItem(string id) {
    Init();
    IntPtr hid = H(id), item;
    try { Check(getSetting(hid, out item), "GetSetting"); } finally { WindowsDeleteString(hid); }
    IntPtr hs; Check(Slot<GetHstrFn>(item, 6)(item, out hs), "get_Id");
    string got = S(hs); WindowsDeleteString(hs);
    if (got != id) { Release(item); throw new Exception("Unexpected setting item '" + got + "'; interface changed?"); }
    return item;
  }

  public static bool Get(string id) {
    IntPtr item = OpenItem(id), name = H("Value"), val = IntPtr.Zero, pv = IntPtr.Zero;
    try {
      Check(Slot<GetValueFn>(item, 13)(item, name, out val), "GetValue");
      Guid ipv = new Guid("4bd682dd-7554-40e9-9a9b-82654ede7e62");   // IPropertyValue
      Check(Slot<QIFn>(val, 0)(val, ref ipv, out pv), "QueryInterface(IPropertyValue)");
      int type; Slot<GetIntFn>(pv, 6)(pv, out type);
      if (type != 11) throw new Exception("Setting value is not Boolean (type " + type + ")");
      bool b; Check(Slot<GetBoolFn>(pv, 18)(pv, out b), "GetBoolean");
      return b;
    } finally { Release(pv); Release(val); WindowsDeleteString(name); Release(item); }
  }

  // Returns ms until the handler reported the change done. The handler applies the change
  // asynchronously, so keep the item alive until IsUpdating (slot 12) clears.
  public static int Set(string id, bool on) {
    IntPtr item = OpenItem(id), name = H("Value"), boxed = IntPtr.Zero, cur = IntPtr.Zero;
    var sw = System.Diagnostics.Stopwatch.StartNew();
    try {
      Check(Slot<GetValueFn>(item, 13)(item, name, out cur), "GetValue");   // loads the item's state
      Check(Slot<CreateBoolFn>(propertyValueStatics, 17)(propertyValueStatics, on, out boxed), "CreateBoolean");
      Check(Slot<SetValueFn>(item, 14)(item, name, boxed), "SetValue");
      bool updating = true;
      while (sw.ElapsedMilliseconds < 3000) {
        System.Threading.Thread.Sleep(20);
        if (Slot<GetBoolFn>(item, 12)(item, out updating) != 0 || !updating) break;
      }
      System.Threading.Thread.Sleep(50);
      return (int)sw.ElapsedMilliseconds;
    } finally { Release(cur); Release(boxed); WindowsDeleteString(name); Release(item); }
  }
}
"@

# Write the value the ASUS helper reads, so its popup shows the new state immediately.
function Set-Mirror([bool]$on) {
    try { Set-ItemProperty -Path $MirrorKey -Name Value -Value $(if ($on) { 'Allow' } else { 'Deny' }) }
    catch { Write-Log "Could not pre-write the popup value: $($_.Exception.Message)" }
}

function Write-Log([string]$msg) {
    try {
        if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 512KB) { Move-Item $LogFile "$LogFile.old" -Force }
        "{0:yyyy-MM-dd HH:mm:ss.fff}  {1}" -f (Get-Date), $msg | Add-Content -Path $LogFile -Encoding UTF8
    } catch { }
}

if ($Mode -eq 'Status') {
    "Camera access is $(if ([CameraAccess]::Get($SettingId)) {'ON'} else {'OFF'})"
    return
}

if ($Mode -ne 'Watch') {
    Set-Mirror ($Mode -eq 'On')
    $ms = [CameraAccess]::Set($SettingId, $Mode -eq 'On')
    Write-Log "Camera access set $($Mode.ToUpper()) (-Mode $Mode, $ms ms)"
    "Camera access set $($Mode.ToUpper())"
    return
}

New-Item -ItemType Directory -Path $LogDir -Force -ErrorAction SilentlyContinue | Out-Null
Write-Log "Watcher started (PID $PID); camera access is $(if ([CameraAccess]::Get($SettingId)) {'ON'} else {'OFF'})"

if (-not (Get-CimClass -Namespace root\wmi -ClassName AsusAtkWmiEvent -ErrorAction SilentlyContinue)) {
    Write-Log 'AsusAtkWmiEvent not found: is the ASUS System Control Interface / ATK driver installed? Exiting.'
    exit 1
}

# The setting's reported value can lag a moment after a change, so for quick repeat presses
# use the state we just set instead of re-reading it.
$lastSet   = [DateTime]::MinValue
$lastState = $true

$query   = "SELECT * FROM AsusAtkWmiEvent WHERE EventID = $CameraKeyEventId"
$watcher = New-Object System.Management.ManagementEventWatcher ('root\wmi', $query)
Write-Log ('Listening for the camera key (ATK event 0x{0:X})' -f $CameraKeyEventId)

while ($true) {
    try {
        [void]$watcher.WaitForNextEvent()
        $sinceLast = ((Get-Date) - $lastSet).TotalMilliseconds
        if ($sinceLast -lt $DebounceMs) { Write-Log 'Ignored repeat press (debounce)'; continue }
        $current = if ($sinceLast -lt 5000) { $lastState } else { [CameraAccess]::Get($SettingId) }
        $new = -not $current
        Set-Mirror $new
        $ms = [CameraAccess]::Set($SettingId, $new)
        $lastSet = Get-Date; $lastState = $new
        Write-Log "Camera key: camera access $(if ($new) {'ON'} else {'OFF'}) ($ms ms)"
    } catch {
        Write-Log "Error: $($_.Exception.Message)"
        Start-Sleep -Seconds 2
        try { $watcher.Stop() } catch { }
        $watcher = New-Object System.Management.ManagementEventWatcher ('root\wmi', $query)
    }
}
