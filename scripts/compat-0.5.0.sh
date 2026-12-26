#!/usr/bin/env bash
# compat-0.5.0.sh NEW [OLD] (Linux)
#
# Runs the vestal binary NEW against the one of 0.5.0 (OLD; built from commit
# 70cc196 unless given), headless in sandbox.sh, and prints a Markdown table:
# the commands of each against the daemon of the other, then each daemon taking
# over from the other and drawing what that one cached. Exits 1 when a check
# fails, with what the command printed on stderr. Needs jq.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)

if [ "${1:-}" != --inside ]; then
  case $# in 1 | 2) ;; *) sed -n '2,9s/^# \{0,1\}//p' "$0" >&2; exit 2 ;; esac
  new=$(realpath "$1")
  old=${2:-$(nix build --no-link --print-out-paths "git+file://$root?rev=70cc19600d156edd2fc2a661784b5ae8233c39dc")/bin/vestal}
  rows=()
  for pair in "$old $new" "$new $old"; do
    read -r daemon client <<< "$pair"
    rows+=("$("$root/scripts/sandbox.sh" bash "$0" --inside "$daemon" "$client")")
  done
  echo "| | 0.5.0 daemon, new commands and successor | new daemon, 0.5.0 commands and successor |"
  echo "| --- | --- | --- |"
  paste -d'|' <(echo "${rows[0]}") <(cut -d'|' -f2 <<< "${rows[1]}") | sed 's/|/ | /g; s/^/| /; s/$/ |/'
  if printf '%s\n' "${rows[@]}" | grep -q FAILED; then exit 1; fi
  exit
fi

# --- One direction, inside the sandbox: prints "check|result" lines ---

daemon=$2 client=$3
config=$XDG_CONFIG_HOME/vestal/config.json
log=$TMPDIR/daemon.log

write_config() {
  cat > "$config" <<CONFIG
{
  "version": 1,
  "sources": {
    "weather": null,
    "calendar": null,
    "count": { "type": "file", "path": "~/count.json", "refresh": "1s", "when": "always", "history": { "n": { "value": ".n" } } }
  },
  "widgets": {
    "agenda": null,
    "weather": null,
    "count": {
      "type": "stack", "source": "count",
      "children": [{ "type": "text", "text": "$1 {{ .n }}" }, { "type": "sparkline", "values": "\$history.count.n" }]
    }
  },
  "views": { "main": { "children": ["count"] }, "second": { "children": ["count"] } }
}
CONFIG
}

# check NAME COMMAND...: COMMAND must succeed within 10 s; it is tried again until then.
check() {
  local name=$1 out end=$((SECONDS + 10))
  shift
  until out=$("$@" 2>&1); do
    if [ $SECONDS -ge $end ]; then
      echo "$name|FAILED"
      printf '%s: %s\n%s\n' "$name" "$*" "$out" >&2
      tail -n 5 "$log" >&2
      return
    fi
    sleep 0.2
  done
  echo "$name|ok"
}
prints() { local want=$1 out; shift; out=$(timeout 10 "$@" 2>&1) || { echo "$out"; return 1; }; echo "$out"; grep -qE -- "$want" <<< "$out"; }
status() { timeout 10 "$1" status --json | jq -e --arg build "$("$2" version | sed 's/^vestal //')" "$3"; }
pid() { timeout 10 "$1" status --json | jq .pid; }
gone() { ! kill -0 "$1" 2>/dev/null; }

mkdir -p "${config%/*}"
write_config count
echo '{ "n": 1 }' > ~/count.json
"$daemon" daemon --headless 2> "$log" &
check "status" status "$client" "$daemon" '.version == $build and (.visible | not) and .warnings == []'
check "show with a view" timeout 10 "$client" show second
check "status after show" status "$client" "$daemon" '.visible and .view == "second"'
echo '{ "n": 2 }' > ~/count.json
check "fetch" prints '"n" ?: 2' "$client" fetch count
check "render" prints 'text "count 2"' "$client" render --view second
write_config total
check "reload" timeout 10 "$client" reload
check "render after reload" prints 'text "total 2"' "$client" render
check "two samples of a history" prints 'spark points=([2-9]|[1-9][0-9])' "$client" render

# A command that can't read the daemon's answer renders by itself, from the
# file or the cache: without them only the daemon has the data. (The wait is
# for a fetch that has begun.)
rm ~/count.json
sleep 2
mv "$XDG_CACHE_HOME/vestal" "$TMPDIR/cache"
check "render without a cache" prints 'text "total 2"' "$client" render
rm -rf "$XDG_CACHE_HOME/vestal"
mv "$TMPDIR/cache" "$XDG_CACHE_HOME/vestal"

# And here it can only come from the cache.
first=$(pid "$client")
"$client" daemon --headless 2>> "$log" &
check "takeover" status "$daemon" "$client" '.version == $build'
check "the first daemon ended" gone "$first"
check "cached data drawn" prints 'text "total 2"' "$client" render
check "history kept" prints 'spark points=([2-9]|[1-9][0-9])' "$client" render
check "quit" timeout 10 "$daemon" quit
check "the second daemon ended" gone "$!"
