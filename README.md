<p align="center">
  <img src="docs/logo.png" width="128" alt="NoSleep icon">
</p>

# NoSleep

A minimal macOS menu bar app that keeps your Mac awake. One icon, three states, cycled with a left click:

<p align="center">
  <img src="docs/states.png" width="420" alt="The three states in the menu bar: white, yellow, red">
</p>

| Icon   | State     | Effect |
|--------|-----------|--------|
| white  | Off       | normal behaviour, the Mac may sleep |
| yellow | Awake     | no idle sleep while the lid is open |
| red    | Insomniac | no sleep at all, even with the lid closed |

Right click opens a menu to pick a state or quit. The white icon follows the menu bar appearance (black on a light menu bar).

## Install

Requires macOS 13+ and the Xcode command line tools.

```bash
git clone https://github.com/qpleple/no-sleep.git
cd no-sleep
./build.sh --install   # builds NoSleep.app, copies it to /Applications and launches it
```

Add it to System Settings › General › Login Items to start it at login.

## How it works

- **Yellow** holds an IOKit power assertion (`PreventUserIdleSystemSleep`). The display may still dim.
- **Red** runs `pmset -a disablesleep 1`, the only supported way to keep a MacBook awake with the lid closed. It needs root. The first time, macOS shows its administrator password prompt, which also installs `/etc/sudoers.d/nosleep`, a sudoers rule that lets your user run only `pmset -a disablesleep 0` and `pmset -a disablesleep 1` without a password. After that, entering red asks for Touch ID (or your login password if Touch ID isn't available), and leaving red or quitting asks for nothing. Sleep is re-enabled when you switch state or quit. To go back to the password prompt every time: `sudo rm /etc/sudoers.d/nosleep`.

In yellow only *system* sleep is blocked: the display still turns off. Red also holds a `PreventUserIdleDisplaySleep` assertion: with the lid closed, the screen is not cut by the lid but by the display idle timer, and once it is off nothing can wake it remotely, so screenshots and remote desktop (Chrome Remote Desktop) only get a black image. Since the display never sleeps, the idle lock never fires either, so red locks the session itself when the lid closes. Apps keep running behind the lock screen, Claude in Chrome screenshots and per-window captures (`screencapture -l <window id>`) still work; full-screen captures and remote desktop show the lock screen until you unlock. In yellow the lock screen still appears automatically or manually. Locking never stops your apps, so everything keeps running behind the lock screen.

If the app is killed while red, it detects `SleepDisabled 1` on next launch and starts in red so you can turn it off. Manual reset: `sudo pmset -a disablesleep 0`.

**Warning:** in red, a closed MacBook keeps running at full power. Don't put it in a bag.

## Project layout

- `Sources/NoSleep/main.swift` — the whole app, a single file, no Xcode project
- `make-icon.swift` — renders the app icon from the same SF Symbol
- `build.sh` — builds the Swift package and assembles `NoSleep.app`
- `docs/make-images.swift` — renders the README images

## License

MIT
