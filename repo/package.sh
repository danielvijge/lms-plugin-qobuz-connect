#!/bin/sh
# Build from tracked plugin files, never from the working directory. Fixed
# timestamps and an uncompressed ZIP keep the SHA stable for identical files.
set -eu
tree=${2:-HEAD}
tree=$(git rev-parse --verify "$tree^{tree}")
TZ=UTC git archive -0 --format=zip --mtime='2000-01-01T00:00:00Z' \
  --output="${1:?usage: sh repo/package.sh OUTPUT.zip [TREE]}" "${tree}" -- \
  ':(top,glob)*.pm' ':(top,glob)HTML/**/*.html' install.xml strings.txt README.md
