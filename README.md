# Ajazz for Mac

A small menu bar app for Ajazz devices on macOS, where Ajazz ships no software:

- **Battery** of wireless devices on their 2.4G receiver, in the menu bar. In 2.4G mode macOS has no idea how much charge is left, so the app asks the receiver directly.
- **AJ159 Apex dock screen**: your own picture or GIF, optionally with the mouse battery drawn on it.
- **AK820 MAX keyboard screen**: your own picture or GIF, and the keyboard clock.

Unofficial. Not affiliated with or endorsed by Ajazz.

## Supported devices

| Device | Connection | USB ID | Status |
| --- | --- | --- | --- |
| Ajazz AJ159 Apex (mouse) | "AJAZZ 2.4G 8K" receiver | `3151:5007` | Tested, on by default |
| Ajazz AK820 MAX (keyboard) | 2.4G receiver | `05AC:024F`, `0C45:FEFE` | Untested, off by default |

The keyboard support is written from protocol notes published by other projects and has not been run against real hardware here. If you try it, please open an issue and say whether it worked.

Bluetooth and wired modes are not covered. In Bluetooth mode macOS usually shows the battery itself, and on a cable the device is charging.

## What it does

- Shows a mouse or keyboard icon with the charge percent in the menu bar, one per enabled device.
- Reads every 30 seconds, when you open the menu, when the Mac wakes, and when a receiver is plugged in or removed.
- Hides a device's icon when it is not around: at once if the receiver is unplugged, and after 10 minutes if the device is asleep, switched off, or out of range. It comes back by itself.
- Turns the number orange at 20% and red at 10%, with a notification at each.
- Lets you switch each device on or off under **Devices** in the menu.
- Starts at login (can be switched off in the menu).

Battery monitoring only reads. It never changes a setting on the device.

## AJ159 Apex dock screen

The AJ159 Apex charging dock has a small 128 × 128 colour screen. Ajazz's Windows driver can put your own picture on it, but the picture disappears as soon as the driver is not running, so on a Mac the dock always shows its default screen. This app does the driver's job on macOS:

- **Dock Screen…** in the menu opens a window where you pick a picture or GIF (cropped to a square, up to 30 frames), preview it, and upload it.
- The dock only keeps showing a custom picture while the computer sends it a heartbeat about once a second, and forgets the picture when the heartbeat stops. So while a picture is set, the app sends that heartbeat and re-uploads the picture when the dock needs it again (app start, dock plugged in, Mac wakes from sleep). A still image takes about 7 seconds, a 30-frame GIF about 3 minutes.
- **Show mouse battery on the picture** draws the battery level on a dark band at the bottom of still pictures. When the level changes, only that band is re-sent (about 1.5 seconds, at most every two minutes), because every upload briefly shows the dock's loading screen. A clock overlay was left out for the same reason: it would mean a loading flash every minute.
- **Remove Picture** stops the heartbeat and the dock returns to its default screen.
- **Keep Dock Clock in Sync** (off by default) sets the clock on the dock's default screen from the Mac on start, on plug-in, on wake, and hourly. The dock keeps its own time, so this is only needed if it drifts. A custom picture replaces the default screen, clock included, on Windows as well.

The heartbeat is the same status poll the battery read uses, and the Windows driver sends it at the same rate. It may cost the mouse a little battery, as it does on Windows. On the Mac it is negligible: measured on an Apple Silicon Mac with a picture set, the app used about 0.1% of one CPU core and 17 MB of memory.

Uploading writes to the dock. It has worked on the author's dock (screen firmware 1.04), but it is your hardware, so use it at your own risk.

## Install

**Download:** grab `Ajazz-for-Mac.zip` from [Releases](https://github.com/HazeBigya/ajazz-mac/releases), unzip, and move **Ajazz for Mac** to Applications. The app is not notarized by Apple, so the first launch is blocked: open **System Settings → Privacy & Security** and click **Open Anyway** (or run `xattr -dr com.apple.quarantine "/Applications/Ajazz for Mac.app"`). Requires macOS 13 or later.

**Or build it yourself:**


Requires macOS 13 or later and the Xcode command line tools (`xcode-select --install`).

```sh
git clone https://github.com/HazeBigya/ajazz-mac.git
cd ajazz-mac
./build.sh
cp -R "build/Ajazz for Mac.app" /Applications/
open "/Applications/Ajazz for Mac.app"
```

The app is built and signed locally (ad-hoc), so there is no Gatekeeper prompt. It needs no special permissions; macOS will ask once whether it may send notifications.

If nothing appears in the menu bar, no supported device is connected. Open the app again from Launchpad or Spotlight and a placeholder icon shows for a minute so you can reach the menu.

To check from a terminal:

```sh
"/Applications/Ajazz for Mac.app/Contents/MacOS/AjazzForMac" --once
```

## Uninstall

```sh
"/Applications/Ajazz for Mac.app/Contents/MacOS/AjazzForMac" --unregister-login
rm -rf "/Applications/Ajazz for Mac.app"
defaults delete io.github.hazebigya.ajazz-mac
```

Quit the app from its menu first.

## Both screens at once

Each screen window has an **Also put it on the …** checkbox. With it ticked, one upload goes to the dock and the keyboard (a GIF is cut to 30 frames for the dock). The choice is remembered.

## AK820 MAX keyboard screen

With the AK820 MAX connected by USB cable (`0C45:8009`, reports itself as "AK820 MAX"), the menu shows **Keyboard Screen…**:

- Upload a picture or GIF (up to 60 frames) to the keyboard's 128 × 128 screen. The keyboard stores it, so nothing runs in the background afterwards, and it stays when unplugged. A still image takes about 2 seconds.
- **Sync Keyboard Clock** sets the keyboard's clock. This is manual on purpose: setting the time also switches the screen to its clock page.
- If the keyboard keeps showing its clock after an upload, press **Fn+Del** to switch to the picture page.

Tested on firmware 1.06: clock, still image and a 4-frame animation, each confirmed by the keyboard at every step. The AK820 Pro shares the USB ID but uses different image framing, so the app refuses it. Keyboard shortcuts for the screen, from Ajazz's AK820 Pro manual (the MAX appears to match): **Fn+Del** picture/main page, **Fn+Home** screen off/on, **Fn + click the knob** switches the knob between volume and the screen menu (if turning the knob scrolls settings instead of changing volume, this is why), **Fn+Space** held 3 to 5 seconds factory reset.

## How it works

The receivers expose a vendor-specific HID collection next to the normal mouse or keyboard one. The app talks to that collection with IOKit, the same channel the vendor's Windows software uses. No driver or kernel extension is involved.

**AJ159 Apex** (RongYuan firmware, collection `FFFF:0002`). The receiver only reports the mouse's charge after it gets a status poll:

1. Send feature report `F7 00 00 …` (64 bytes).
2. Wait about 40 ms.
3. Read the feature report back: `00 00 <percent> <flags…>`.

A percent of zero means the 2.4G link is down.

**AJ159 Apex dock screen** (same collection, 64-byte feature reports, checksum at byte 7 = `255 - (sum of bytes 0..6 & 0xFF)`):

- Clock `0x28`: `28 00 00 00 00 00 00 <ck> <yearHi> <yearLo> <month> <day> <hour> <min> <sec>`.
- Screen firmware `0xAD`: reply `AD <lo> <hi>`.
- Upload: handshake `A5 00 <frames> <delay> 00 80 00 <ck> 00 00 80 80`, repeated until the reply's byte 1 is `01`; then per frame 586 chunks `25 <frame> <frames> <delay> <idxLo> <idxHi> <len> <ck> <56 bytes>`. Pixels are RGB565, big-endian, column by column.
- Keep-alive: `F7` about once a second, or the dock drops the picture.

The sources are listed in [`Sources/DockScreen.swift`](Sources/DockScreen.swift).

**AK820 MAX screen** (control pipe `FF13:0001`, 64-byte feature reports, about 35 ms between every write and read): commands are `04 <cmd> <sub> 00 00 00 00 00 <arg lo> <arg hi>`, confirmed by an echo with byte 3 = `01`. Clock: `18`, `28`, then data `00 01 5A <yy> <mm> <dd> <hh> <mm> <ss> 00 <weekday> … AA 55`, then save `02`. Image: `18`, `72` (sub 1, chunk count), then 4096-byte output reports on the data pipe `FF68:0061` (each answered `01 5A 02`), then `02`. Payload: 256-byte `FF` header (`[0]` frames, `[1+i]` delay in 2 ms units), then RGB565 little-endian row by row. Details in [`Sources/KeyboardScreen.swift`](Sources/KeyboardScreen.swift).

**AK820 MAX** (SONiX firmware, collection `FF60:0061`, 32-byte reports):

- Send output report `20 01 00 … <sum>`, where the last byte is the sum of the first 31.
- The reply arrives as an input report: `20 01 00 <percent> …`.

## Adding a device

Everything device-specific lives in [`Sources/Devices.swift`](Sources/Devices.swift). Write a type that conforms to `BatteryDevice` (name, USB matching, and a `read` function that returns a percent), then add it to `allDevices`. It shows up in the Devices menu with its own toggle. Pull requests are welcome, and please say whether you tested on real hardware.

## Roadmap

The plan is for one app to cover Ajazz devices on macOS. Done: battery, AJ159 Apex dock picture, AK820 MAX keyboard screen and clock.

`make-test-image.swift` draws a test card with coloured corners and an arrow, which shows at a glance whether a screen upload comes out rotated or mirrored.

## Credits

The protocols were worked out by other people:

- Mouse battery read and dock clock: [Aiacos/ajazz-control-center](https://github.com/Aiacos/ajazz-control-center).
- Dock screen upload: [alejpaa/open-ajazz](https://github.com/alejpaa/open-ajazz), checked against the vendor driver code in [RieGan/rongyuan-kb-software](https://github.com/RieGan/rongyuan-kb-software). The heartbeat requirement was found by testing on hardware for this project.
- Keyboard screen and clock: [BakulBd/OpenKey](https://github.com/BakulBd/OpenKey) (sonix-feature protocol).
- Keyboard battery read: [krisgfx9/Wireless-Device-Battery-Monitor](https://github.com/krisgfx9/Wireless-Device-Battery-Monitor) and the projects it cites, including [donglover69/sonix-keyboard-studio](https://github.com/donglover69/sonix-keyboard-studio).

The code here is an independent implementation.

## License

MIT. See [LICENSE](LICENSE).
