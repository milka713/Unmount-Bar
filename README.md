# WhoLocks

**English** · [Русский](README.ru.md)

WhoLocks is a menu bar app for macOS that lists external disks and ejects them. When a disk can't be ejected because it's in use, the app shows which processes are using it and can quit them before ejecting.

Status: alpha. Tested on disk images so far, not yet on physical USB drives.

## Features

- Lists connected external disks: USB and Thunderbolt drives, SD cards, disk images and network shares. The list updates when disks are connected or removed.
- Each disk has an eject button. The menu stays open during the eject, then shows a check mark and removes the disk from the list.
- Each disk has a submenu with the processes currently using it: open files, a working directory on the disk (for example a Terminal window), Spotlight indexing. The list refreshes every two seconds while the submenu is open.
- If the disk is busy, the eject is retried a few times, since system services often release it within a second or two. If it is still busy, a dialog lists the processes and offers to quit them and eject. Processes are ended in this order:
  1. apps are asked to quit, as with ⌘Q, so they can offer to save changes;
  2. a running Time Machine backup is stopped;
  3. other processes receive SIGTERM.

  Force quit (SIGKILL) and a forced unmount are available as separate, explicit choices, each with a warning.
- For APFS disks, the physical device is ejected along with the APFS container.
- Eject All asks for confirmation and ejects the disks one at a time.
- Uses the standard macOS menu and alerts, so the look follows the system version (Liquid Glass on macOS 26 and later).
- No background polling. Processes are looked up only while a disk's submenu or the dialog is open. The app doesn't read from the disks, so it won't wake a sleeping drive.

The interface is in English. A Russian translation is in `Resources/ru.lproj` and isn't included in builds yet.

## Requirements

- macOS 14 or later.
- Intel or Apple Silicon (universal binary).

## Installation

1. Download `WhoLocks-<version>.dmg` from [Releases](https://github.com/milka713/WhoLocks/releases).
2. Open the disk image and drag WhoLocks to Applications. Don't run it from the disk image.
3. For alpha builds, remove the quarantine attribute (see below).
4. Open WhoLocks from Applications. It appears in the menu bar; there is no Dock icon or main window.
5. To start it at login, enable **Open at Login** in its menu.

### Quarantine

macOS adds a quarantine attribute to downloaded files. An app with this attribute opens only if it's signed with a Developer ID and notarized by Apple. Alpha builds are signed ad hoc and not notarized, so macOS will refuse to open the app and report that it can't verify it is free of malware.

After copying the app to Applications, run in Terminal:

```sh
xattr -dr com.apple.quarantine /Applications/WhoLocks.app
```

This removes the attribute from WhoLocks only and doesn't change any system settings.

Alternatively, try to open the app once, close the warning, then open **System Settings › Privacy & Security** and click **Open Anyway** next to the WhoLocks message.

Signed and notarized releases won't need this step.

Each release includes a `.sha256` file. To verify the download, place it next to the disk image and run in that folder:

```sh
shasum -a 256 -c WhoLocks-<version>.dmg.sha256
```

## Usage

- Click the menu bar icon to see the disks. Click the eject button at the end of a disk's row to eject it.
- Hover over a disk to see the processes using it. Clicking a process quits only that process.
- **Eject All…** (⌘E) ejects all disks after confirmation.
- Ending processes owned by root (Spotlight, Time Machine) requires an administrator password, which macOS asks for once.

## How it works

| Part | Implementation |
|---|---|
| Disk list | DiskArbitration callbacks and NSWorkspace mount notifications. Volumes come from `FileManager.mountedVolumeURLs`, grouped by physical disk through IOKit. |
| Processes using a disk | libproc: `proc_listpidspath` with `PROC_LISTPIDSPATH_PATH_IS_VOLUME` (the call used by `lsof` and `fuser`), then each process's open files and working directory. |
| Process that blocked the eject | `FileManager.unmountVolume` reports its PID in `NSFileManagerUnmountDissentingProcessIdentifierErrorKey`. |
| Eject | `FileManager.unmountVolume` for each volume, then `DADiskEject` on the physical disk. Forced unmount: `DADiskUnmount` with `kDADiskUnmountOptionForce`. |
| Ending processes | `NSRunningApplication.terminate()` for apps, `tmutil stopbackup` for Time Machine, SIGTERM (SIGHUP for shells) for others. Root processes are signalled through the macOS administrator prompt. |
| UI | `NSStatusItem` with an `NSMenu`, which gives the system highlight, menu placement and behaviour over full-screen apps and across Spaces. Disk rows are menu items with custom views, so clicking eject doesn't close the menu. Dialogs are `NSAlert` with a SwiftUI accessory view. |

Source layout:

- `Sources/WhoLocksCore`: disks, processes, ejecting and ending processes; no UI. `EjectFlow` contains the busy → ask → quit → retry → force sequence behind a protocol, so it can be tested with fake services.
- `Sources/WhoLocks`: the menu bar app. It runs as an agent (`LSUIElement`): no Dock icon, and its menu opens over full-screen apps.

Without administrator rights, macOS shows an app only the current user's processes. Root processes appear in the list when macOS reports one of them as the cause of a failed eject. A privileged helper is planned; see `RESEARCH.md`.

## Building

Requires Xcode 26 or later, selected with `xcode-select` (its macOS 26 SDK provides Liquid Glass).

```sh
scripts/build-app.sh    # build/WhoLocks.app, universal, signed ad hoc
scripts/test.sh         # tests and line coverage
```

Disk image, built the same way as for releases:

```sh
python3 -m venv build/dmgbuild
build/dmgbuild/bin/pip install --require-hashes -r scripts/dmgbuild-requirements.txt
DMGBUILD=build/dmgbuild/bin/dmgbuild scripts/package-release.sh
```

### Tests

- `EjectFlowTests`: all paths of the eject flow with scripted services.
- `ModelTests`: process catalog, drive model, DiskArbitration result mapping.
- `SystemTests`: run on real disk images (HFS+, APFS, ExFAT, FAT). They attach a disk, hold it with real processes (working directory, file open for writing or reading), scan it, and eject it free, busy and forced. They also cover the APFS physical disk lookup, attach and detach in the monitor, and ending processes with SIGTERM, SIGHUP and SIGKILL.
- `PresentationTests`: names, subtitles, icons, menu items.
- `MenuTests`: the menu and disk submenus with fake disks: rows appearing, updating, ejecting and being removed; the Eject All confirmation; the login switch.
- `CoordinatorAndAlertTests`: ejects started from the menu, Eject All ordering, and the text, buttons and responses of each dialog.
- `LanguageTests`: every UI string has a Russian translation with matching arguments.

### Releases

Releases are currently built on a Mac and uploaded manually:

```sh
WL_VERSION=0.1.0-alpha scripts/build-app.sh
DMGBUILD=build/dmgbuild/bin/dmgbuild scripts/package-release.sh
gh release create v0.1.0-alpha build/release/* --prerelease --title "WhoLocks 0.1.0-alpha" --notes-file CHANGELOG.md
```

With `WL_SIGN_IDENTITY` set to a Developer ID Application identity, the app is signed with the hardened runtime. With `ASC_KEY_PATH`, `ASC_KEY_ID` and `ASC_ISSUER_ID` (an App Store Connect API key), the disk image is also notarized and stapled.

The GitHub Actions workflows (`ci.yml`, `release.yml`) run only when started manually.

## License

[MIT](LICENSE).
