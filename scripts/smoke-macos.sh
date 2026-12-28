#!/usr/bin/env bash
# smoke-macos.sh VESTAL
#
# Starts the built app (Vestal.app/Contents/MacOS/vestal) in the sandbox with a
# config of its own and checks that it answers, shows its window, reloads an
# edited config and quits, that the `system` source reads this Mac, that the
# bundle has every sample and starter, and that the starters fit a small
# screen. It opens a window, so it is for CI rather than a Mac in use.
set -euo pipefail

if [ -z "${VESTAL_SANDBOX:-}" ]; then
  exec "$(dirname "$0")/sandbox.sh" "$0" "$@"
fi
vestal=$1
config="$HOME/.config/vestal/config.json"
log="$TMPDIR/app.log"
app='' busy=''

finish() {
  code=$?
  # shellcheck disable=SC2086
  kill $busy $app 2>/dev/null || true
  if [ "$code" != 0 ]; then
    echo "smoke-macos.sh: failed; the app's log:" >&2
    cat "$log" >&2 || true
  fi
}
trap finish EXIT

fail() { echo "smoke-macos.sh: $*" >&2; exit 1; }

# Runs a command until it succeeds, for at most 15 s and while the app runs.
eventually() {
  for _ in $(seq 75); do
    if "$@"; then return; fi
    kill -0 "$app" 2>/dev/null || fail "the app is gone, waiting for: $*"
    sleep 0.2
  done
  fail "timed out: $*"
}

# The app started here (not another one) answers, and its status fits.
status() { "$vestal" status --json 2>/dev/null | jq -e --argjson pid "$app" ".pid == \$pid and ($1)" > /dev/null; }

# The app's windows on screen.
windows() {
  osascript -l JavaScript - "$app" <<'JS'
ObjC.import('CoreGraphics')
function run([pid]) {
  const list = $.CGWindowListCopyWindowInfo($.kCGWindowListOptionOnScreenOnly, $.kCGNullWindowID)
  return ObjC.deepUnwrap(ObjC.castRefToObject(list)).filter(w => w.kCGWindowOwnerPID == pid).length
}
JS
}
shown() { [ "$(windows)" -gt 0 ]; }
gone() { [ "$(windows)" = 0 ]; }

# A config whose `file` source is called $1, so `status` tells which one runs.
# No calendar, media or weather: nothing asks for permission or the network.
write_config() {
  cat <<JSON
{
  "version": 1,
  "sources": {
    "calendar": null, "media": null, "weather": null, "claude": null, "codex": null,
    "machine": { "type": "system", "interfaces": ["lo0"], "processes": 20, "when": "always", "refresh": "1h" },
    "$1": { "type": "file", "path": "$config" }
  },
  "widgets": { "agenda": null, "weather": null, "name": { "type": "text", "text": "$1" } },
  "views": { "main": { "children": ["clock", "systemBar", "name"] } }
}
JSON
}
has_source() { status "any(.sources[]; .name == \"$1\")"; }

start() {
  write_config "$1" > "$config"
  "$vestal" daemon "${@:2}" 2> "$log" &
  app=$!
  eventually has_source "$1"
}

quit() {
  "$vestal" quit
  for _ in $(seq 50); do
    kill -0 "$app" 2>/dev/null || break
    sleep 0.2
  done
  ! kill -0 "$app" 2>/dev/null || fail "still running 10 s after quit"
  wait "$app" || fail "quit with exit code $?"
  app=''
  ! "$vestal" status > /dev/null 2>&1 || fail "something still answers after quit"
}

mkdir -p "${config%/*}"

echo "== the bundled samples and starters"
# Some are links to others.
broken=$(find -L "${vestal%/*}/../Resources/samples" -type l)
[ -z "$broken" ] || fail "broken links: $broken"
"$vestal" gallery --out "$TMPDIR/gallery" --scale 1
for starter in $("$vestal" init --list | cut -d' ' -f1); do
  "$vestal" init --starter "$starter" --path "$TMPDIR/$starter.json" > /dev/null
  "$vestal" check-config "$TMPDIR/$starter.json" > /dev/null
done

echo "== the starters on a small screen"
# Nothing is cut off at the bottom, and shrinking a view cuts no more texts.
samples="${vestal%/*}/../Resources/samples"
frames() { # SAMPLE SIZE FILTER
  # `&&`, because `set -e` is off inside $(...).
  "$vestal" screenshot - --frames "$TMPDIR/frames.json" --size "$2" --scale 1 --config "$1/config.json" --data "$1/data" \
    --at "$(jq -r .at "$1/sample.json")" > /dev/null &&
    jq -c "$3" "$TMPDIR/frames.json"
}
for sample in "$samples"/starter-*; do
  clipped=$(frames "$sample" 1280x720 'map(select(.clipped).id)')
  [ "$clipped" = '[]' ] || fail "${sample##*/} is cut off: $clipped"
  small=$(frames "$sample" 1280x720 'map(select(.truncated).id)')
  tall=$(frames "$sample" 1280x1600 'map(select(.truncated).id)')
  [ "$small" = "$tall" ] || fail "${sample##*/} has other texts cut when it is shrunk"
done
# Too tall only by its padding: that gives way, and the view keeps its size.
root=$(frames "$samples/dashboard-full" 1280x720 '.[0] | [.width, .height] | map(round)')
[ "$root" = '[680,720]' ] || fail "dashboard-full is shrunk before its padding is used up: $root"

echo "== start"
start one
status '.visible == false'

echo "== the system source"
fetched_at() { "$vestal" status --json | jq '.sources[] | select(.name == "machine").fetchedAt'; }
yes > /dev/null &
busy=$!
"$vestal" fetch machine > /dev/null
before=$(fetched_at)
bytes=$((256 << 20))
python3 - "$bytes" <<'PY'
import socket, sys, threading

server = socket.create_server(("127.0.0.1", 0))

def drain():
    connection = server.accept()[0]
    while connection.recv(1 << 20):
        pass

reader = threading.Thread(target=drain)
reader.start()
with socket.create_connection(server.getsockname()) as client:
    client.sendall(bytes(int(sys.argv[1])))
reader.join()
PY
sleep 3
"$vestal" fetch machine | tee "$TMPDIR/machine.json"
after=$(fetched_at)
kill "$busy"
wait "$busy" 2>/dev/null || true

boot=$(sysctl -n kern.boottime | sed 's/^{ sec = \([0-9]*\).*/\1/')
# Rates are per second since the fetch before. The transfer crosses lo0 once in
# each direction, plus headers. The busy loop fills one core.
jq -r --argjson cores "$(sysctl -n hw.logicalcpu)" --argjson memory "$(sysctl -n hw.memsize)" \
  --argjson uptime "$(($(date +%s) - boot))" --argjson busy "$busy" \
  --argjson bytes "$bytes" --argjson seconds "$(jq -n "$after - $before")" '
  def within($low; $high): type == "number" and . >= $low and . <= $high;
  .cpu.perCore as $loads | .memory as $m | .disks[0] as $disk | .network.interfaces[0] as $lo |
  {
    "uptime": (.uptime | within($uptime - 60; $uptime + 60)),
    "memory total": ($m.total == $memory),
    "memory used": (($m.used | within(1; $memory)) and ($m.percent | within(1; 100))),
    "disk": ($disk.mount == "/" and $disk.total > 1e9 and ($disk.free | within(1; $disk.total))
      and ($disk.percent | within(0.1; 100))),
    "one load per core": (($loads | length) == $cores and .cpu.cores == $cores),
    "core loads from 0 to 100": ($loads | all(.percent | within(0; 100))),
    "the busy loop in the core loads": ($loads | map(.percent) | add > 50),
    "the busy loop in the CPU load": (.cpu.percent | within(50 / $cores; 100)),
    "the busy loop in the processes": any(.processes[]; .pid == $busy and .name == "yes" and (.cpu | within(50; 110))),
    "the transfer on lo0": ($lo.name == "lo0" and all($lo.rx, $lo.tx; . * $seconds / $bytes | within(0.9; 1.3))),
    "the transfer in the traffic of today": all(.network.today.rx, .network.today.tx; . / $bytes | within(1; 1.3))
  } | to_entries[] | "\(if .value then "ok  " else "FAIL" end) \(.key)"' "$TMPDIR/machine.json" | tee "$TMPDIR/checks"
[ "$(grep -c '^ok' "$TMPDIR/checks")" = 11 ] || fail "wrong system values"

echo "== show"
"$vestal" show
status .visible
eventually shown

echo "== an edited config, then a replaced one"
write_config two > "$config"
eventually has_source two
write_config three > "$config.new"
mv "$config.new" "$config"
eventually has_source three

echo "== a linked config whose file goes away with its folder and comes back"
mkdir "$HOME/dotfiles"
write_config linked > "$HOME/dotfiles/linked.json"
ln -sf "$HOME/dotfiles/linked.json" "$config"
eventually has_source linked
rm -r "$HOME/dotfiles"
eventually status 'any(.warnings[]; contains("linked.json, which is missing"))'
has_source linked || fail "the running config was dropped"
mkdir "$HOME/dotfiles"
write_config returned > "$HOME/dotfiles/linked.json"
eventually has_source returned
shown || fail "no window after a reload"

echo "== hide"
"$vestal" hide
status '.visible == false'
eventually gone

echo "== quit"
quit

# Without a window vestal does not watch the file on macOS.
echo "== headless: start, reload, quit"
start four --headless
write_config five > "$config"
"$vestal" reload
has_source five || fail "the config was not reloaded"
quit
echo "== passed"
