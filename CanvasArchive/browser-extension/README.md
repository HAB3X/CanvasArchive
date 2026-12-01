# CanvasArchive sign-in helper

For schools whose sign-in page won't open inside the CanvasArchive app. It saves
the Canvas site you're on as a `cookies.txt` file, which the app signs in with.
It only reads the one site you're on, after your browser asks you to allow it,
and sends nothing anywhere.

## Install (Chrome or Edge)

1. Download `CanvasArchive-…-browser-sign-in-helper.zip` from the
   [releases page](https://github.com/HAB3X/CanvasArchive/releases) and unzip it.
2. Open `chrome://extensions` (Edge: `edge://extensions`) and turn on
   **Developer mode**.
3. Press **Load unpacked** and choose the unzipped `browser-extension` folder.

## Install (Firefox)

Open `about:debugging#/runtime/this-firefox`, press **Load Temporary Add-on**
and choose `manifest.json` in the unzipped folder. Firefox removes it again
when it closes.

## Use

1. Sign in to Canvas in your browser.
2. Click the CanvasArchive icon in the toolbar, then **Save sign-in file**, and
   allow the site when asked.
3. In CanvasArchive, open **Other ways to sign in** (Windows/Linux) or the
   Cookies sign-in in Settings (Mac), and choose the file.
4. Delete the file afterwards: like a password, it signs you in.
