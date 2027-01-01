#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
# Foliate loads zip.js only to open a file by itself; books are opened through JSZip, which the oldest supported systems can run.
# esbuild 0.25.12 is a build tool only. All parser sources and WASM are retained with the app.
esbuild=(npx --yes esbuild@0.25.12)
[ -n "${ESBUILD:-}" ] && esbuild=("$ESBUILD")
"${esbuild[@]}" "$root/ReaderEngine/engine.js" --bundle --format=iife --platform=browser --target=safari14 --loader:.wasm=binary --external:module --external:"$root/ReaderEngine/vendor/foliate/vendor/zip.js" --define:import.meta.url='"file:///ReaderAssets/libarchive.js"' --alias:construct-style-sheets-polyfill="$root/ReaderEngine/vendor/construct-style-sheets-polyfill/adoptedStyleSheets.js" --minify --outfile="$root/App/ReaderAssets/engine.min.js"
