# Changelog

## 0.2.1-alpha (unreleased)

- The menu no longer closes after Unmount or Mount in a disk's submenu: its rows are updated in place instead of being replaced while clicked.
- An unmounted disk's name is greyed out along with its icon, and its row has a mount button next to the eject button. It mounts every volume of the disk, asking for passwords as needed.
- The menu no longer closes when an ejected disk's row folds away.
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
