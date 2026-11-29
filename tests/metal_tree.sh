#!/bin/sh
# A tree of modules as a host ships it to Metal: `bulg emit --dialect msl` writes each
# function once (ENTRY.metal); every file must name its entry point as the file is named,
# no name may be in two files, and the directory, as it is, must compile (fast math off)
# and link into one library for macOS and for iOS (tests/metal_compile.sh).
#
#   tests/metal_tree.sh DIR      (zig build first: it runs zig-out/bin/bulg)
#
# Exits 1 on any failure. Needs Xcode's Metal toolchain.
set -u
dir=${1:?usage: tests/metal_tree.sh DIR}
root=$(cd "$(dirname "$0")/.." && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
bad=0
(cd "$dir" && "$root/zig-out/bin/bulg" emit --dialect msl --out "$out" *.bulg) || exit 1
files=0
for f in "$out"/*.metal; do
  [ -e "$f" ] || { echo "metal tree: bulg emit wrote nothing"; exit 1; }
  files=$((files + 1))
  name=$(basename "$f" .metal)
  n=$(grep -cE "^\[\[(vertex|fragment)\]\] [A-Za-z_]+ $name\(" "$f")
  if [ "$n" -ne 1 ]; then
    echo "$f: its entry point is not $name"
    bad=1
  fi
done
dups=$(grep -hoE "^\[\[(vertex|fragment)\]\] [A-Za-z_]+ [A-Za-z0-9_]+\(" "$out"/*.metal | sort | uniq -d)
if [ -n "$dups" ]; then
  echo "entry points in two files: $dups"
  bad=1
fi
[ "$bad" -eq 0 ] && echo "names: $files files, each named for its entry point, none in two"
"$root/tests/metal_compile.sh" "$out" || bad=1
[ "$bad" -eq 0 ]
