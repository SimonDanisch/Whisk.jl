#!/usr/bin/env bash
# Materialise the Julia runtime sources the wasm runtime is built from:
#   julia-src/       stock sources of JULIA_VERSION with patches/julia-wasm.patch applied
#   julia-src.orig/  the same sources unpatched (only used by update-patch.sh)
#
# The version must equal the Julia that serializes the images (the system image is a
# memory dump of runtime structs; layouts are only guaranteed within one version).
# Source: a local clone if JULIA_GIT is set, otherwise the release tarball from GitHub.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="$(cat "$HERE/JULIA_VERSION")"
rm -rf "$HERE/julia-src" "$HERE/julia-src.orig"
mkdir -p "$HERE/julia-src.orig"
if [ -n "${JULIA_GIT:-}" ]; then
  git -C "$JULIA_GIT" archive "v$VERSION" src VERSION | tar -x -C "$HERE/julia-src.orig"
else
  curl -fsSL "https://github.com/JuliaLang/julia/archive/refs/tags/v$VERSION.tar.gz" \
    | tar -xz -C "$HERE/julia-src.orig" --strip-components=1 "julia-$VERSION/src" "julia-$VERSION/VERSION"
fi
cp -r "$HERE/julia-src.orig" "$HERE/julia-src"
patch -s -d "$HERE/julia-src" -p1 < "$HERE/patches/julia-wasm.patch"
echo "julia-src: Julia $VERSION + patches/julia-wasm.patch"
