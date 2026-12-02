# Bazuca Bright

The Mac's brightness and volume keys for external monitors — an alternative to Lunar and MonitorControl.

![The Bazuca Bright menu: brightness for the built-in and external displays, and the external monitor's volume](screenshots/01-brightness-and-volume-sliders.webp)

## Features

- Brightness keys change the display under the mouse cursor: the built-in screen or an external monitor (DDC/CI).
- Volume keys change the monitor's own volume while the sound goes to it (DisplayPort/HDMI).
- On-screen indicator like the system one.
- Settings in the menu bar (light bulb); config in `~/.config/bright/config`, log in `~/Library/Logs/bright.log`.

## Requirements

macOS 12 or later, Apple silicon or Intel (one universal app).

## Install

1. Download `Bazuca-Bright.zip` from the [latest release](../../releases/latest) and unzip it.
2. Move **Bazuca Bright.app** to **Applications** and open it.
3. macOS will say it can't verify the developer: Bazuca Soft apps are free and not notarized by Apple. Open
**System Settings › Privacy & Security**, scroll down and click **Open Anyway** next to "Bazuca Bright" (only the first time).
4. Allow it in **System Settings › Privacy & Security › Accessibility** (it needs this to read the brightness and volume keys).

The first time you open it, Bazuca Bright also starts at every login. To stop that, turn off **Start at Login** in the light bulb menu.

Because the app isn't signed with a paid Apple certificate, macOS asks for the permissions again after each update.

## Build from source

Requires Xcode (the command line tools alone lack `actool`, used for the icon).

```sh
make            # builds and installs /Applications/Bazuca Bright.app
```

Optional `local.mk` (ignored by git) for your own settings, for example `SIGN = Apple Development` to sign with
your certificate so the permissions survive rebuilds.

## License

MIT — see [LICENSE](LICENSE). © 2026 Francisco Pedroso (Bazuca Soft).
