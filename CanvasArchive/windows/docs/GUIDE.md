# CanvasArchive — user guide

CanvasArchive saves your Canvas courses to a folder on your computer so you keep
them after the semester ends, and can read them with no internet.

You do **not** need to know Python. You need three things: the CanvasArchive
program, a Canvas access token, and a folder with a few GB of space.

---

## 1. First run (about 5 minutes)

### Make an access token in Canvas
1. Sign in to your Canvas site in a browser.
2. Click your picture (top left) → **Account** → **Settings**.
3. Scroll to **Approved Integrations** → **+ New Access Token**.
4. Purpose: `CanvasArchive`. Leave the expiry empty (or pick a long date).
5. Click **Generate Token** and **copy the token now** — Canvas never shows it again.

Treat the token like a password. Anyone with it can read your courses.
If you ever lose track of it, delete it on the same page and make a new one.

### Open CanvasArchive
Double-click **CanvasArchive** (Windows may say "Windows protected your PC" for an
unsigned download — choose *More info → Run anyway*). Your browser opens a page
at `http://127.0.0.1:8765`. That page only works on your own computer.

1. Paste your Canvas address (for example `https://lms.griffith.edu.au`) and the token.
2. Press **Save**. The token goes into Windows Credential Manager (macOS Keychain /
   Linux Secret Service) — it is never written to a file and the page cannot show it again.
3. Press **Sync all courses**.

The first sync can take a while (a whole degree is gigabytes). You can close the
browser tab; the program keeps working while its window stays open.

### Look at the result
Press **Open archive**, or open `index.html` inside your archive folder. It works
by double-clicking — no server and no internet. Copy the folder to a USB stick or
cloud drive and it still works.

---

## 2. What you get

| In the archive | Where |
|---|---|
| Course pages, syllabus, assignments, announcements, discussions (with replies) | each course folder |
| Every file in Canvas's file browser, in the same folders | `files/` |
| Images and videos that were inside pages | `assets/`, `media/` |
| Your submissions: every attempt, feedback, marked-up files, audio/video feedback, rubric | `submissions/` and on each assignment page |
| Quizzes: your attempts, answers and scores (questions when Canvas shows them) | `quizzes/` |
| Your grade as Canvas reports it, plus a points-based estimate | course → **Grades** |
| Teaching team, sections, calendar events, groups and their files | course pages |
| Inbox messages, personal files, calendar (`calendar.ics`) | top of the archive |
| Earlier versions of pages | at the bottom of each page |
| Search across everything | **Search** on the archive's front page (works offline from a folder or USB stick), the search box in the app, or `canvasarchive search` |
| What changed / what failed | **Sync report** on the front page |

**Not saved:** quizzes in *New Quizzes*, and anything hosted on other websites
(Gradescope, Echo360, Panopto, Microsoft Stream, H5P…). You get a card with a
link instead. Your classmates' work is never saved.

---

## 3. Keeping it up to date

Press **Sync all courses** again any time. Only what changed is downloaded.
Open **Sync report** to see what's new and anything that failed.

Nothing is ever deleted: if your school removes something from Canvas, your copy
stays and is simply no longer updated.

### Leave some courses out
In the app press **Choose courses…** and untick anything you don't want archived.
"Sync all courses" (and the daily sync) then skips them. You can still sync one
course by pressing its own **Sync this course** button.

### Automatic daily sync
```
canvasarchive schedule install --at 07:30
canvasarchive schedule remove
```
Windows uses Task Scheduler, macOS uses a launchd agent, Linux a systemd timer.

---

## 4. Command line (optional)

| Command | Does |
|---|---|
| `canvasarchive` | open the web page |
| `canvasarchive login` | save the Canvas address and token |
| `canvasarchive doctor` | check your setup; says what's wrong and how to fix it |
| `canvasarchive sync --dry-run` | show what would be downloaded |
| `canvasarchive schedule install` | sync automatically every day |
| `canvasarchive sync` | download / update everything |
| `canvasarchive report` | what changed and what failed last time |
| `canvasarchive verify --deep --repair` | find damaged/missing files and re-fetch them |
| `canvasarchive search essay` | full-text search |
| `canvasarchive export` | rebuild the website pages without re-downloading |
| `canvasarchive logout` | forget the saved token |

---

## 5. Troubleshooting

**First, run `canvasarchive doctor`.** It checks each of the following.

| Symptom | Likely cause | Fix |
|---|---|---|
| "Canvas rejected the token" / 401 | Token expired, was deleted, or typed wrongly | Make a new token, run `canvasarchive login` |
| "does not look like a Canvas site" | Wrong address | Use the address you sign in to, starting `https://` |
| "Could not reach Canvas" | Offline, or school VPN needed | Connect / start the VPN and retry |
| Some files under "Needs attention" | Locked or hidden by your instructor, or a network blip | Re-run sync; locked files will keep failing and that is normal |
| Equations look like `\( x^2 \)` | Maths files missing from the install | Use a full release build |
| YouTube videos are only links | Off by default | Enable it in settings; install **yt-dlp** and put it on PATH |
| Slow first sync | Large courses; Canvas rate-limits requests | Let it run; later syncs are fast |
| "Another CanvasArchive sync is already running" | A scheduled or earlier sync is still going | Wait for it, or close the other window |
| "…needs downloading but only … is free" | The drive is nearly full | Free space or pick another archive folder |
| Certificate / TLS errors on a campus network | A proxy re-signs HTTPS | CanvasArchive uses your computer's own certificate store; make sure your IT root certificate is installed there |
| Windows: "path too long" | Windows' 260-character limit | CanvasArchive prefixes paths to avoid it; also enable *LongPathsEnabled* in Windows |
| Linux: no credential store | Headless box without a keyring | `export CANVAS_BASE_URL=…` and `CANVAS_TOKEN=…` before running |
| An empty "Quiz" or missing questions | Canvas hides quiz questions from students | Nothing to do; attempts and scores are still saved |

If a file looks damaged or you deleted something by accident:
`canvasarchive verify --deep --repair` then `canvasarchive sync`.

---

## 6. Privacy and safety

- Everything runs on your computer. There is no account, server or telemetry.
- The only network traffic is between this program and your Canvas site (and the
  file hosts Canvas points to, such as its own storage).
- Your token is sent only to your Canvas site — never to the storage/CDN hosts
  Canvas redirects downloads to.
- The web page listens on `127.0.0.1` only (not your network) and rejects other
  sites' requests. Saved web pages from Canvas are shown in a sandbox.
- The archive contains your own coursework and any instructor material you can
  see. Check your institution's rules before sharing it.
- Use this only for your own courses and in line with your school's policy.
