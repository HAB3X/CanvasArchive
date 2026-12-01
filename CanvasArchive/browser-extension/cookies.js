// Netscape cookies.txt lines for one site's cookies, the format the
// CanvasArchive apps import (CookiesFile.swift, cookies_txt.py).
"use strict";

function cookiesTxt(cookies) {
  const lines = ["# Netscape HTTP Cookie File", "# Made by the CanvasArchive sign-in helper. Keep it private: it signs you in."];
  for (const c of cookies) {
    const domain = c.hostOnly ? c.domain.replace(/^\./, "") : (c.domain.startsWith(".") ? c.domain : "." + c.domain);
    const fields = [
      (c.httpOnly ? "#HttpOnly_" : "") + domain,
      c.hostOnly ? "FALSE" : "TRUE",
      c.path || "/",
      c.secure ? "TRUE" : "FALSE",
      String(c.session || !c.expirationDate ? 0 : Math.floor(c.expirationDate)),
      c.name,
      c.value,
    ];
    lines.push(fields.join("\t"));
  }
  return lines.join("\n") + "\n";
}

function hasCanvasSession(cookies) {
  return cookies.some(c => c.name === "canvas_session" && c.value);
}

if (typeof module !== "undefined") module.exports = { cookiesTxt, hasCanvasSession };
