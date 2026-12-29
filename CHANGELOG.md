# Changelog

## 0.2.2-alpha (unreleased)

- Eject now ejects every local disk, as Finder and `diskutil eject` do. Before, disks whose medium macOS reports as not ejectable (most external SSDs and hard disks) were only unmounted: they stayed in Disk Utility, and could be mounted from there.
- A disk still there a few seconds after an eject shows in the list again, as it is. Before, it stayed hidden until it was unplugged, even when mounted again from Disk Utility.
- Fixed a rare hang waiting for a system tool (`diskutil`, `osascript`) to finish.

## 0.2.1-alpha

- The menu no longer closes after Unmount or Mount in a disk's submenu: its rows are updated in place instead of being replaced while clicked.
- An unmounted disk's name is greyed out along with its icon, and its row has a mount button next to the eject button. It mounts every volume of the disk, asking for passwords as needed.
- The menu no longer closes when an ejected disk's row folds away.
- Each disk's row has an unmount button left of eject (the eject symbol in outline); once the disk is unmounted, the same place mounts it again with that symbol upside down. A lock after the name marks an encrypted disk and is no longer used as a button.
- A click on a disk's row opens it in Finder; with Option held, Finder's Get Info window. On a disk that isn't mounted the click does nothing, and the submenu no longer closes on a click.
- With more than one volume, the submenu lists each with its own buttons: Show in Finder and unmount, or mount. A click elsewhere on a volume does nothing.
- The eject and mount buttons sit closer together.
- Check for Updates runs inside the menu, which stays open: the row shows the check, then "Unmount Bar is up to date", the error, or the new version with a small Update… button in the accent colour.
- Check for Updates in the menu (manual only): a small window offers the new version, with Skip This Version and Later, downloads it, checks its checksum and signature, waits until no disk operation is under way, and replaces the app in one atomic step. Cancelling, failing or quitting before that step changes nothing and leaves nothing downloaded behind.

## 0.2.0-alpha

- Renamed from WhoLocks to Unmount Bar (app, bundle `io.github.milka713.UnmountBar`, repository).
- Unmount without ejecting: the disk stays connected and listed as "Not mounted", and its volumes can be mounted again from the submenu.
- Encrypted APFS volumes, which macOS locks on unmount, ask for their password to mount again; a wrong password asks again. The password is passed to `diskutil` on standard input and not kept.
- A disk no longer drops out of the list for a moment right after it is mounted.
- Slightly smaller menu bar icon.
- Tested on a USB flash drive as well as disk images.

## 0.1.0-alpha

First alpha, tested on disk images.

- Menu bar item with the connected external disks, updated as they come and go.
- An eject button on each disk: the menu stays open, shows the eject and a check mark, and the disk's row folds away.
- Each disk's submenu: Eject, and the programs using the disk, refreshed while it is open.
- Eject All asks first, then ejects the disks one after another.
- Eject with quick retries; when a disk stays busy, an alert lists who holds it and can quit them (gently, then by force) and eject.
- APFS disks are ejected down to the physical device.
- Administrator password asked only to end system processes (Spotlight, Time Machine).
- English (a Russian translation is ready in the source, not shipped yet).
- Signed ad hoc, not notarized: remove the quarantine after installing (see README).
