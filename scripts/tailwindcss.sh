#!/bin/sh
set -eu

version=v4.3.2
host="$(uname -s):$(uname -m)"
case "$host" in
  Linux:aarch64|Linux:arm64) platform=linux-arm64 ;;
  Linux:x86_64) platform=linux-x64 ;;
  Darwin:arm64) platform=macos-arm64 ;;
  Darwin:x86_64) platform=macos-x64 ;;
  *)
    printf 'No standalone Tailwind CSS binary for %s.\n' "$host" >&2
    exit 1
    ;;
esac

binary="./build/tailwindcss-$version-$platform"
if [ ! -x "$binary" ]; then
  mkdir -p ./build
  temporary=$(mktemp "$binary.XXXXXX")
  trap 'rm -f "$temporary"' EXIT
  trap 'exit 1' HUP INT TERM
  url="https://github.com/tailwindlabs/tailwindcss/releases/download/$version/tailwindcss-$platform"
  curl -fL "$url" -o "$temporary"
  chmod 755 "$temporary"
  mv -f "$temporary" "$binary"
fi

exec "$binary" "$@"
