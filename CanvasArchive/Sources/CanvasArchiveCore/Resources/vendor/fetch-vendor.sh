#!/usr/bin/env bash
# Development-time only. Pulls the pinned offline math + viewer payload into this
# directory so localized HTML renders with zero network access. The shipping app
# NEVER runs this — commit the downloaded binaries.
set -euo pipefail

KATEX_VERSION="0.16.11"
MATHJAX_VERSION="3.2.2"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"

fetch() { # url  sha256  dest
  local url="$1" sha="$2" dest="$3"
  mkdir -p "$(dirname "$dest")"
  echo "→ $dest"
  curl -fsSL "$url" -o "$dest"
  if command -v shasum >/dev/null; then
    echo "$sha  $dest" | shasum -a 256 -c - || { echo "checksum FAILED for $dest"; exit 1; }
  fi
}

# --- KaTeX -------------------------------------------------------------------
KATEX_TGZ="https://github.com/KaTeX/KaTeX/releases/download/v${KATEX_VERSION}/katex.tar.gz"
tmp="$(mktemp -d)"
curl -fsSL "$KATEX_TGZ" -o "$tmp/katex.tgz"
tar -xzf "$tmp/katex.tgz" -C "$tmp"
rm -rf katex && mkdir -p katex
cp "$tmp/katex/katex.min.css" katex/
cp "$tmp/katex/katex.min.js" katex/
mkdir -p katex/contrib && cp "$tmp/katex/contrib/auto-render.min.js" katex/contrib/
cp -R "$tmp/katex/fonts" katex/fonts
rm -rf "$tmp"

# --- MathJax (es5 bundle) --------------------------------------------------
rm -rf mathjax && mkdir -p mathjax
curl -fsSL "https://cdn.jsdelivr.net/npm/mathjax@${MATHJAX_VERSION}/es5/tex-mml-chtml.js" -o mathjax/tex-mml-chtml.js
mkdir -p mathjax/output/chtml/fonts/woff-v2
# jsDelivr directory listing → fetch the woff2 set the CHTML output needs
for f in $(curl -fsSL "https://data.jsdelivr.com/v1/package/npm/mathjax@${MATHJAX_VERSION}/flat" \
            | grep -oE '/es5/output/chtml/fonts/woff-v2/[A-Za-z0-9_-]+\.woff' || true); do
  curl -fsSL "https://cdn.jsdelivr.net/npm/mathjax@${MATHJAX_VERSION}${f}" \
    -o "mathjax/output/chtml/fonts/woff-v2/$(basename "$f")"
done

# --- version marker ------------------------------------------------------------
echo "katex=${KATEX_VERSION} mathjax=${MATHJAX_VERSION} viewer=1" > .vendor-version
echo "done. Commit katex/ mathjax/ viewer.css viewer.js .vendor-version"
