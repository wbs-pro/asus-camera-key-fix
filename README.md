# ASUS camera key fix (F11 always says "Camera On")

On some ASUS laptops the camera key (F11 on the ProArt Studiobook H7600ZX) always shows the **"Camera On"** popup and never turns the camera off. A busy cursor flashes, and nothing else happens.

This small PowerShell tool makes the key work again. Each press switches Windows' own **Camera access** setting (Settings → Privacy & security → Camera) off or on. Apps lose or regain the camera immediately, and the ASUS popup shows the right state.

> Not affiliated with or endorsed by ASUS. Use at your own risk; see [Uninstall](#uninstall).

## Do you have this problem?

You probably do if all of these are true:

- Pressing the camera key always shows "Camera On", even when you press it twice.
- With **Camera access** turned **Off** in Windows Settings, the key always shows "Camera Off" instead.
- The camera keeps working in apps whatever the popup says.

## Why it happens

The camera key reaches ASUS software correctly. On each press, ASUS runs `AsusHotkey.exe -MFCameraCommand 2 1 1` (from ASUS System Control Interface). This helper:

1. looks for the camera's UVC privacy control. Some camera modules, including the one in the H7600ZX, don't have one;
2. reads the Windows **Camera access** setting;
3. shows a popup matching that setting, **without ever changing it**.

So the key only ever reports the current state. The firmware's own camera switch (ATK device `0x00060013`) isn't supported on these models either.

Changing the setting's registry value directly doesn't help: Windows ignores it until the change goes through the Settings app's own component. That is why this setting is hard to automate.

## How the fix works

A script runs hidden at sign-in, as a scheduled task:

1. It waits for the camera key's firmware event (`AsusAtkWmiEvent`, EventID `0x85`). It uses almost no CPU while waiting.
2. It shows the ASUS "Camera On" / "Camera Off" popup at once, by posting the same message the ASUS helper sends to the popup window (`AsusOSD.exe`, window `ATKOSD2`: `WM_COMMAND`, wParam `0x85`, with 1 or 0 in the high word). It also sets the key's LED the way the ASUS helper does (`\\.\ATKACPI`, `DEVS` on device `0x00060079`: 1 = lit, camera off). The popup and LED react about as fast as the microphone key's. Left to itself, the ASUS helper takes 0.35–0.7 s for both.
3. It writes the new state to the registry value the ASUS helper reads (`HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\webcam\Value`). The helper still shows its own popup a moment later, and this way it shows the same state.
4. It applies the change for real through the same Windows component the Settings app uses (`SettingsHandlers_CapabilityAccess.dll`, setting `SystemSettings_CapabilityAccess_Camera_SystemGlobal`). This takes about 0.2–0.4 s. It runs on a separate thread that applies only the latest state, so fast repeated presses never queue up. During a burst of presses it waits for a 0.2 s pause first. It then checks that Windows really applied the change. If Windows didn't, even after three tries, the popup and light go back to the real state, so they don't claim the camera is cut when it isn't.
5. ASUS starts its helper twice on every press (at once and about 1.3 s later), and each run sets the LED and popup again. When the key is pressed fast, a run can act on a state that has already changed. Windows also rewrites the registry value while it applies a change. So for 4 s after the last press, a guard checks the LED and the registry value every 40 ms, and puts back anything that was changed. It also re-reads the real setting, in case you changed it in Settings meanwhile.

Measured with all CPU cores at full load and 180 presses, many of them in fast bursts: the popup and LED were updated 2–12 ms after each press, and the LED never showed the wrong state for longer than 20 ms. Everything ended in the right state.

The Windows Hello IR camera and the camera driver are not touched. The state survives restarts, just like the Settings switch.

## Requirements

- An ASUS laptop with ASUS System Control Interface (the ATK driver) installed. It normally comes from Windows Update.
- Windows 10 or 11, Windows PowerShell 5.1 (built in).
- The account you sign in with must be an administrator: Windows only lets administrators change this setting, so the script runs elevated.

## Install

1. Download this repository (**Code → Download ZIP**) and extract it.
2. Open PowerShell in the extracted folder and run:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\Install.ps1
   ```

3. Approve the administrator prompt. An admin window shows `Task state: Running`; close it.
4. Press the camera key: the popup should say "Camera Off", and the camera stops in apps. Press again to turn it back on.

The files go to `C:\Program Files\F11CameraToggle`. A scheduled task named `F11CameraToggle` starts the script at each sign-in.

## Optional: light on = camera on

ASUS lights the camera and microphone keys when the device is **cut**. If you'd rather have the light on when the camera or microphone is **on**, and off when it is cut, install with:

```powershell
powershell -ExecutionPolicy Bypass -File .\Install.ps1 -InvertLights
```

Run `Install.ps1` again without `-InvertLights` to go back to the ASUS meaning. In this mode:

- Both keys' lights are inverted. The microphone key itself still works the ASUS way; only its light changes. The light follows Windows' default communications microphone, which is the one the key mutes.
- The lights also follow changes made in Settings or by apps, within about a second.
- ASUS's camera key helper (`AsusHotkey.exe -MFCameraCommand`) is closed each time ASUS starts it, because it would set the light the ASUS way and make it blink. The script already shows the popup and sets the light itself. Other ASUS hotkeys and services are not touched.
- The lights are only inverted while the script runs. Before sign-in, or if the script is stopped, they can have the ASUS meaning, so **don't rely on the light alone** to know that the camera or microphone is cut.

## Uninstall

```powershell
powershell -ExecutionPolicy Bypass -File "C:\Program Files\F11CameraToggle\Uninstall.ps1"
```

This removes the task and files, turns camera access back **on** and gives the key lights their ASUS meaning again. The log in `C:\ProgramData\F11CameraToggle` is kept.

## Other commands

Run these from an admin PowerShell:

```powershell
& "C:\Program Files\F11CameraToggle\F11CameraToggle.ps1" -Mode Status   # is camera access on?
& "C:\Program Files\F11CameraToggle\F11CameraToggle.ps1" -Mode Off
& "C:\Program Files\F11CameraToggle\F11CameraToggle.ps1" -Mode On
```

## Troubleshooting

- **Log:** `C:\ProgramData\F11CameraToggle\watcher.log`. Each press logs a line such as `Camera key: OFF (popup and LED after 3 ms)`, then `Camera access OFF applied in 340 ms` once Windows has applied it.
- **Nothing logged when you press the key:** your model may send a different code. Run `tools\Find-AsusKeyEvent.ps1`, press the camera key, and set `$CameraKeyEventId` near the top of `F11CameraToggle.ps1` to the code shown. Then run `Install.ps1` again, with the same options as before.
- **Camera switches but the popup shows the old state:** please open an issue with your model and the log lines.
- **`Gave up: camera access is still ON` in the log:** Windows refused the change three times, for example because an organisation policy controls camera access. The camera is **not** cut.
- **`Unexpected setting item` in the log:** a Windows update changed the internal Settings interface this tool uses. Please open an issue with your Windows build.
- **Microphone key shows "muted" but apps still hear you** (not handled by this tool, but easy to fix): the ASUS mic key mutes whichever microphone Windows uses as the *default communications device*. Virtual microphones (NDI Tools, NVIDIA Broadcast, Voicemeeter and others) can take that slot, and then the key mutes a device nothing records from. Open Settings > System > Sound > More sound settings > Recording, right-click your built-in microphone and choose **Set as Default Communication Device**. Muting the built-in microphone also silences virtual microphones that take their sound from it, such as NVIDIA Broadcast.

## Tested on

| Model | BIOS | Windows | ASUS System Control Interface | `AsusHotkey.exe` |
| --- | --- | --- | --- | --- |
| ProArt Studiobook H7600ZX | 308 | 11 24H2 (26100.9711) | 3.1.73.0 | 2.1.77.0 |

If it works (or doesn't) on another model, please open an issue or a pull request adding a row.

## Caveats

- It uses an undocumented Windows Settings interface. The script checks that it is talking to the right setting before changing anything, and logs an error if Windows changes the interface.
- The key toggles the **system-wide** Camera access switch, for every user of the PC. When it is off, apps can't use the camera.
- The physical lens shutter, if your laptop has one, is still the only hardware-level guarantee.

## Licence

[MIT](LICENSE)
