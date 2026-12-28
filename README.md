# WhoLocks

**English** · [Русский](README.ru.md)

You know the message: *"The disk wasn't ejected because one or more programs may be using it."* macOS never says which programs. WhoLocks does. It's a small menu bar app that lists your external disks, shows what's holding each one, and can close those programs and finish the eject for you.

> **Alpha.** So far I've tested it on disk images. Real USB drives are next.

## Features

- All your external disks in the menu bar: USB and Thunderbolt drives, SD cards, disk images, network shares. The list updates by itself when you plug something in or out.
- An eject button on every disk, like in Finder's sidebar. The menu stays open while it works, shows a check mark when the disk can be unplugged, and the row slides away.
- Hover a disk to see who's using it right now: an app with a file open, a Terminal window sitting in one of its folders, Spotlight indexing it, and so on.
- If the disk is busy, WhoLocks waits a moment and tries again (Spotlight usually lets go on its own). If something still holds it, you get a dialog with the list of programs and a button to quit them and eject. It goes gently:
  1. apps get a normal Quit, like ⌘Q, so they can ask you to save your work;
  2. a running Time Machine backup is stopped;
  3. other processes get SIGTERM and can close their files.

  Force Quit (SIGKILL) and a forced unmount are there too, but only when you ask for them, and you get a warning first.
- APFS disks are ejected all the way. The physical drive goes too, not just the APFS container.
- Eject All asks before it starts, then ejects the disks one at a time.
- It looks like part of macOS because it uses the system menu and system alerts: Liquid Glass on macOS 26 and later, the usual materials on 14 and 15.
- It stays out of the way. It never polls and does nothing in the background. Processes are looked up only while a disk's submenu or the dialog is open, and the app never reads from your disks, so a sleeping hard drive stays asleep.

The app is in English for now. A Russian translation is already in the repo (`Resources/ru.lproj`) and will ship later.

## Requirements

macOS 14 Sonoma or newer, on Intel or Apple Silicon. It's one universal app.

## Installation

1. Grab `WhoLocks-<version>.dmg` from [Releases](https://github.com/milka713/WhoLocks/releases).
2. Open it and drag WhoLocks into Applications. Don't run it straight from the disk image.
3. Alpha builds only: remove the quarantine flag (see below).
4. Launch WhoLocks from Applications. You'll find it in the menu bar; there's no Dock icon and no window.
5. If you want it to start with your Mac, turn on **Open at Login** in its menu.

### About the quarantine

macOS marks every file you download from the internet as quarantined. A quarantined app will only open if it's signed with an Apple Developer ID and notarized by Apple. The alpha builds aren't yet (they're signed ad hoc), so the first time you open WhoLocks, macOS will say it *could not verify "WhoLocks" is free of malware* and refuse to open it.

To fix that, copy the app to Applications and run this once in Terminal:

```sh
xattr -dr com.apple.quarantine /Applications/WhoLocks.app
```

This only removes the "downloaded from the internet" flag from WhoLocks. No system settings change.

If you'd rather not use Terminal: try to open WhoLocks once and close the warning. Then go to **System Settings › Privacy & Security**, scroll down, click **Open Anyway** next to WhoLocks, and enter your password.

Once releases are signed and notarized, you won't need any of this.

Each release also has a `.sha256` file. To check your download, put it next to the DMG and run, in that folder:

```sh
shasum -a 256 -c WhoLocks-<version>.dmg.sha256
```

## Usage

- Click the menu bar icon to see your disks, then click the eject button at the end of a row.
- Hover a disk to see what's using it. Click a program there to quit just that one.
- **Eject All…** (⌘E) ejects everything after asking you first.
- Spotlight and Time Machine run as root. To stop them, macOS asks for an administrator password once.

## How it works

| What | How |
|---|---|
| Finding disks | DiskArbitration callbacks plus NSWorkspace mount notifications. Volumes come from `FileManager.mountedVolumeURLs` and are grouped by physical disk through IOKit. |
| Who's holding a disk | libproc: `proc_listpidspath` with `PROC_LISTPIDSPATH_PATH_IS_VOLUME` (the same kernel call `lsof` and `fuser` rely on), then each process's open files and working directory. |
| Who refused the eject | `FileManager.unmountVolume` returns the PID of the process that refused (`NSFileManagerUnmountDissentingProcessIdentifierErrorKey`). |
| Ejecting | `FileManager.unmountVolume` for each volume, then `DADiskEject` on the physical disk. A forced unmount uses `DADiskUnmount` with `kDADiskUnmountOptionForce`. |
| Quitting processes | `NSRunningApplication.terminate()` for apps, `tmutil stopbackup` for Time Machine, SIGTERM or SIGHUP for the rest. Root processes go through the standard macOS admin prompt. |
| UI | `NSStatusItem` with a real `NSMenu`, so highlighting, placement, full-screen apps and Spaces all behave like the system's own menu bar items. Disk rows are menu items with custom views: clicking one doesn't close the menu, and rows can grow and shrink while it's open. Dialogs are `NSAlert` with a SwiftUI list inside. |

The code is in two parts:

- `Sources/WhoLocksCore` handles disks, processes, ejecting and quitting, with no UI. The whole "busy → ask → quit → retry → force" sequence lives in `EjectFlow`, behind a protocol, so tests can run it with fake services.
- `Sources/WhoLocks` is the menu bar app itself. It's an agent app (`LSUIElement`), which is why it has no Dock icon and its menu opens over full-screen apps.

Without admin rights, macOS only lets an app see the current user's processes. Root processes like Spotlight and Time Machine show up when macOS names one of them as the reason the eject failed. A privileged helper that can see everything is on the list; notes are in `RESEARCH.md`.

## Building

You need Xcode 26 or newer selected with `xcode-select`. Liquid Glass comes from its macOS 26 SDK.

```sh
scripts/build-app.sh    # build/WhoLocks.app, universal, signed ad hoc
scripts/test.sh         # tests and line coverage
```

To build the disk image the same way releases are built:

```sh
python3 -m venv build/dmgbuild
build/dmgbuild/bin/pip install --require-hashes -r scripts/dmgbuild-requirements.txt
DMGBUILD=build/dmgbuild/bin/dmgbuild scripts/package-release.sh
```

### Tests

- `EjectFlowTests`: every path through the eject flow, using scripted services.
- `ModelTests`: the process catalog, the drive model, and how DiskArbitration results are read.
- `SystemTests`: these run against real disk images (HFS+, APFS, ExFAT, FAT). They attach a disk, keep it busy with real processes (a working directory, a file open for writing or reading), find them, and eject the disk free, busy and forced. They also check the APFS physical-disk lookup, watch the monitor follow attach and detach, and quit processes with SIGTERM, SIGHUP and SIGKILL.
- `PresentationTests`: names, subtitles, icons, menu items.
- `MenuTests`: the menu and the disk submenus with fake disks. Rows appear, update, show the eject and slide away; Eject All asks first; the login switch works.
- `CoordinatorAndAlertTests`: ejecting from the menu (one at a time for Eject All), and the text, buttons and answers of every dialog.
- `LanguageTests`: every string in the app has a Russian translation with the same arguments.

### Releases

For now I build releases on my Mac and upload them by hand:

```sh
WL_VERSION=0.1.0-alpha scripts/build-app.sh
DMGBUILD=build/dmgbuild/bin/dmgbuild scripts/package-release.sh
gh release create v0.1.0-alpha build/release/* --prerelease --title "WhoLocks 0.1.0-alpha" --notes-file CHANGELOG.md
```

Set `WL_SIGN_IDENTITY` to a Developer ID Application identity and the app is signed with the hardened runtime. Add `ASC_KEY_PATH`, `ASC_KEY_ID` and `ASC_ISSUER_ID` (an App Store Connect API key) and the disk image is notarized and stapled as well.

The GitHub Actions workflows (`ci.yml`, `release.yml`) only run when started manually.

## License

[MIT](LICENSE). Use it, change it, share it.
