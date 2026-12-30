# Unmount Bar

**English** · [Русский](README.ru.md)

Unmount Bar is a menu bar app for macOS that lists external disks, ejects them, and unmounts or mounts them without unplugging. When a disk can't be ejected because it's in use, the app shows which processes are using it and can quit them first.

The project was called WhoLocks before 0.2.0.

Status: alpha. Tested on disk images and a USB flash drive.

## Features

- Lists connected external disks: USB and Thunderbolt drives, SD cards, disk images and network shares. The list updates when disks are connected or removed. It is read in the background, so a network share whose server has gone never freezes the menu.
- Each disk has an eject button. The menu stays open during the eject, then shows a check mark and removes the disk from the list.
- Each disk has a submenu with the processes currently using it: open files, a working directory on the disk (for example a Terminal window), Spotlight indexing. The list refreshes every two seconds while the submenu is open.
- If the disk is busy, the eject is retried a few times, since system services often release it within a second or two. If it is still busy, a dialog lists the processes and offers to quit them and eject. Processes are ended in this order:
  1. apps are asked to quit, as with ⌘Q, so they can offer to save changes;
  2. a running Time Machine backup is stopped;
  3. other processes receive SIGTERM.

  Force quit (SIGKILL) and a forced unmount are available as separate, explicit choices, each with a warning.
- For APFS disks, the physical device is ejected along with the APFS container.
- Each row answers one question: can the disk be unplugged now? A mounted disk shows its space and one button, eject. A disk that isn't mounted but whose device still runs says "Eject before unplugging" and has a mount button next to eject. Many hard disk cases stay connected after an eject: the disk is stopped, but the device doesn't leave the system. Such a disk stays in the list, greyed out and marked "Stopped — safe to unplug", with a green check where the eject button was and a mount button, which wakes it. Unmount Bar knows a disk is stopped only from its own eject: any mount attempt spins it up, so after a cancelled mount the row says "eject before unplugging" again.
- **Unmount** (in the drive's submenu) unmounts a disk's volumes and leaves the device connected, to be mounted again without unplugging it. It is in the submenu rather than the row, since ejecting is almost always what is wanted. The disk stays in the list with its name and icon greyed out, and the mount button in its row mounts it again. With several volumes, the submenu has unmount and mount buttons for each, and Show in Finder for each mounted one. The same dialogs as for ejecting appear if something is using the disk. A lock after a name only marks an encrypted disk or volume.
- Encrypted APFS volumes: macOS locks such a volume every time it is unmounted, so mounting it again asks for its password. A wrong password asks again. The password goes to Apple's `diskutil` on its standard input, never on the command line, and isn't stored anywhere.
- Eject All asks for confirmation and ejects the disks one at a time.
- **Check for Updates…** in the menu looks for a newer release on GitHub, only when you click it; the app never checks by itself. The check runs in the menu, which stays open, and shows its result there: up to date, the error, or the new version with a small **Update…** button. That button opens a small window that offers the new version (Install Update, Skip This Version, Later), downloads it with a progress bar and installs it; the app then reopens. The update waits until no disk is being ejected, unmounted or mounted, and while the new version is put in place nothing new starts.
- Uses the standard macOS menu and alerts, so the look follows the system version (Liquid Glass on macOS 26 and later).
- No background polling. Processes are looked up only while a disk's submenu or the dialog is open. The app doesn't read from the disks, so it won't wake a sleeping drive.

The interface is in English. A Russian translation is in `Resources/ru.lproj` and isn't included in builds yet.

## Requirements

- macOS 14 or later.
- Intel or Apple Silicon (universal binary).

## Installation

1. Download `UnmountBar-<version>.dmg` from [Releases](https://github.com/milka713/Unmount-Bar/releases).
2. Open the disk image and drag Unmount Bar to Applications. Don't run it from the disk image.
3. For alpha builds, remove the quarantine attribute (see below).
4. Open Unmount Bar from Applications. It appears in the menu bar; there is no Dock icon or main window.
5. To start it at login, enable **Open at Login** in its menu.

### Quarantine

macOS adds a quarantine attribute to downloaded files. An app with this attribute opens only if it's signed with a Developer ID and notarized by Apple. Alpha builds are signed ad hoc and not notarized, so macOS will refuse to open the app and report that it can't verify it is free of malware.

After copying the app to Applications, run in Terminal:

```sh
xattr -dr com.apple.quarantine "/Applications/Unmount Bar.app"
```

This removes the attribute from Unmount Bar only and doesn't change any system settings.

Alternatively, try to open the app once, close the warning, then open **System Settings › Privacy & Security** and click **Open Anyway** next to the Unmount Bar message.

Signed and notarized releases won't need this step.

Each release includes a `.sha256` file. To verify the download, place it next to the disk image and run in that folder:

```sh
shasum -a 256 -c UnmountBar-<version>.dmg.sha256
```

## Usage

- Click the menu bar icon to see the disks. Click the eject button at the end of a disk's row to eject it.
- Click a disk's row to open it in Finder; Option-click shows Finder's Get Info window. The first time, macOS asks whether Unmount Bar may control Finder: Get Info has no other public interface.
- Hover over a disk to see the processes using it. Clicking a process quits only that process.
- Before unplugging a disk, press eject and, for a hard disk, wait until it is quiet. A row that still says "Stopped — safe to unplug" after that is fine to unplug. Unmount (in the submenu) only detaches the file system: the device keeps running.
- **Eject All…** (⌘E) ejects all disks after confirmation.
- Ending processes owned by root (Spotlight, Time Machine) requires an administrator password, which macOS asks for once.

## How it works

| Part | Implementation |
|---|---|
| Disk list | DiskArbitration callbacks and NSWorkspace mount notifications. Mounted volumes come from `FileManager.mountedVolumeURLs`; volumes that aren't mounted come from the IOKit leaf media (`IOMedia`, `Leaf`) that DiskArbitration reports as mountable. System volumes (EFI, Recovery, APFS volumes with a role) are skipped. Everything is grouped by physical disk through IOKit. |
| Processes using a disk | libproc: `proc_listpidspath` with `PROC_LISTPIDSPATH_PATH_IS_VOLUME` (the call used by `lsof` and `fuser`), then each process's open files and working directory. |
| Process that blocked the eject | `FileManager.unmountVolume` reports its PID in `NSFileManagerUnmountDissentingProcessIdentifierErrorKey`. |
| Eject | `FileManager.unmountVolume` for each volume, then `DADiskEject` on the physical disk, whatever its medium's "ejectable" flag says (most external SSDs and hard disks say no, and are ejected all the same, as by Finder). Forced unmount: `DADiskUnmount` with `kDADiskUnmountOptionForce`. |
| Unmount and mount | Unmount: the same per-volume unmount as for ejecting, without `DADiskEject`. Mount: `DADiskMount`. Whether an encrypted APFS volume is locked is read from its `Locked` property in the I/O Registry; any other mount failure is shown as it is, never taken for a missing password, and a volume that turns out to be mounted already counts as mounted. There is no public API that takes a password, so for a locked volume the app runs `diskutil apfs unlockVolume <volume> -stdinpassphrase -nomount`, then `DADiskMount`. |
| Updates | The GitHub releases API, asked only on Check for Updates. The newest release with a `UnmountBar-<version>.dmg` and its `.sha256` is offered (pre-releases only to someone running one). The image is downloaded with URLSession into a temporary folder on the app's volume, its SHA-256 checked, mounted hidden and read-only, and the app copied out of it; the copy must have the same bundle identifier and pass `codesign --verify --strict` against a requirement: a build signed with a Developer ID takes only a release signed by the same team, so a release signed by anyone else (or ad hoc) is refused. A build signed ad hoc has no team to pin, so it asks only for a valid signature with the same bundle identifier; the releases are signed ad hoc until the project has a Developer ID, and the first signed release pins its team from then on. If the helper that reopens the app can't start, the new version is opened before the old one quits. Then the app is replaced with `FileManager.replaceItemAt`, one atomic swap, and reopened. Cancelling, a failure or quitting at any point before the swap changes nothing and deletes what was downloaded. |
| Ending processes | `NSRunningApplication.terminate()` for apps, `tmutil stopbackup` for Time Machine, SIGTERM (SIGHUP for shells) for others. Root processes are signalled through the macOS administrator prompt. |
| UI | `NSStatusItem` with an `NSMenu`, which gives the system highlight, menu placement and behaviour over full-screen apps and across Spaces. Disk rows are menu items with custom views, so clicking eject doesn't close the menu. Get Info is asked of Finder with `osascript`, the paths passed as arguments. Dialogs are `NSAlert` with a SwiftUI accessory view. |

Source layout:

- `Sources/UnmountBarCore`: disks, processes, ejecting and ending processes; no UI. `EjectFlow` contains the busy → ask → quit → retry → force sequence behind a protocol, so it can be tested with fake services.
- `Sources/UnmountBar`: the menu bar app. It runs as an agent (`LSUIElement`): no Dock icon, and its menu opens over full-screen apps.

Without administrator rights, macOS shows an app only the current user's processes. Root processes appear in the list when macOS reports one of them as the cause of a failed eject. A privileged helper is planned; see `RESEARCH.md`.

## Building

Requires Xcode 26 or later, selected with `xcode-select` (its macOS 26 SDK provides Liquid Glass).

```sh
scripts/build-app.sh    # build/Unmount Bar.app, universal, signed ad hoc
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
- `MountTests`: on real disk images (HFS+, APFS, ExFAT): unmount keeps the disk attached and listed, mount brings it back; an encrypted APFS image is locked after unmount (its I/O Registry `Locked` property), refuses a plain mount and a wrong password, and mounts after the right one; mounting a volume that is already mounted succeeds.
- `SystemTests`: run on real disk images (HFS+, APFS, ExFAT, FAT). They attach a disk, hold it with real processes (working directory, file open for writing or reading), scan it, and eject it free, busy and forced. They also cover the APFS physical disk lookup, attach and detach in the monitor, and ending processes with SIGTERM, SIGHUP and SIGKILL.
- `PresentationTests`: names, subtitles, icons, menu items.
- `MenuTests`: the menu and disk submenus with fake disks: rows appearing, updating, ejecting and being removed; the Eject All confirmation; the login switch.
- `CoordinatorAndAlertTests`: ejects started from the menu, Eject All ordering, and the text, buttons and responses of each dialog.
- `MountUITests`: unmount and mount from the menu, the password prompt and its retries, and the unmount wording of the dialogs.
- `UpdateTests`, `UpdateInstallerTests`: version order, picking the release, and the whole install on real files: a signed test app in a disk image, downloaded, checked and put in place; a damaged download, another app, a broken signature, a signature from another developer and a read-only folder are refused.
- `UpdaterTests`: the update's steps with fake ones: offer, skip, later, waiting while a disk is busy, cancelling the download (nothing left behind), quitting during the update, failures, and the window.
- `LanguageTests`: every UI string has a Russian translation with matching arguments.

### Releases

Releases are currently built on a Mac and uploaded manually:

```sh
WL_VERSION=0.2.2-alpha scripts/build-app.sh
DMGBUILD=build/dmgbuild/bin/dmgbuild scripts/package-release.sh
gh release create v0.2.2-alpha build/release/* --prerelease --title "Unmount Bar 0.2.2-alpha" --notes-file CHANGELOG.md
```

With `WL_SIGN_IDENTITY` set to a Developer ID Application identity, the app is signed with the hardened runtime. With `ASC_KEY_PATH`, `ASC_KEY_ID` and `ASC_ISSUER_ID` (an App Store Connect API key), the disk image is also notarized and stapled.

The GitHub Actions workflows (`ci.yml`, `release.yml`) run only when started manually.

## License

[MIT](LICENSE).
