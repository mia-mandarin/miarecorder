#!/bin/bash
# Prints MIA_VERSION=x.y.z: the numbers in VERSION, then one more than the highest z released so far.
set -euo pipefail
cd "$(dirname "$0")/.."
base="$(tr -d '[:space:]' < VERSION)"
tags="${MIA_TAGS-$(git ls-remote --tags --refs origin "v$base.*")}"
last="$(printf '%s\n' "$tags" | sed -nE "s#^.*refs/tags/v${base//./\\.}\.([0-9]+)\$#\1#p" | sort -n | tail -1)"
echo "MIA_VERSION=$base.$(( ${last:--1} + 1 ))"
