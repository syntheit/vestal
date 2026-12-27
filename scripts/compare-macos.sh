#!/usr/bin/env bash
# compare-macos.sh BEFORE AFTER DIR
#
# Draws this checkout's samples, every background and a popup with two builds of
# the app (Vestal.app/Contents/MacOS/vestal) and compares the frames and the pixels
# (scripts/compare-pictures.swift says how closely). Both draw the same config,
# data, time and size, on one Mac, so with the same system fonts.
#
# DIR gets before/ and after/, changes/ with the differences, and summary.md.
# Exits 0 when nothing differs, 1 when something does, and 2 when AFTER can't
# draw a sample cleanly or draws a background flat or like another, or when
# the script itself fails.
set -euo pipefail
trap 'exit 2' ERR

[ $# = 3 ] || { sed -n '2s/^# //p' "$0" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$3/before" "$3/after"
before=$1 after=$2 dir=$(cd "$3" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export TZ=UTC root work

swiftc -O -o "$work/compare" "$root/scripts/compare-pictures.swift"

# The backgrounds, as samples of their own: dashboard-full, for its data,
# without a widget. `none` is the palette's flat color, and so is `blur` here.
full="$root/Resources/samples/dashboard-full"
mkdir -p "$work/samples" "$work/no-data"
names=$("$root/scripts/sandbox.sh" "$after" schema | jq -r '."$defs".background.properties.type.enum[] | strings')
for name in $names; do
  [ "$name" != blur ] || continue
  sample="$work/samples/background-$name"
  mkdir "$sample"
  jq --arg name "$name" '.theme.background = $name | .views = { main: { children: [] } }' "$full/config.json" > "$sample/config.json"
  jq '.size = [640, 400]' "$full/sample.json" > "$sample/sample.json"
  ln -s "$full/data" "$sample/data"
done

# The host's popup of dashboard-default, with the default palette and a light one.
default="$root/Resources/samples/dashboard-default"
for name in popup popup-light; do
  sample="$work/samples/$name" colors='{}'
  [ "$name" = popup ] || colors='{ "bg": "#f5f5f5", "text": "#111111", "subtle": "#111111a6", "dim": "#11111176" }'
  mkdir "$sample"
  jq --argjson colors "$colors" '.theme.colors = $colors | .widgets.systems.hosts[0].key = "w"' "$default/config.json" > "$sample/config.json"
  jq '.press = "w"' "$default/sample.json" > "$sample/sample.json"
  ln -s "$default/data" "$sample/data"
done

# draw VESTAL DIR SAMPLE: DIR/<sample>.png and .json, or DIR/<sample>.log with the reason.
draw() {
  local out="$2/${3##*/}" data="$3/data" press
  press=$(jq -r '.press // empty' "$3/sample.json")
  [ -d "$data" ] || data="$work/no-data"
  if "$root/scripts/sandbox.sh" env VESTAL_LOCALE=en_US@hours=h23 "$1" screenshot "$out.png" --frames "$out.json" --strict \
    --config "$3/config.json" --data "$data" --at "$(jq -r .at "$3/sample.json")" --background-time 14 \
    --size "$(jq -r '.size | join("x")' "$3/sample.json")" --scale 2 ${press:+--press "$press"} > "$out.log" 2>&1; then
    rm "$out.log"
  fi
}
export -f draw
for sample in "$root"/Resources/samples/*/ "$work"/samples/*/; do
  printf '%s\0' "$before" "$dir/before" "${sample%/}" "$after" "$dir/after" "${sample%/}"
done | xargs -0 -n 3 -P "$(sysctl -n hw.ncpu)" bash -c 'draw "$@"' draw

status=0
"$work/compare" "$dir/before" "$dir/after" "$dir/changes" | tee "$dir/summary.md" || status=$?

for log in "$dir"/after/*.log; do
  [ -e "$log" ] || continue
  echo "- \`$(basename "$log" .log)\` failed: $(cat "$log")" | tee -a "$dir/summary.md"
  status=2
done
alike=$(cd "$dir/after" && shasum background-*.png | sort | awk '$1 == last { print name, $2 } { last = $1; name = $2 }')
if [ -n "$alike" ]; then
  echo "- The same picture twice: $alike" | tee -a "$dir/summary.md"
  status=2
fi
exit "$status"
