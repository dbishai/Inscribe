<p align="center"><img src="docs/icon.png" width="128" height="128" alt="Inscribe icon"></p>

# Inscribe

A small, native macOS app for writing a disk image (such as a Linux ISO) to a USB drive or memory card. It's built to follow **[Apple's Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines/)**, so it looks and behaves like the utilities that come with your Mac.

| Ready to write | Writing |
| --- | --- |
| <img src="docs/screenshots/ready-light.png" width="480" alt="The Inscribe window with an ISO image and a USB drive chosen, and a pasted checksum that the image matches"> | <img src="docs/screenshots/writing.png" width="440" alt="The writing sheet with a progress bar and time remaining"> |
| **Dark appearance** | **Done** |
| <img src="docs/screenshots/ready-dark.png" width="480" alt="The Inscribe window in dark appearance"> | <img src="docs/screenshots/finished-dark.png" width="440" alt="The finished sheet saying the drive is ready"> |

Inscribe has no root helper, no privileged daemon, and doesn't need Full Disk Access. To get write access to the drive, it asks macOS's own `authopen` tool, which shows the standard password prompt and passes back a file descriptor for that one device. Inscribe never runs as root. Nothing is installed, and nothing keeps running after you quit.

## Features

- **Lists only removable drives.** Internal disks, the startup disk, the disk holding the image, disk images, virtual, network and read-only devices are never shown. Anything Inscribe can't identify for certain is left out.
- **Asks before erasing.** The confirmation names the drive, its size and every volume on it.
- **Checks the drive again right before writing.** Disk numbers can be reused when drives are unplugged. So after unmounting, after authorization and just before writing, Inscribe confirms the drive is still the one you chose, and that the opened device matches its device number and size. It also blocks the drive from being remounted during the write.
- **Optional SHA-256 check.** Paste the checksum from the download page, or a whole `SHA256SUMS` file. The image is checked against it straight away, in the background, and **Write** stays unavailable until it matches. It's checked again just before anything on the drive is erased; if it doesn't match, nothing is written.
- **Verify after writing** (on by default). Reads the drive back and compares it with what was written.
- **Opens ISO images.** The Open dialog offers only ISO files. A file dragged onto the window is checked by its contents instead, so raw disk images work that way.
- **Refuses images that would produce an unbootable drive.** Compressed files (XZ, gzip, Zip, bzip2, Zstandard, 7-Zip) and Apple disk images (DMG) are recognized by their contents, whatever their name, and rejected with an explanation. It warns about ISOs that aren't hybrid, and about Windows installer ISOs, which need a different tool.
- **Ejects the drive when done.** It also keeps your Mac awake during the write, and asks before quitting mid-write.
- **Follow a write from the menu bar** (macOS 27.3 and later). Each write appears as a Live Activity showing the current step, progress and time remaining, then the result, which stays until you dismiss it, click **Done** or start another write. Quitting removes it.
- **Tells you when there's a new version.** At launch, at most once a day, Inscribe asks GitHub for the latest release and, if it's newer, offers to open its page. The request carries only its version number, and Inscribe downloads and installs nothing itself. Turn it off with **Inscribe ▸ Check for Updates Automatically**, or check any time with **Check for Updates…**.

## Follows Apple's Human Interface Guidelines

Inscribe uses standard macOS parts, arranged the way the [Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines/) describe, with Disk Utility's Restore sheet as the model:

- **Liquid Glass only where Apple puts it.** The toolbar and its buttons get the material from the system. The content is a plain grouped form on the standard window background, with no custom glass, gradients or backdrops ([Materials](https://developer.apple.com/design/human-interface-guidelines/materials)).
- **A standard window.** It has a normal title bar and unified toolbar. The window is titled by its task, "Write Image", not the app's name ([Windows](https://developer.apple.com/design/human-interface-guidelines/windows)).
- **One primary action, in the right place.** **Write…** is the only prominent button, on the trailing edge of the toolbar. **Write…** and **Choose…** end in an ellipsis because they lead to more choices ([Toolbars](https://developer.apple.com/design/human-interface-guidelines/toolbars), [Buttons](https://developer.apple.com/design/human-interface-guidelines/buttons)).
- **Standard controls.** A pop-up button for the drive, a switch for verification, and the system's own file and drive icons ([Pop-up buttons](https://developer.apple.com/design/human-interface-guidelines/pop-up-buttons), [Toggles](https://developer.apple.com/design/human-interface-guidelines/toggles)).
- **Optional fields stay quiet.** The SHA-256 checksum is a single row whose field just says “Optional” until you paste something in. Errors appear only once there's something to check. A long hash is truncated in the middle, so its start and end stay visible, and its tooltip shows it in full ([Text fields](https://developer.apple.com/design/human-interface-guidelines/text-fields)).
- **Feedback where you're looking.** The checksum's result appears right below the field: a small progress indicator while the image is checked, then whether it matches ([Feedback](https://developer.apple.com/design/human-interface-guidelines/feedback)).
- **Safe destructive actions.** Erasing asks first in a critical alert, and **Cancel** is the default button. Stopping a write in progress also asks first ([Alerts](https://developer.apple.com/design/human-interface-guidelines/alerts)).
- **Progress in a sheet.** A determinate progress bar shows the amount written and the time remaining, with more under **Details** ([Progress indicators](https://developer.apple.com/design/human-interface-guidelines/progress-indicators), [Sheets](https://developer.apple.com/design/human-interface-guidelines/sheets)).
- **Everything is in the menu bar, with keyboard shortcuts:** Open Image… (⌘O), Write to Drive… (⌘↩) and Stop Writing… (⌘.) ([The menu bar](https://developer.apple.com/design/human-interface-guidelines/the-menu-bar)).
- **A layered Liquid Glass app icon**, made in Icon Composer's `.icon` format: a silver Liquid Glass disc (the image) on navy, breaking up into fragments that fall onto the floor below, with a beam of light behind it that the glass visibly bends. It's generated by `scripts/make-icon.py`, where every shape, colour and glass setting is named, so it can be changed and regenerated ([App icons](https://developer.apple.com/design/human-interface-guidelines/app-icons)).
- **Light and Dark appearance, VoiceOver labels, tooltips, and drag and drop** of images onto the window. VoiceOver announces the checksum's result.

## Install

Download the latest `Inscribe-<version>.dmg` from the [Releases](../../releases) page, open it, and drag **Inscribe** to **Applications**. Each release lists the disk image's SHA-256 checksum.

If a release says it isn't notarized, macOS will refuse to open it the first time. Open **System Settings ▸ Privacy & Security** and click **Open Anyway**.

## Website

`docs/index.html` is a landing page for GitHub Pages, using the icon and screenshots in `docs/`. To publish it, open the repository's **Settings ▸ Pages**, choose **Deploy from a branch**, and pick the default branch and the `/docs` folder. Served at `https://<owner>.github.io/<repo>/`, its Download button links to that repository's latest release.

## Requirements

- macOS 26 or later (the menu bar Live Activity needs macOS 27.3)
- To build: Xcode 26 or later

## Building and running

Open **`Inscribe.xcodeproj`** in Xcode, choose the **Inscribe** scheme and **My Mac**, and press ⌘R.

To see SwiftUI previews of each window state, choose the **InscribeUI** scheme and open `Sources/InscribeUI/Previews.swift`. The previews use fake drives and a fake writer, so nothing touches a real disk.

The project is split in two:

- **`Inscribe.xcodeproj`** holds the macOS app target: the app's entry point and menu commands (`App/InscribeApp.swift`), its icon, and its bundle settings.
- **The Swift package** (`Package.swift`) holds everything else: the code, the views and the tests. It builds and tests on its own with `swift build` and `swift test`, and the app target uses its `InscribeCore` and `InscribeUI` libraries.

To build the app for distribution:

```sh
scripts/build-app.sh 1.0.0      # writes .build/app/Inscribe.app
```

This runs `xcodebuild` for a universal (Apple silicon and Intel) Release build and signs the app with the hardened runtime. To sign with a Developer ID, set `SIGN_IDENTITY`; otherwise the app is signed ad hoc, which only works on your own Mac. To pack it into a disk image with an Applications link:

```sh
scripts/make-dmg.sh .build/app/Inscribe.app Inscribe-1.0.0.dmg
```

## Formatting

Code follows [swift-format](https://github.com/swiftlang/swift-format), configured in `.swift-format`. A build plugin lints the package's targets as they build, so formatting problems show up as build warnings in Xcode and `swift build`. Xcode asks you to trust the plugin the first time. Build plugins can't change files, so to fix what it reports, run:

```sh
scripts/format.sh
```

## Tests

```sh
swift test
```

The suite uses Swift Testing. Most tests use in-memory fakes and never touch real disks. They also check where work runs: that nothing blocking ever runs on the main thread or Swift's shared thread pool, and that the app keeps working while drives, image files or the password dialog are slow. A read-only suite queries the real Disk Arbitration service without changing anything. The **System** tests create small RAM disks with `hdiutil`. They check the real Disk Arbitration, IOKit and `authopen` code paths, and confirm the startup disk is always protected. To skip them:

```sh
INSCRIBE_SKIP_SYSTEM_TESTS=1 swift test
```

The UI test drives the Debug app through a whole write, as a person would: the Open panel, the drive menu, the erase confirmation and the write sheet. The drive is a file attached as a disk, which the app sees as a USB stick and as the only drive; afterwards the script checks the file byte for byte. It takes over the screen for about 30 seconds:

```sh
scripts/ui-test.sh
```

CI runs all of these before every release.

## Project layout

| Path | Contents |
| --- | --- |
| `Sources/InscribeCore` | Disk discovery and policy, image inspection, checksums, `authopen` access, the writer, the write coordinator, the window's model, and what the menu bar Live Activity shows. It has no UI code. |
| `Sources/InscribeActivity` | The Live Activity's data, shared by the app and its extension. |
| `Sources/InscribeUI` | The SwiftUI window and its previews. |
| `Sources/CFDPass` | A few lines of C to receive the file descriptor `authopen` sends over a socket. |
| `Tests/InscribeCoreTests` | The test suite. |
| `UITests` | The UI test, run by `scripts/ui-test.sh`. |
| `Plugins/SwiftFormatLint` | The build plugin that lints formatting. |
| `Inscribe.xcodeproj` | The macOS app target. |
| `App` | The app's entry point and menu commands (`InscribeApp.swift`), its icon (`AppIcon.icon`), and the Debug-only hook for the UI test (`UITestDrive.swift`). |
| `ActivityExtension` | The widget extension that draws the Live Activity in the menu bar. |
| `scripts` | `build-app.sh`, `make-dmg.sh`, `format.sh`, `ui-test.sh`, and `make-icon.py`, which generates `App/AppIcon.icon`. |
| `release-notes` | What's new in each version, which opens its GitHub release. |
| `docs` | The landing page (`index.html`), the icon and the screenshots. |

## How writing works

1. Recheck the drive and the startup disk, and reopen the image, confirming it hasn't changed since you chose it.
2. If you entered a checksum, hash the image again and stop if it doesn't match. (It was already checked when you entered it; this catches a file changed since.)
3. Block remounting, then unmount every volume on the drive.
4. Run `/usr/libexec/authopen -stdoutpipe -extauth -o 2 /dev/rdiskN` (2 is `O_RDWR`). Inscribe first gets authorization itself, so the password prompt names Inscribe and the drive.
5. Check the returned descriptor: a raw disk whose device number and size match the confirmed drive.
6. Write in block-aligned chunks, hashing as it goes, and flush.
7. Optionally read the drive back and compare hashes, then eject.

### Threads

Almost everything above blocks: `diskutil`, I/O Registry walks, reading files, the password dialog and minutes of writing. Swift's shared thread pool has one thread per core and expects nothing to block it, so none of this runs there or on the main thread. Each kind of work belongs to an actor with its own serial dispatch queue (`DriveScanner`, `ImageLoader`, `ImageHasher` and `WriteCoordinator`). The window's model awaits them on the main actor:

- **Drive changes:** Disk Arbitration events feed an `AsyncStream` that keeps only the newest request, so a burst of events triggers one scan, not one each.
- **Progress:** updates from writing, and from checking a checksum, reach the window through streams that also keep only the newest.
- **Stopping:** Stop and Quit cancel the write's task, and the write loop checks for cancellation between chunks. Quitting waits until the drive is closed.

## License

[MIT](LICENSE)
