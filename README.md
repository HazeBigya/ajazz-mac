# Ajazz Battery Monitor for macOS

A small menu bar app that shows the battery level of Ajazz wireless devices connected through their 2.4G receiver.

Ajazz ships no macOS software for this. In 2.4G mode macOS has no idea how much charge the device has left, so the only way to find out is when it dies. This app asks the receiver directly and puts the answer in the menu bar.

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

It only reads. It never changes a setting on the device.

## Install

Requires macOS 13 or later and the Xcode command line tools (`xcode-select --install`).

```sh
git clone https://github.com/HazeBigya/ajazz-mac.git
cd ajazz-mac
./build.sh
cp -R "build/Ajazz Battery Monitor.app" /Applications/
open "/Applications/Ajazz Battery Monitor.app"
```

The app is built and signed locally (ad-hoc), so there is no Gatekeeper prompt. It needs no special permissions; macOS will ask once whether it may send notifications.

If nothing appears in the menu bar, no supported device is connected. Open the app again from Launchpad or Spotlight and a placeholder icon shows for a minute so you can reach the menu.

To check from a terminal:

```sh
"/Applications/Ajazz Battery Monitor.app/Contents/MacOS/AjazzBatteryMonitor" --once
```

## Uninstall

```sh
"/Applications/Ajazz Battery Monitor.app/Contents/MacOS/AjazzBatteryMonitor" --unregister-login
rm -rf "/Applications/Ajazz Battery Monitor.app"
defaults delete io.github.hazebigya.ajazz-mac
```

Quit the app from its menu first.

## How it works

The receivers expose a vendor-specific HID collection next to the normal mouse or keyboard one. The app talks to that collection with IOKit, the same channel the vendor's Windows software uses. No driver or kernel extension is involved.

**AJ159 Apex** (RongYuan firmware, collection `FFFF:0002`). The receiver only reports the mouse's charge after it gets a status poll:

1. Send feature report `F7 00 00 …` (64 bytes).
2. Wait about 40 ms.
3. Read the feature report back: `00 00 <percent> <flags…>`.

A percent of zero means the 2.4G link is down.

**AK820 MAX** (SONiX firmware, collection `FF60:0061`, 32-byte reports):

- Send output report `20 01 00 … <sum>`, where the last byte is the sum of the first 31.
- The reply arrives as an input report: `20 01 00 <percent> …`.

## Adding a device

Everything device-specific lives in [`Sources/Devices.swift`](Sources/Devices.swift). Write a type that conforms to `BatteryDevice` (name, USB matching, and a `read` function that returns a percent), then add it to `allDevices`. It shows up in the Devices menu with its own toggle. Pull requests are welcome, and please say whether you tested on real hardware.

## Roadmap

The repository is named `ajazz-mac` because the plan is to grow past battery monitoring, starting with customizing the small displays on the mouse and keyboard. None of that exists yet.

## Credits

The protocols were worked out by other people:

- Mouse battery read: [Aiacos/ajazz-control-center](https://github.com/Aiacos/ajazz-control-center) (AJ-series battery notes).
- Keyboard battery read: [krisgfx9/Wireless-Device-Battery-Monitor](https://github.com/krisgfx9/Wireless-Device-Battery-Monitor) and the projects it cites, including [donglover69/sonix-keyboard-studio](https://github.com/donglover69/sonix-keyboard-studio).

The code here is an independent implementation.

## License

MIT. See [LICENSE](LICENSE).
