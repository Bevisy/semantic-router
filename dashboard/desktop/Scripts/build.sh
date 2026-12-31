#!/bin/bash
# A previous Contents/Resources directory supplies the Go helpers, frontend and recipes.
set -euo pipefail

if (( $# > 1 )) || [[ $# == 1 && ! -d "$1" ]]; then
  echo "Usage: $0 [directory containing router, dashboard, dist/ and builtin-recipes.json]" >&2
  exit 2
fi

desktop=$(cd "$(dirname "$0")/.." && pwd -P)
root=$(cd "$desktop/../.." && pwd -P)
build="$desktop/build"
name="vSR Desktop"
app="$build/$name.app"
identifier=$(plutil -extract CFBundleIdentifier raw "$desktop/Info.plist")

mkdir -p "$build"
stage=$(mktemp -d "$build/.package.XXXXXX")
cleanup() {
  if [[ -d "$stage/previous.app" && ! -e "$app" ]]; then
    mv "$stage/previous.app" "$app"
  fi
  rm -rf "$stage"
}
trap cleanup EXIT

bundle="$stage/$name.app"
contents="$bundle/Contents"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$resources"
cp -X "$desktop/Info.plist" "$contents/"

if (( $# )); then
  input=$(cd "$1" && pwd -P)
  cp -X "$input/router" "$input/dashboard" "$input/builtin-recipes.json" "$resources/"
  dist="$input/dist"
else
  (
    cd "$root/src/vllm-sr"
    if [[ ! -x .venv/bin/python ]]; then
      uv sync --frozen --no-install-project
    fi
    .venv/bin/python -B -m cli.builtin_recipes_json list > "$resources/builtin-recipes.json"
  )

  (
    # The Go helpers use cgo, including SQLite in the Dashboard backend.
    export GOOS=darwin GOARCH=arm64 CGO_ENABLED=1 MACOSX_DEPLOYMENT_TARGET=14.0
    export CGO_CFLAGS='-O2 -g -mmacosx-version-min=14.0' CGO_CXXFLAGS='-O2 -g -mmacosx-version-min=14.0'
    cd "$root/src/semantic-router"
    GOMAXPROCS=3 GOMEMLIMIT=2200MiB go build -mod=readonly -p 3 -trimpath -ldflags='-s -w' \
      -o "$resources/router" ./cmd

    cd "$root/dashboard/backend"
    GOMAXPROCS=2 go build -mod=readonly -p 2 -trimpath -ldflags='-s -w' \
      -o "$resources/dashboard" .
  )
  make -C "$root/dashboard/wasm" build
  (
    cd "$root/dashboard/frontend"
    npm ci --no-audit --no-fund
    npm run build
  )
  dist="$root/dashboard/frontend/dist"
fi

cp -RX "$dist" "$resources/dist"
for asset in dist/index.html dist/signal-compiler.wasm dist/wasm_exec.js builtin-recipes.json; do
  if [[ ! -f "$resources/$asset" || ! -s "$resources/$asset" ]]; then
    echo "Missing or empty $asset. Run Scripts/build.sh without arguments to rebuild from source." >&2
    exit 1
  fi
done
cp -X "$root/website/static/model-catalog/catalog.json" "$resources/model-catalog.json"
xcrun swift -swift-version 5 "$desktop/Scripts/Icon.swift" \
  "$root/dashboard/frontend/public/favicon.svg" "$stage/AppIcon.iconset"
iconutil -c icns "$stage/AppIcon.iconset" -o "$resources/AppIcon.icns"
xcrun swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos14.0 \
  -O -module-name VSRDesktop "$desktop"/Sources/*.swift -o "$contents/MacOS/$name"

for helper in router dashboard; do
  binary="$resources/$helper"
  xcrun lipo -verify_arch arm64 "$binary"
  chmod 755 "$binary"
  codesign --force --sign - --identifier "$identifier.$helper" "$binary"
  codesign --verify --strict "$binary"
done
codesign --force --sign - "$bundle"
codesign --verify --deep --strict "$bundle"

# Replace the whole bundle only after verification so stale assets cannot survive.
if [[ -e "$app" || -L "$app" ]]; then
  if [[ -L "$app" || $(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist") != "$identifier" ]]; then
    echo "Refusing to replace an unrelated path: $app" >&2
    exit 1
  fi
  mv "$app" "$stage/previous.app"
fi
mv "$bundle" "$app"
echo "$app"
