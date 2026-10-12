/* Offline search for the archive site: no server, works from file://.
   Data comes from assets/search-data.js (window.CANVAS_ARCHIVE_SEARCH). */
(function (root) {
  "use strict";

  function tokens(q) {
    return (q.toLowerCase().match(/[\p{L}\p{N}_'-]+/gu) || []).filter(Boolean);
  }

  function snippet(text, terms) {
    var low = text.toLowerCase(), at = -1;
    for (var i = 0; i < terms.length && at < 0; i++) at = low.indexOf(terms[i]);
    if (at < 0) return text.slice(0, 160);
    var start = Math.max(0, at - 60);
    return (start ? "…" : "") + text.slice(start, at + 140) + (at + 140 < text.length ? "…" : "");
  }

  /* docs: [{t:title, k:kind, c:course, p:path, b:body}] -> ranked hits */
  function search(docs, query, limit) {
    var terms = tokens(query);
    if (!terms.length) return [];
    var hits = [];
    for (var i = 0; i < docs.length; i++) {
      var d = docs[i], title = (d.t || "").toLowerCase(), body = (d.b || "").toLowerCase();
      var score = 0, ok = true;
      for (var j = 0; j < terms.length; j++) {
        var t = terms[j], inTitle = title.indexOf(t) >= 0, n = 0, from = 0, k;
        while ((k = body.indexOf(t, from)) >= 0 && n < 20) { n++; from = k + t.length; }
        if (!inTitle && n === 0) { ok = false; break; }
        score += (inTitle ? 10 : 0) + n;
      }
      if (ok) hits.push({ doc: d, score: score });
    }
    hits.sort(function (a, b) { return b.score - a.score; });
    return hits.slice(0, limit || 30).map(function (h) {
      return { title: h.doc.t, kind: h.doc.k, course: h.doc.c, path: h.doc.p,
               snippet: snippet(h.doc.b || "", terms), score: h.score };
    });
  }

  root.canvasArchiveSearch = { search: search, tokens: tokens };
  if (typeof module !== "undefined" && module.exports) module.exports = root.canvasArchiveSearch;

  /* page wiring */
  if (typeof document !== "undefined" && document.getElementById("q")) {
    var input = document.getElementById("q"), out = document.getElementById("hits");
    var data = root.CANVAS_ARCHIVE_SEARCH || [];
    document.getElementById("count").textContent = data.length + " documents indexed";
    function esc(s) {
      return String(s).replace(/[&<>"']/g, function (c) {
        return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
      });
    }
    function run() {
      var hits = search(data, input.value, 40);
      out.innerHTML = input.value.trim() && !hits.length ? '<li class="muted">No results.</li>' :
        hits.map(function (h) {
          return '<li><a href="' + encodeURI(h.path).replace(/#/g, "%23").replace(/\?/g, "%3F") + '">' +
            esc(h.title) + '</a> <span class="chip">' + esc(h.kind) + '</span> <span class="muted small">' +
            esc(h.course || "") + '</span><span class="row-sub muted">' + esc(h.snippet) + "</span></li>";
        }).join("");
    }
    input.addEventListener("input", run);
    input.focus();
  }
})(typeof window !== "undefined" ? window : globalThis);
