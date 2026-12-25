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
# The ASUS popup is drawn by AsusOSD.exe (always running). For the camera key, ASUS starts
# AsusHotkey.exe, which checks the camera, reads the registry mirror of that setting
# (HKLM ...\ConsentStore\webcam Value) and only then asks AsusOSD to show the popup:
# 0.35-0.7 s after the press, versus about 80 ms for the microphone key. So on each press
# this watcher, in order:
#   1. asks AsusOSD for the popup itself (the same window message AsusHotkey posts) and sets
#      the key's LED (the same ATK driver call AsusHotkey makes), so both react as fast as
#      the microphone key;
#   2. writes the new value to that registry mirror (instant; on its own it changes nothing),
#      so AsusHotkey's own, later popup shows the same state;
#   3. applies the setting for real through the Settings interface (about 0.2-0.4 s), on a
#      separate thread that only ever applies the latest state, so fast repeated presses
#      never queue up.
#
# Runs elevated as the signed-in user (needed to write the HKLM value).
#   -Mode Watch   (default) listen for the camera key
#   -Mode On      turn camera access on and exit
#   -Mode Off     turn camera access off and exit
#   -Mode Status  print whether camera access is on and exit
#   -Mode ResetLights  set the camera and microphone key lights to ASUS's own meaning and exit
#   -InvertLights (with Watch) light on = camera/microphone on, light off = cut. ASUS does the
#                 opposite. Covers the microphone key's light too; the key itself stays ASUS's.
param(
    [ValidateSet('Watch', 'On', 'Off', 'Status', 'ResetLights')][string]$Mode = 'Watch',
    [switch]$InvertLights
)

$ErrorActionPreference = 'Stop'
$LogDir     = Join-Path $env:ProgramData 'F11CameraToggle'
$LogFile    = Join-Path $LogDir 'watcher.log'
$CameraKeyEventId = 0x85   # ASUS camera key; use tools\Find-AsusKeyEvent.ps1 if yours differs
$MicKeyEventId    = 0x7C   # ASUS microphone key; only used with -InvertLights
$SettingId  = 'SystemSettings_CapabilityAccess_Camera_SystemGlobal'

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

  public static void InitThread() { RoInitialize(1); }

  // Returns ms until the handler reported the change done; throws if Windows did not apply it.
  // The handler works asynchronously, so keep the item alive until IsUpdating (slot 12) clears.
  public static int Set(string id, bool on) {
    IntPtr item = OpenItem(id), name = H("Value"), boxed = IntPtr.Zero, cur = IntPtr.Zero;
    var sw = System.Diagnostics.Stopwatch.StartNew();
    try {
      Check(Slot<GetValueFn>(item, 13)(item, name, out cur), "GetValue");   // loads the item's state
      Check(Slot<CreateBoolFn>(propertyValueStatics, 17)(propertyValueStatics, on, out boxed), "CreateBoolean");
      Check(Slot<SetValueFn>(item, 14)(item, name, boxed), "SetValue");
      bool updating = true;
      while (sw.ElapsedMilliseconds < 3000) {
        System.Threading.Thread.Sleep(5);
        if (Slot<GetBoolFn>(item, 12)(item, out updating) != 0 || !updating) break;
      }
      System.Threading.Thread.Sleep(50);
      if (Get(id) != on) throw new Exception("Windows did not apply the change");
      return (int)sw.ElapsedMilliseconds;
    } finally { Release(cur); Release(boxed); WindowsDeleteString(name); Release(item); }
  }
}

// The ASUS popup, and the registry value the ASUS helper reads to decide what it shows.
public static class AsusPopup {
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindow(string cls, string title);
  [DllImport("user32.dll")] static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
  const uint WM_COMMAND = 0x0111;
  const int CameraOsd = 0x85;   // AsusHotkey posts WM_COMMAND, wParam = MAKEWPARAM(0x85, on ? 1 : 0)

  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);

  // Shows the "Camera On" / "Camera Off" popup now. False if AsusOSD is not running.
  public static bool Show(bool on) {
    IntPtr h = FindWindow("CNewOsd", "ATKOSD2");
    return h != IntPtr.Zero && PostMessage(h, WM_COMMAND, new IntPtr(CameraOsd | ((on ? 1 : 0) << 16)), IntPtr.Zero);
  }

  // True while an ASUS popup (camera, microphone, ...) is on screen.
  public static bool Visible() {
    IntPtr h = FindWindow("CNewOsd", "ATKOSD2");
    return h != IntPtr.Zero && IsWindowVisible(h);
  }

  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool DeviceIoControl(Microsoft.Win32.SafeHandles.SafeFileHandle h, uint code, byte[] inBuf, int inLen, byte[] outBuf, int outLen, out int returned, IntPtr overlapped);

  // A call into the ASUS ATK driver, as AsusHotkey makes it. Returns a Win32 error, 0 if done.
  static int Atk(uint method, uint device, bool hasArg, uint arg, out uint result) {
    result = 0;
    using (var h = CreateFile(@"\\.\ATKACPI", 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero)) {
      if (h.IsInvalid) return Marshal.GetLastWin32Error();
      byte[] inBuf = new byte[16], outBuf = new byte[1024]; int got;
      BitConverter.GetBytes(method).CopyTo(inBuf, 0);
      BitConverter.GetBytes(hasArg ? 8u : 4u).CopyTo(inBuf, 4);   // argument bytes
      BitConverter.GetBytes(device).CopyTo(inBuf, 8);
      BitConverter.GetBytes(arg).CopyTo(inBuf, 12);
      if (!DeviceIoControl(h, 0x22240C, inBuf, 16, outBuf, outBuf.Length, out got, IntPtr.Zero)) return Marshal.GetLastWin32Error();
      result = BitConverter.ToUInt32(outBuf, 0);
      return 0;
    }
  }
  const uint DEVS = 0x53564544, DSTS = 0x53545344;
  public const uint CameraLed = 0x00060079, MicLed = 0x00040017;

  // ASUS lights a key when its device is cut. Inverted: lit = on, dark = cut.
  public static bool Inverted;
  static int LedFor(bool deviceOn) { return deviceOn == Inverted ? 1 : 0; }

  // Sets a key's LED for a device that is on or cut. Returns a Win32 error, 0 if done.
  public static int SetLed(uint led, bool deviceOn) { uint r; return Atk(DEVS, led, true, (uint)LedFor(deviceOn), out r); }

  // True if the LED can be read and shows the wrong state.
  public static bool LedWrong(uint led, bool deviceOn) {
    uint r;
    if (Atk(DSTS, led, false, 0, out r) != 0 || (r & 0x10000) == 0) return false;   // bit 16: device present
    return (int)(r & 1) != LedFor(deviceOn);
  }

  // Never use this value to decide whether the camera is cut: anyone with admin rights can
  // write it without changing anything. CameraAccess.Get gives the state apps really get.
  const string MirrorKey = @"SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\webcam";
  public static void SetMirror(bool on) {
    using (var k = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(MirrorKey, true))
      k.SetValue("Value", on ? "Allow" : "Deny", Microsoft.Win32.RegistryValueKind.String);
  }
  public static bool GetMirror() {
    using (var k = Microsoft.Win32.Registry.LocalMachine.OpenSubKey(MirrorKey, false))
      return k != null && "Allow".Equals(k.GetValue("Value") as string, StringComparison.OrdinalIgnoreCase);
  }
}

// Mute state of the microphone the ASUS mic key mutes: Windows' default communications one.
public static class Mic {
  [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] class MMDeviceEnumerator { }
  [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)] interface IMMDeviceEnumerator {
    [PreserveSig] int EnumAudioEndpoints(int flow, int mask, out IntPtr c);
    [PreserveSig] int GetDefaultAudioEndpoint(int flow, int role, out IMMDevice d); }
  [Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)] interface IMMDevice {
    [PreserveSig] int Activate(ref Guid iid, int ctx, IntPtr p, [MarshalAs(UnmanagedType.IUnknown)] out object o); }
  [Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)] interface IAudioEndpointVolume {
    void S3(); void S4(); void S5(); void S6(); void S7(); void S8(); void S9(); void S10(); void S11(); void S12(); void S13();
    [PreserveSig] int SetMute([MarshalAs(UnmanagedType.Bool)] bool m, ref Guid g);
    [PreserveSig] int GetMute([MarshalAs(UnmanagedType.Bool)] out bool m); }

  static IMMDeviceEnumerator devices;

  // 1 = muted, 0 = live, -1 = no microphone or not readable.
  public static int Muted() {
    IMMDevice d = null; object o = null;
    try {
      if (devices == null) devices = (IMMDeviceEnumerator)new MMDeviceEnumerator();
      if (devices.GetDefaultAudioEndpoint(1, 2, out d) != 0 || d == null) return -1;   // capture, communications
      Guid iid = typeof(IAudioEndpointVolume).GUID; bool m;
      if (d.Activate(ref iid, 23, IntPtr.Zero, out o) != 0) return -1;
      return ((IAudioEndpointVolume)o).GetMute(out m) != 0 ? -1 : m ? 1 : 0;
    } catch { devices = null; return -1; }
    finally { if (o != null) Marshal.ReleaseComObject(o); if (d != null) Marshal.ReleaseComObject(d); }
  }

  // Makes the mic key's LED match the microphone.
  public static void FixLed() {
    int m = Muted();
    if (m >= 0 && AsusPopup.LedWrong(AsusPopup.MicLed, m == 0)) AsusPopup.SetLed(AsusPopup.MicLed, m == 0);
  }
}

// The helper ASUS starts twice per camera key press. It would set the LED ASUS's way, which
// shows as two short blinks with inverted lights. The watcher already does all its work.
public static class CameraHelper {
  [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr h, int cls, IntPtr buf, int len, out int got);

  static string CommandLine(IntPtr process) {
    IntPtr buf = Marshal.AllocHGlobal(8192);
    try {   // class 60 = ProcessCommandLineInformation: a UNICODE_STRING followed by its text
      int got; if (NtQueryInformationProcess(process, 60, buf, 8192, out got) != 0) return "";
      return Marshal.PtrToStringUni(Marshal.ReadIntPtr(buf, IntPtr.Size), Marshal.ReadInt16(buf) / 2);
    } finally { Marshal.FreeHGlobal(buf); }
  }

  // Closes running camera-key helpers only; AsusHotkey.exe also serves other keys.
  public static int Close() {
    int closed = 0;
    foreach (var p in System.Diagnostics.Process.GetProcessesByName("AsusHotkey")) {
      using (p) {
        try { if (CommandLine(p.Handle).Contains("-MFCameraCommand")) { p.Kill(); closed++; } } catch { }   // already gone
      }
    }
    return closed;
  }
}

// The key watcher, in three threads (five with inverted lights):
//  - key events: each press flips the wanted state and updates the popup, LED and registry
//    mirror at once (a few ms);
//  - applier: applies the latest wanted state to Windows (0.2-0.4 s per change), so fast
//    repeated presses never queue up. During a burst of presses it waits for a short pause;
//  - guard: ASUS starts AsusHotkey.exe twice on every press (at once and ~1.3 s later). Each
//    reads the mirror and re-sets the popup and LED, and may act on a state that changed
//    since it read it; Windows also rewrites the mirror while applying. For a few seconds
//    after the last press, the guard puts the LED, mirror and popup back within 40 ms. It also
//    re-reads the real state from Windows, in case it was changed in Settings meanwhile;
//  - lights (inverted lights only): ASUS sets both LEDs its own way on every key press, so
//    this puts them back: every 10 ms just after a mic key press, else once a second, which
//    also covers changes made in Settings or by apps, and waking from sleep;
//  - helper (inverted lights only): closes AsusHotkey.exe's camera runs before they reach
//    the LED (0.25 s or more after they start). If one gets through, the guard corrects it.
public static class KeyWatcher {
  const int DebounceMs = 60;          // the firmware sends one event per press; this only drops doubles
  const int ResyncAfterMs = 5000;     // idle this long: re-read the setting (it may have changed in Settings)
  const int BurstGapMs = 400;         // presses closer than this are a burst...
  const int BurstQuietMs = 200;       // ...applied once the key has been quiet this long
  const int GuardEveryMs = 40;
  const int GuardEveryInvertedMs = 10;   // AsusHotkey's LED writes are always wrong then: hide them faster
  const int MicGuardForMs = 1000;
  const int HelperEveryMs = 25;
  const int HelperForMs = 3000;       // the 2nd helper starts ~1.3 s after a press
  const int TruthEveryMs = 500;       // how often the guard re-reads the real state
  const int LightTruthMs = 10000;     // same for the lights thread, which also does it when the mirror differs
  const int MaxTries = 3;
  const int GuardForMs = 4000;        // after the last press or apply; AsusHotkey's 2nd run ends ~2 s after a press

  static readonly object gate = new object(), apiLock = new object(), logLock = new object();
  static readonly System.Threading.AutoResetEvent work = new System.Threading.AutoResetEvent(false);
  static readonly System.Threading.AutoResetEvent guardWake = new System.Threading.AutoResetEvent(false);
  static readonly System.Threading.AutoResetEvent lightWake = new System.Threading.AutoResetEvent(false);
  static readonly System.Threading.AutoResetEvent helperWake = new System.Threading.AutoResetEvent(false);
  static uint cameraKey;
  static bool wanted, applied, applying, inBurst;
  static int lastPress, lastActivity, lastApplied;
  static string settingId, logFile;

  public static void Log(string msg) {
    lock (logLock) {
      try {
        var fi = new System.IO.FileInfo(logFile);
        if (fi.Exists && fi.Length > 512 * 1024) System.IO.File.Copy(logFile, logFile + ".old", true);
        if (fi.Exists && fi.Length > 512 * 1024) System.IO.File.Delete(logFile);
        System.IO.File.AppendAllText(logFile, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss.fff") + "  " + msg + Environment.NewLine, System.Text.Encoding.UTF8);
      } catch { }
    }
  }

  static bool ReadSetting() { lock (apiLock) return CameraAccess.Get(settingId); }

  // Call these two with the gate held.
  static bool Idle { get { return !applying && wanted == applied; } }

  // Adopts the state Windows really has, e.g. after a change in Settings. Only while Idle.
  static void SyncWithWindows() {
    bool real = ReadSetting();
    if (real == wanted) return;
    wanted = applied = real;
    lastApplied = Environment.TickCount; guardWake.Set();   // ASUS sets the LED ~1.5 s after such a change too
    Log("Camera access was changed elsewhere: " + (real ? "ON" : "OFF"));
  }

  public static void Run(uint eventId, uint micEventId, bool invertLights, string setting, string log) {
    settingId = setting; logFile = log; cameraKey = eventId;
    AsusPopup.Inverted = invertLights;
    wanted = applied = ReadSetting();
    lastActivity = lastPress = lastApplied = Environment.TickCount - 2 * ResyncAfterMs;
    new System.Threading.Thread(ApplyLoop) { IsBackground = true, Priority = System.Threading.ThreadPriority.AboveNormal }.Start();
    new System.Threading.Thread(GuardLoop) { IsBackground = true, Priority = System.Threading.ThreadPriority.Highest }.Start();
    if (invertLights) {
      new System.Threading.Thread(LightLoop) { IsBackground = true, Priority = System.Threading.ThreadPriority.Highest }.Start();
      new System.Threading.Thread(HelperLoop) { IsBackground = true, Priority = System.Threading.ThreadPriority.AboveNormal }.Start();
    }
    while (true) {
      System.Management.ManagementEventWatcher w = null;
      var stopped = new System.Threading.ManualResetEvent(false);
      try {
        w = new System.Management.ManagementEventWatcher(new System.Management.ManagementScope(@"root\wmi"),
              new System.Management.WqlEventQuery("SELECT * FROM AsusAtkWmiEvent WHERE EventID = " + eventId +
              (invertLights ? " OR EventID = " + micEventId : "")));
        w.EventArrived += (s, e) => {
          if (Convert.ToUInt32(e.NewEvent["EventID"]) == cameraKey) OnKey(); else lightWake.Set();
        };
        w.Stopped += (s, e) => stopped.Set();
        w.Start();
        Log("Listening for the camera key (ATK event 0x" + eventId.ToString("X") + ")" + (invertLights ? "; key lights inverted (lit = on)" : ""));
        stopped.WaitOne();
        Log("Key event subscription stopped; reconnecting");
      } catch (Exception ex) { Log("Error: " + ex.Message); }
      try { if (w != null) w.Stop(); } catch { }
      System.Threading.Thread.Sleep(2000);
    }
  }

  static void OnKey() {
    var sw = System.Diagnostics.Stopwatch.StartNew();
    bool now;
    lock (gate) {
      int t = Environment.TickCount;
      int gap = unchecked(t - lastPress);
      if (gap < DebounceMs) return;
      inBurst = gap < BurstGapMs;
      lastPress = t;
      if (Idle && unchecked(t - lastActivity) > ResyncAfterMs) {
        try { SyncWithWindows(); } catch (Exception ex) { Log("Could not read camera access: " + ex.Message); }
      }
      wanted = !wanted; now = wanted; lastActivity = t;
      if (!AsusPopup.Show(now)) Log("ASUS popup window not found (is AsusOSD running?)");
      try { int e = AsusPopup.SetLed(AsusPopup.CameraLed, now); if (e != 0) Log("Could not set the camera key LED (error " + e + ")"); }
      catch (Exception ex) { Log("Could not set the camera key LED: " + ex.Message); }
      try { AsusPopup.SetMirror(now); } catch (Exception ex) { Log("Could not pre-write the popup value: " + ex.Message); }
    }
    work.Set(); guardWake.Set(); helperWake.Set();
    Log("Camera key: " + (now ? "ON" : "OFF") + " (popup and LED after " + sw.ElapsedMilliseconds + " ms)");
  }

  static void ApplyLoop() {
    CameraAccess.InitThread();
    int failures = 0;
    while (true) {
      work.WaitOne();
      while (true) {
        bool target = false; int wait = 0;
        lock (gate) {
          if (wanted == applied) { applying = false; break; }
          if (inBurst) wait = BurstQuietMs - unchecked(Environment.TickCount - lastPress);
          if (wait <= 0) { target = wanted; applying = true; }
        }
        if (wait > 0) { System.Threading.Thread.Sleep(wait); continue; }
        try {
          int ms; lock (apiLock) ms = CameraAccess.Set(settingId, target);
          lock (gate) { applied = target; lastActivity = lastApplied = Environment.TickCount; }
          failures = 0;
          Log("Camera access " + (target ? "ON" : "OFF") + " applied in " + ms + " ms");
        } catch (Exception ex) {
          Log("Error applying camera access: " + ex.Message);
          if (++failures < MaxTries) { System.Threading.Thread.Sleep(300); continue; }
          failures = 0;
          GiveUp(target);
        }
      }
    }
  }

  // The change failed: show the state the camera really has, never the one that was asked for.
  static void GiveUp(bool target) {
    lock (gate) {
      try { applied = ReadSetting(); } catch { }   // unreadable: keep the last state that was applied
      applying = false; lastApplied = Environment.TickCount;
      if (wanted != target || applied == target) return;   // pressed again meanwhile, or it did work
      wanted = applied;
      AsusPopup.Show(applied);
      try { AsusPopup.SetLed(AsusPopup.CameraLed, applied); AsusPopup.SetMirror(applied); } catch { }   // the guard retries
    }
    guardWake.Set();
    Log("Gave up: camera access is still " + (target ? "OFF" : "ON"));
  }

  static void GuardLoop() {
    CameraAccess.InitThread();
    while (true) {
      guardWake.WaitOne();
      int ledFixes = 0, mirrorFixes = 0, lastTruth = Environment.TickCount;
      bool inverted = AsusPopup.Inverted;
      while (true) {
        System.Threading.Thread.Sleep(inverted ? GuardEveryInvertedMs : GuardEveryMs);
        lock (gate) {   // the same lock as key presses, so a press can't slip in between check and fix
          int t = Environment.TickCount;
          bool done = Idle && unchecked(t - lastPress) > GuardForMs && unchecked(t - lastApplied) > GuardForMs;
          if (Idle && (done || unchecked(t - lastTruth) > TruthEveryMs)) {
            lastTruth = t;
            try { SyncWithWindows(); } catch { }
          }
          bool now = wanted;
          try {
            if (AsusPopup.LedWrong(AsusPopup.CameraLed, now)) {
              AsusPopup.SetLed(AsusPopup.CameraLed, now); ledFixes++;
              // Normal lights: a stale helper did this, and posted a stale popup too. Inverted:
              // it only means a helper got through, as each one sets the LED ASUS's way.
              if (!inverted && unchecked(t - lastPress) < 2500 && AsusPopup.Visible()) AsusPopup.Show(now);
            }
            if (AsusPopup.GetMirror() != now) { AsusPopup.SetMirror(now); mirrorFixes++; }
          } catch { }
          if (done) break;
        }
      }
      if (ledFixes + mirrorFixes > 0)
        Log("Guard: put back the LED " + ledFixes + " and the popup value " + mirrorFixes + " time(s) after ASUS/Windows changed them");
    }
  }

  static void HelperLoop() {
    while (true) {
      helperWake.WaitOne();
      while (unchecked(Environment.TickCount - lastPress) < HelperForMs) {
        try { CameraHelper.Close(); } catch { }
        System.Threading.Thread.Sleep(HelperEveryMs);
      }
    }
  }

  static void LightLoop() {
    CameraAccess.InitThread();
    int micUntil = Environment.TickCount, lastTruth = Environment.TickCount - 2 * LightTruthMs; string lastError = null;
    while (true) {
      bool fast = unchecked(micUntil - Environment.TickCount) > 0;
      Mic.FixLed();
      try {
        lock (gate) {   // soon after a camera key press, the guard looks after the camera LED
          if (!fast && Idle && unchecked(Environment.TickCount - lastPress) > GuardForMs) {
            // Windows updates the mirror on every real change, so a difference is a cheap cue.
            if (AsusPopup.GetMirror() != wanted || unchecked(Environment.TickCount - lastTruth) > LightTruthMs) {
              lastTruth = Environment.TickCount;
              SyncWithWindows();
            }
            if (AsusPopup.LedWrong(AsusPopup.CameraLed, wanted)) AsusPopup.SetLed(AsusPopup.CameraLed, wanted);
          }
        }
        lastError = null;
      } catch (Exception ex) {
        if (ex.Message != lastError) Log("Lights: " + ex.Message);   // once, not every second
        lastError = ex.Message;
      }
      fast = unchecked(micUntil - Environment.TickCount) > 0;
      if (lightWake.WaitOne(fast ? 10 : 1000)) micUntil = Environment.TickCount + MicGuardForMs;
    }
  }
}
"@ -ReferencedAssemblies System.Management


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

if ($Mode -eq 'ResetLights') {
    [void][AsusPopup]::SetLed([AsusPopup]::CameraLed, [CameraAccess]::Get($SettingId))
    [Mic]::FixLed()
    'Key lights set to the ASUS meaning (lit = cut)'
    return
}

if ($Mode -ne 'Watch') {
    $ms = [CameraAccess]::Set($SettingId, $Mode -eq 'On')   # throws if Windows did not apply it
    # An inverted light is left to the running watcher, which follows within a second.
    if (-not (Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -match 'F11CameraToggle\.ps1.*-InvertLights' })) {
        [void][AsusPopup]::SetLed([AsusPopup]::CameraLed, $Mode -eq 'On')
    }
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

# Stay responsive while ASUS's own helper starts up on the same key press.
try { [System.Diagnostics.Process]::GetCurrentProcess().PriorityClass = 'AboveNormal' } catch { }

[KeyWatcher]::Run($CameraKeyEventId, $MicKeyEventId, [bool]$InvertLights, $SettingId, $LogFile)   # runs until the task stops
