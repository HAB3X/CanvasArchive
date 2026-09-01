# Vendored offline assets

Everything in this directory is copied verbatim into each archive at
`<archive-root>/vendor/` by `ArchiveLayout.installVendorAssets(from:)`, and is the
**only** way localized HTML renders math / gets viewer chrome with zero network
access. Nothing here may reference a CDN.

## Required payload

| Path | Source | Pin | Notes |
|---|---|---|---|
| `katex/katex.min.css` | https://github.com/KaTeX/KaTeX/releases | `v0.16.11` | |
| `katex/katex.min.js` | same release (`katex.min.js`) | `v0.16.11` | |
| `katex/contrib/auto-render.min.js` | same release | `v0.16.11` | delimiters: `\( \)`, `\[ \]`, `$$ $$` |
| `katex/fonts/*.woff2` | same release `fonts/` dir | `v0.16.11` | KaTeX CSS resolves fonts relative to the CSS file — keep the `fonts/` subdir intact |
| `mathjax/tex-mml-chtml.js` | https://github.com/mathjax/MathJax `es5/` | `v3.2.2` | fallback renderer for `\ce{}`, `mhchem`, macros KaTeX rejects |
| `mathjax/output/chtml/fonts/woff-v2/*` | same | `v3.2.2` | |
| `viewer.css` | in-repo (`Resources/vendor/viewer.css`) | — | readable margins, `prefers-color-scheme`, print styles |
| `viewer.js` | in-repo | — | intercepts remote-origin clicks, lazy-loads `<iframe>` fallbacks |
| `.vendor-version` | generated | — | single line `katex=0.16.11 mathjax=3.2.2 viewer=1`; install is skipped when it matches |

## Refresh procedure

```bash
cd CanvasArchive/Sources/CanvasArchiveCore/Resources/vendor
./fetch-vendor.sh           # downloads the pinned releases, verifies sha256, lays out the tree
```

`fetch-vendor.sh` is the ONLY place a network fetch is allowed, and it runs at
development time, never in the shipping app. Commit the resulting binaries so CI
and offline builds work.

## Why both KaTeX and MathJax

KaTeX renders synchronously and is ~10× faster, which matters for a `WKWebView`
that may load a syllabus with hundreds of equations. `MathAssetInjector` wires
KaTeX auto-render first; `viewer.js` falls back to MathJax for any node KaTeX
throws on (chemistry, `\label`/`\ref`, unusual macros).
