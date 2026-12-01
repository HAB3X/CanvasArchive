// node --test browser-extension/cookies.test.js
"use strict";
const test = require("node:test");
const assert = require("node:assert");
const { cookiesTxt, hasCanvasSession } = require("./cookies.js");

test("cookies become the cookies.txt lines the apps import", () => {
  const text = cookiesTxt([
    { domain: "lms.example.edu", hostOnly: true, path: "/", secure: true, httpOnly: true, session: true,
      name: "canvas_session", value: "sess-2" },
    { domain: ".example.edu", hostOnly: false, path: "/", secure: true, httpOnly: false, session: false,
      expirationDate: 1900000000.5, name: "_csrf_token", value: "csrf%2B1" },
  ]);
  const lines = text.trim().split("\n");
  assert.strictEqual(lines[0], "# Netscape HTTP Cookie File");
  assert.strictEqual(lines[2], "#HttpOnly_lms.example.edu\tFALSE\t/\tTRUE\t0\tcanvas_session\tsess-2");
  assert.strictEqual(lines[3], ".example.edu\tTRUE\t/\tTRUE\t1900000000\t_csrf_token\tcsrf%2B1");
});

test("a site without canvas_session isn't a Canvas sign-in", () => {
  assert.ok(!hasCanvasSession([{ name: "other", value: "x" }]));
  assert.ok(hasCanvasSession([{ name: "canvas_session", value: "x" }]));
});
