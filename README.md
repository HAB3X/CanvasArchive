# CanvasArchive

CanvasArchive keeps your own copy of your Canvas courses on your computer:
pages, files, lecture videos, assignments, marks, discussions and
announcements. Once it has downloaded them, you can open everything without
the internet, even after your school closes your Canvas access.

It runs on Windows, Linux and Mac (Intel and Apple Silicon).

## Download

Go to the [Releases page](../../releases/latest) and download the file for
your computer:

| Your computer | Download |
|---|---|
| Windows 10 or 11 | `CanvasArchive-<version>-windows-setup.exe` |
| Linux (64-bit PC) | `CanvasArchive-<version>-linux-x86_64.AppImage` |
| Mac with Apple Silicon (M1, M2, M3, M4…) | `CanvasArchive-<version>-mac-apple-silicon.dmg` |
| Mac with an Intel processor | `CanvasArchive-<version>-mac-intel.dmg` |

Not sure which Mac you have? Click the Apple menu → **About This Mac**. If it
lists a **Chip** starting with "Apple", get the Apple Silicon download. If it
lists a **Processor** with "Intel", get the Intel one. The Mac app needs macOS 15
Sequoia or later.

## Install

### Windows

1. Open the downloaded `windows-setup` file.
2. Windows may say **"Windows protected your PC"**. This appears because the
   app isn't from a paid-for publisher. Click **More info**, then **Run anyway**.
3. Click through the installer. It adds CanvasArchive to the Start menu and
   your desktop, then opens it.

### Mac

1. Open the downloaded `.dmg` file.
2. Drag **CanvasArchive** onto the **Applications** folder.
3. Open CanvasArchive from your Applications folder. The first time, your Mac
   says Apple couldn't check it, because the app isn't registered with Apple.
   Click **Done**.
4. Open **System Settings → Privacy & Security**, scroll down, and click
   **Open Anyway** next to the CanvasArchive message. Enter your password,
   then click **Open**.

You only need to do steps 3 and 4 once.

### Linux

1. Right-click the downloaded `.AppImage` file and choose **Properties**.
2. Turn on **Allow executing file as program** (on some systems it's called
   **Executable as Program**).
3. Double-click the file.

If nothing happens, your system may need the FUSE package that AppImages use:
on Ubuntu or Debian, install `libfuse2` (or `libfuse2t64` on Ubuntu 24.04).

## Set it up

The first time you open CanvasArchive, it walks you through four steps:

1. **Your Canvas.** Type the address you use for Canvas, for example
   `lms.griffith.edu.au`.
2. **Sign in.** A window shows your school's normal Canvas sign-in page. Sign
   in the way you always do. When Canvas opens, the window closes by itself.
3. **Where to save.** CanvasArchive suggests a folder in your Documents. You
   can pick another one, such as an external drive.
4. **Your courses.** Untick anything you don't want, then start the download.

On a Mac, step 4 happens in the download window that opens after you sign in,
where you can also choose the video quality.

The first download can take an hour or more if your courses have lots of
video. You can keep using your computer, and you can stop and carry on later.

## Keeping it up to date

Open CanvasArchive and click **Sync** to fetch anything new. Canvas signs you
out after a while. When that happens, CanvasArchive asks you to **Sign in
again**, which opens the same sign-in window.

## Your sign-in stays on your computer

CanvasArchive never sees your password: you type it into your school's own
sign-in page. What it keeps afterwards is the sign-in "session" Canvas gives
your browser, stored in your computer's password store (Keychain on a Mac,
Credential Manager on Windows, the system keyring on Linux). It only talks to
your school's Canvas and the video service Canvas uses.

## Help

Each app has a **Help** page. If something goes wrong on Windows or Linux, the
app keeps a log you can send along with your question:

- Windows: `%APPDATA%\CanvasArchive\canvasarchive.log`
- Linux: `~/.config/CanvasArchive/canvasarchive.log`

## For developers

- Mac app (Swift, SwiftUI): [CanvasArchive/README.md](CanvasArchive/README.md)
  and the status notes in [CanvasArchive/HANDOFF.md](CanvasArchive/HANDOFF.md).
- Windows and Linux app (Python, shared design with the Mac app):
  [CanvasArchive/windows/README.md](CanvasArchive/windows/README.md).
- Builds and releases run in GitHub Actions
  ([.github/workflows/canvasarchive.yml](.github/workflows/canvasarchive.yml)).
  Pushing a `v*` tag builds every download and makes a **draft** release; it
  goes public only when someone clicks Publish.
