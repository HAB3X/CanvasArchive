/* CanvasArchive offline viewer runtime.
   Copied to <archive-root>/vendor/viewer.js and loaded (deferred) by every
   localized HTML body. Zero dependencies. Runs under file:// and WKWebView.

   Responsibilities:
     1. Render math: KaTeX auto-render first, MathJax as fallback for nodes KaTeX
        rejected (chemistry, \label/\ref, exotic macros).
     2. Keep the archive offline: any click that would navigate to a remote
        origin is cancelled; the app / host intercepts and opens the system
        browser instead. Under a plain browser we just open a new tab.
     3. Lazily reveal <iframe> embeds only when scrolled into view. */

(function () {
  "use strict";

  var VENDOR = (function () {
    // viewer.js is always at <root>/vendor/viewer.js; derive the prefix the
    // current document used to reach it from its own <script> tag.
    var s = document.currentScript;
    if (s && s.src) return s.src.replace(/viewer\.js.*$/, "");
    return "vendor/";
  })();

  // --- 1. math ---------------------------------------------------------------
  function renderMath() {
    var delims = [
      { left: "$$", right: "$$", display: true },
      { left: "\\[", right: "\\]", display: true },
      { left: "\\(", right: "\\)", display: false }
    ];
    var failed = [];
    if (window.renderMathInElement) {
      try {
        window.renderMathInElement(document.body, {
          delimiters: delims,
          throwOnError: false,
          errorCallback: function (msg, err) { failed.push(err); }
        });
      } catch (e) { /* fall through to MathJax */ }
    }
    if (failed.length || !window.renderMathInElement) loadMathJax();
  }

  function loadMathJax() {
    if (window.MathJax) return;
    window.MathJax = {
      tex: { inlineMath: [["\\(", "\\)"]], displayMath: [["$$", "$$"], ["\\[", "\\]"]] },
      options: { skipHtmlTags: ["script", "noscript", "style", "textarea", "pre", "code"] }
    };
    var mj = document.createElement("script");
    mj.src = VENDOR + "mathjax/tex-mml-chtml.js";
    mj.async = true;
    document.head.appendChild(mj);
  }

  // --- 2. keep offline -----------------------------------------------------
  function isRemote(href) {
    try {
      var u = new URL(href, document.baseURI);
      return u.protocol === "http:" || u.protocol === "https:";
    } catch (e) { return false; }
  }

  document.addEventListener("click", function (ev) {
    var a = ev.target.closest && ev.target.closest("a[href]");
    if (!a) return;
    if (isRemote(a.href)) {
      ev.preventDefault();
      // WKWebView navigation delegate sees this and opens the system browser.
      // Plain browser: open a new tab explicitly.
      if (!window.webkit || !window.webkit.messageHandlers) {
        window.open(a.href, "_blank", "noopener");
      } else {
        window.location.href = a.href; // delegate cancels + hands off to NSWorkspace
      }
    }
  }, true);

  // --- 3. lazy embeds -----------------------------------------------------
  function lazyEmbeds() {
    var frames = [].slice.call(document.querySelectorAll("iframe[data-ca-lazy]"));
    if (!frames.length || !("IntersectionObserver" in window)) {
      frames.forEach(function (f) { f.src = f.getAttribute("data-ca-lazy"); });
      return;
    }
    var io = new IntersectionObserver(function (entries) {
      entries.forEach(function (e) {
        if (e.isIntersecting) {
          var f = e.target;
          f.src = f.getAttribute("data-ca-lazy");
          io.unobserve(f);
        }
      });
    }, { rootMargin: "200px" });
    frames.forEach(function (f) { io.observe(f); });
  }

  function boot() { renderMath(); lazyEmbeds(); }
  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", boot);
  } else {
    boot();
  }
})();
