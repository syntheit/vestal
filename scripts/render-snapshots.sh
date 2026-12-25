#!/usr/bin/env bash
# render-snapshots.sh write DIR     write a snapshot of every render to DIR
# render-snapshots.sh compare DIR   show how this checkout differs from DIR
#
# For every page of the samples, starters, recipes, examples and frozen 0.5.0
# configs: the render model, what each click and key does, and the popups they
# open (Tests/VestalCoreTests/RenderSnapshotTests.swift). A refactor changes
# none of it: `write` before it, `compare` after. `compare` prints a diff and
# exits 1 when something differs. Both build the tests; on Linux run them in
# `nix develop`.
set -euo pipefail

[ $# = 2 ] || { sed -n '2,3s/^# //p' "$0" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

render() {
  VESTAL_SNAPSHOTS=$tmp/now swift test --package-path "$root" --filter RenderSnapshotTests > "$tmp/log" 2>&1 && [ -d "$tmp/now/samples" ] \
    || { cat "$tmp/log" >&2; exit 2; }
}

case $1 in
  write)
    [ ! -e "$2" ] || { echo "render-snapshots.sh: $2 exists" >&2; exit 2; }
    render
    mkdir -p "$(dirname "$2")"
    mv "$tmp/now" "$2"
    ;;
  compare)
    [ -d "$2/samples" ] || { echo "render-snapshots.sh: no snapshots in $2" >&2; exit 2; }
    render
    diff -ruN "$2" "$tmp/now"
    ;;
  *) exec "$0" ;;
esac
