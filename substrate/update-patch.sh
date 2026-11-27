#!/usr/bin/env bash
# Regenerate patches/julia-wasm.patch from the edits made in julia-src/ (relative to
# the pristine julia-src.orig/). Edit Julia runtime files in julia-src/, then run this.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
mkdir -p "$HERE/patches"
cd "$HERE"
# diff exits 1 when files differ; that is the expected case
diff -ruN --label-prefix= julia-src.orig julia-src > /dev/null 2>&1 || true
(diff -ruN julia-src.orig julia-src || true) \
  | sed -E 's#^(---|\+\+\+) julia-src(\.orig)?/#\1 a/#; s#^(\+\+\+ )a/#\1b/#; s#\t[0-9]{4}-.*$##' \
  > patches/julia-wasm.patch
echo "patches/julia-wasm.patch: $(grep -c '^+++ ' patches/julia-wasm.patch) file(s), $(grep -c '^@@' patches/julia-wasm.patch) hunk(s)"
