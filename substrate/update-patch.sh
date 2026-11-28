#!/usr/bin/env bash
# Regenerate patches/julia-<minor>.patch from the edits made in work/<release>/julia-src
# (relative to the pristine julia-src.orig next to it). Edit Julia's runtime files
# there, then run this.
set -euo pipefail
WHISK_NO_TOOLCHAIN=1 source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
PATCH="$SUBSTRATE/patches/julia-${RELEASE%.*}.patch"
cd "$WORK"
# diff exits 1 when files differ; that is the expected case
(diff -ruN julia-src.orig julia-src || true) \
  | sed -E 's#^(---|\+\+\+) julia-src(\.orig)?/#\1 a/#; s#^(\+\+\+ )a/#\1b/#; s#\t[0-9]{4}-.*$##' \
  > "$PATCH"
echo "${PATCH#$SUBSTRATE/}: $(grep -c '^+++ ' "$PATCH") file(s), $(grep -c '^@@' "$PATCH") hunk(s)"
