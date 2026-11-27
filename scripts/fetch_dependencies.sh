#!/bin/bash
# Downloads what Seal builds with but doesn't keep in git, and checks each file's SHA-256:
#   - Python 3.14 for iOS, from BeeWare's Python-Apple-support
#   - yt-dlp (its zipapp), from yt-dlp's GitHub releases
# Run once before the first build. Files that are already there and correct are kept.
set -euo pipefail
cd "$(dirname "$0")/.."

PY_URL="https://github.com/beeware/Python-Apple-support/releases/download/3.14-b14/Python-3.14-iOS-support.b14.tar.gz"
PY_SHA="703ff822529f46edcbcd8b88096b2544f6990f3109ad38b4b4b61bb489a7c1ee"
YTDLP_URL="https://github.com/yt-dlp/yt-dlp/releases/download/2026.11.23/yt-dlp"
YTDLP_SHA="e8665ed64d6b9172773e812f891fb707a0cb1ee8d9ef4fc1acb00cabee4c5256"

mkdir -p vendor/downloads vendor/python-ios

fetch() {  # url sha256 output
  local url="$1" sha="$2" out="$3"
  if [ -f "$out" ] && [ "$(shasum -a 256 "$out" | cut -d' ' -f1)" = "$sha" ]; then
    echo "ok   $out"
    return
  fi
  echo "get  $url"
  curl -fL --retry 3 -o "$out.part" "$url"
  local got
  got="$(shasum -a 256 "$out.part" | cut -d' ' -f1)"
  if [ "$got" != "$sha" ]; then
    rm -f "$out.part"
    echo "SHA-256 mismatch for $out (got $got)" >&2
    exit 1
  fi
  mv "$out.part" "$out"
}

fetch "$PY_URL" "$PY_SHA" vendor/downloads/Python-3.14-iOS-support.b14.tar.gz
fetch "$YTDLP_URL" "$YTDLP_SHA" vendor/downloads/yt-dlp

if [ ! -d vendor/python-ios/Python.xcframework ]; then
  echo "unpack Python.xcframework"
  tar -xzf vendor/downloads/Python-3.14-iOS-support.b14.tar.gz -C vendor/python-ios
fi
echo "Done. Next: xcodegen generate, then open Seal.xcodeproj."
