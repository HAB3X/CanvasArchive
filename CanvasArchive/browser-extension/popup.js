"use strict";
const msg = text => { document.getElementById("msg").textContent = text; };

document.getElementById("save").addEventListener("click", async () => {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  let origin;
  try { origin = new URL(tab && tab.url).origin; } catch { origin = ""; }
  if (!origin.startsWith("https://")) { msg("Open your Canvas site in this tab first."); return; }
  // Only this one site's cookies: the browser asks you to allow it.
  const allowed = await chrome.permissions.request({ origins: [origin + "/*"] });
  if (!allowed) { msg("Not allowed, so nothing was saved."); return; }
  const cookies = await chrome.cookies.getAll({ url: origin });
  if (!hasCanvasSession(cookies)) { msg("You don't look signed in to Canvas here. Sign in, then try again."); return; }
  const blob = new Blob([cookiesTxt(cookies)], { type: "text/plain" });
  const url = URL.createObjectURL(blob);
  try {
    await chrome.downloads.download({ url, filename: "canvas-sign-in.txt", saveAs: true });
    msg("Saved. In CanvasArchive choose “Other ways to sign in”, then this file. Delete it afterwards.");
  } catch (e) {
    msg("Couldn't save the file: " + e.message);
  } finally {
    setTimeout(() => URL.revokeObjectURL(url), 60000);
  }
});
