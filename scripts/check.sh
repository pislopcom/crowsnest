#!/bin/bash
# Compares the scanner with du on awkward files, at several thread counts and under the sanitizers.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
SRC="Tools/scan.c Sources/scanner.c"
clang -O3 $SRC -o build/check-fast & clang -g -O1 -fsanitize=thread $SRC -o build/check-tsan &
clang -g -O1 -fsanitize=address,undefined $SRC -o build/check-asan & wait
T="$(mktemp -d)"
trap 'chmod -R u+rwx "$T"; rm -rf "$T"' EXIT
mkdir "$T/a" "$T/b" "$T/empty" "$T/locked" "$T/naïve 📦"
head -c 3000000 /dev/zero > "$T/a/big"
ln "$T/a/big" "$T/b/hardlink"                      # must count once
ln -s "$T/a" "$T/b/symlink"                        # must not be followed
mkfile -n 50m "$T/a/sparse"                        # must count only what is on disk
head -c 5000 /dev/zero > "$T/naïve 📦/fïle"
head -c 5000 /dev/zero > "$T/a/"$'new\nline'
for i in $(seq 3000); do echo x > "$T/b/$i"; done  # more than one batch
KB=$(du -skx "$T" | cut -f1)
# Over 4000 characters deep. du fails on this path, so its one 4 KB file is added by hand.
(cd "$T"; for i in $(seq 40); do n=$(printf 'd%.0s' $(seq 100)); mkdir "$n"; cd "$n"; done; echo deep > file)
WANT="$((KB + 4)) KB"
FILES="$(find "$T" ! -type d -print0 | tr -dc '\0' | wc -c | tr -d ' ') files"
DIRS="$(find "$T" -type d -print0 | tr -dc '\0' | wc -c | tr -d ' ') folders"
chmod 000 "$T/locked"
bad=0
for run in "fast -t 1" "fast -t 2" "fast -t 8" "fast -t 32" "tsan -t 8" "asan -t 8"; do
  got="$(perl -e 'alarm 30; exec @ARGV' build/check-${run} "$T" 2>&1)" || true
  if [[ "$got" == "$WANT  $FILES  $DIRS  1 unreadable"* ]]; then echo "ok    $run"
  else echo "FAIL  $run: want $WANT  $FILES  $DIRS  1 unreadable, got $got"; bad=1; fi
done
exit $bad
