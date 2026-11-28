#!/usr/bin/env bash
# Materialise the Julia runtime sources the wasm runtime is built from, in work/<release>:
#   julia-src/       stock sources of the release with patches/julia-<minor>.patch applied
#   julia-src.orig/  the same sources unpatched (only used by update-patch.sh)
#
# The version must equal the Julia that serializes the images (the system image is a
# memory dump of runtime structs; layouts are only guaranteed within one version).
# Source: a local clone if JULIA_GIT is set, otherwise the release tarball from GitHub.
set -euo pipefail
WHISK_NO_TOOLCHAIN=1 source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
PATCH="$SUBSTRATE/patches/julia-${RELEASE%.*}.patch"
rm -rf "$WORK/julia-src" "$WORK/julia-src.orig"
mkdir -p "$WORK/julia-src.orig"
if [ -n "${JULIA_GIT:-}" ]; then
  git -C "$JULIA_GIT" archive "v$RELEASE" src VERSION | tar -x -C "$WORK/julia-src.orig"
else
  curl -fsSL "https://github.com/JuliaLang/julia/archive/refs/tags/v$RELEASE.tar.gz" \
    | tar -xz -C "$WORK/julia-src.orig" --strip-components=1 "julia-$RELEASE/src" "julia-$RELEASE/VERSION"
fi
cp -r "$WORK/julia-src.orig" "$WORK/julia-src"
patch -s -d "$WORK/julia-src" -p1 < "$PATCH"
echo "$WORK/julia-src: Julia $RELEASE + ${PATCH#$SUBSTRATE/}"
