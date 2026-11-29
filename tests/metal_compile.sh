#!/bin/sh
# Every *.metal file under DIR compiled by Apple's Metal compiler, for macOS and for iOS,
# with fast math off (as a Metal host must compile BULG's texts: see docs/targets.md),
# then linked into one library per platform: every entry point's name is unique, and a
# stage programs share is one text (each distinct text is linked once). The names each
# compiled text defines for the linker are exactly its entry points: in one library, a
# name two texts define is kept once (an inline function from each, without an error) and
# an entry point would call the other text's; an entry point it does not define (one of
# internal linkage) is not in the library at all.
#
#   tests/metal_compile.sh DIR
#
# Prints each failure with the compiler's message, then the count and the time taken.
# Exits 1 if any file fails. Needs Xcode's Metal toolchain (`xcrun metal -v`; since
# Xcode 26 it is a separate component: `xcodebuild -downloadComponent MetalToolchain`).
set -u
dir=${1:?usage: tests/metal_compile.sh DIR}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
n=0
bad=0
start=$(date +%s)
for f in $(find "$dir" -name '*.metal' | sort); do
  n=$((n + 1))
  for sdk in macosx iphoneos; do
    air="$tmp/$sdk-$(shasum "$f" | cut -c1-16).air"
    if ! xcrun -sdk "$sdk" metal -fno-fast-math -c "$f" -o "$air" 2> "$tmp/log"; then
      bad=$((bad + 1))
      echo "$f ($sdk):"
      sed 's/^/  /' "$tmp/log" | head -20
    else
      if [ -s "$tmp/log" ]; then
        echo "$f ($sdk) warns:"
        sed 's/^/  /' "$tmp/log" | head -10
      fi
      # the names it defines for the linker: its entry points, and only those
      grep -oE "^\[\[(vertex|fragment)\]\] [A-Za-z_]+ [A-Za-z0-9_]+\(" "$f" | sed -E 's/.* ([A-Za-z0-9_]+)\($/\1/' | sort > "$tmp/entries"
      if ! xcrun metal-nm --defined-only --extern-only --just-symbol-name "$air" > "$tmp/nm" 2> "$tmp/log"; then
        bad=$((bad + 1))
        echo "$f ($sdk): metal-nm failed:"
        sed 's/^/  /' "$tmp/log" | head -5
      else
        # (a text that defines nothing for the linker: "FILE: no symbols")
        grep -v ': no symbols$' "$tmp/nm" | sort > "$tmp/syms"
        extra=$(comm -23 "$tmp/syms" "$tmp/entries")
        missing=$(comm -13 "$tmp/syms" "$tmp/entries")
        if [ -n "$extra" ] || [ -n "$missing" ]; then
          bad=$((bad + 1))
          [ -n "$extra" ] && echo "$f ($sdk): defines for the linker names that are not its entry points:" && echo "$extra" | sed 's/^/  /' | head -10
          [ -n "$missing" ] && echo "$f ($sdk): does not define its entry points for the linker (internal linkage):" && echo "$missing" | sed 's/^/  /'
        fi
      fi
    fi
  done
done
echo "metal: $((2 * n - bad)) of $((2 * n)) compiled ($n files, macOS and iOS) in $(($(date +%s) - start)) s"
# one library each: a name defined twice with two texts fails here ("multiple symbols")
for sdk in macosx iphoneos; do
  if ! xcrun -sdk "$sdk" metallib "$tmp"/$sdk-*.air -o "$tmp/$sdk.metallib" 2> "$tmp/log"; then
    bad=$((bad + 1))
    echo "metallib ($sdk):"
    sed 's/^/  /' "$tmp/log" | head -20
  else
    echo "metallib ($sdk): $(ls "$tmp"/$sdk-*.air | wc -l | tr -d ' ') distinct texts linked into one library"
  fi
done
[ "$bad" -eq 0 ]
