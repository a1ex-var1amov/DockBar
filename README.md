# DockBar

A flat, full-width bar that replaces Apple's Dock on macOS. Your apps sit in the middle, with the clock and music on the left and system readings on the right.

## What it does

- **Apps:** starts with your Dock's pinned apps and folders. Drag to rearrange, drag an app or folder in from Finder to add it, or drag an app's icon out to remove it.
- **Trash:** click to open it, drop files on it to delete them, or right-click to empty it.
- **Window previews:** rest the pointer on an app to see its open windows, and click one to bring it forward.
- **Widgets:** calendar with your next meeting, now playing (Spotify and Music), battery, memory, CPU and network. Click CPU or memory to see which apps are using the most.
- **Badges and Handoff:** shows unread counts and pages offered by your nearby devices.
- **Desktops:** a numbered button for each desktop (Space), with the current one highlighted. Click a number or scroll on the bar to switch. It appears once you have more than one desktop, and each display shows its own.
- **Only what's open here:** unpinned apps show up only on the desktops where they have windows. Pinned apps always stay, with a fainter dot while they're open on another desktop. You can turn this off in Settings.
- **Several displays:** choose which displays get a bar, and set the apps, widgets and icon size for each.
- **Focus mode:** blurs the bar while the front app's window is maximized, on each display separately. Point at the bar to bring it back. Click the eye near the right end of the bar to turn it on or off.
- **Minimize all windows:** click the button at the right end of the bar to clear the desktop, and click it again to bring the same windows back.
- **Stays out of the way:** hides when an app or game is full screen, and keeps maximized windows from sitting behind the bar.

## Install

Needs macOS 26 or later.

```sh
brew install --cask a1ex-var1amov/tap/dockbar
```

macOS blocks DockBar at first. Homebrew marks downloaded apps as quarantined, and macOS only opens a quarantined app without a warning if Apple has notarized it. DockBar is self-signed and not notarized, so Apple hasn't checked it. If you trust it, clear the flag and open it:

```sh
xattr -dr com.apple.quarantine /Applications/DockBar.app
open /Applications/DockBar.app
```

Or open it, click **Done** (not **Move to Trash**) in the message, then click **Open Anyway** in **System Settings > Privacy & Security**.

If you built DockBar from source before, quit it and delete `~/Applications/DockBar.app` first, so that only one copy starts at login.

## Build from source

Needs macOS 26 or later, and Xcode or its Command Line Tools (`xcode-select --install`).

```sh
./build.sh
open ~/Applications/DockBar.app
```

The script builds the app into `~/Applications` and runs its self-check. DockBar starts at login by default. You can turn that off by right-clicking the bar.

### Keeping permissions between builds

Without a signing certificate, macOS treats every build as a new app and asks for permissions again. To avoid that, create one in Keychain Access under **Certificate Assistant > Create a Certificate**, with the name `DockBar Signing`, the identity type **Self-Signed Root** and the certificate type **Code Signing**. `build.sh` uses it automatically.

### Making a release

Set the version in `Info.plist`, then run `./release.sh`. It builds `dist/DockBar-<version>.zip`, signed with the `DockBar Signing` certificate above. Add `--publish` to also create the GitHub release and update the Homebrew tap, which needs the `gh` command line tool. With a Developer ID certificate it notarizes the app too, as described at the top of the script.

## Permissions

All of these are optional.

| Permission | Used for |
| --- | --- |
| Accessibility | Badges, Handoff, window lists, minimizing all windows, keeping windows off the bar, switching desktops |
| Screen Recording | Pictures in window previews |
| Calendar | Events and the next meeting |
| Automation (Spotify, Music) | The song playing at launch, and the playback buttons |
| Automation (Finder) | Emptying the Trash |
| Desktop, Documents and Downloads | Listing recent files in those folders |

## Going back to Apple's Dock

Right-click the bar and choose **Quit and Restore Apple's Dock**. If the Dock ever stays hidden, run:

```sh
/Applications/DockBar.app/Contents/MacOS/DockBar --restore
```

If you built it from source, the app is in `~/Applications` instead.

DockBar hides Apple's Dock by changing its auto-hide settings, and puts your own values back when it quits. If DockBar crashes, it reopens itself. After three crashes in two minutes, it stops and restores Apple's Dock.

## Good to know

- DockBar uses a few private macOS functions, for matching windows to their previews, listing desktops and what's on them, detecting full-screen spaces and grouping helper processes. A macOS update could break those, and they rule out the Mac App Store.
- macOS has no function for switching desktops. From macOS 26.6, DockBar posts a very fast trackpad swipe, which skips the slide. That relies on undocumented event details, so a macOS update could break it. Where it doesn't work, and on earlier versions, DockBar presses the **Move left a space** and **Move right a space** shortcuts instead, so keep them on in **System Settings > Keyboard > Keyboard Shortcuts > Mission Control**.
- Force-quitting counts as a crash, so the bar comes back. Use the menu to quit.

## License

[MIT](LICENSE). Parts are based on other MIT projects, listed in [NOTICES.md](NOTICES.md).
