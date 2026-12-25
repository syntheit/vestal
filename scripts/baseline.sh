#!/usr/bin/env bash
# baseline.sh [--runs N] [--shown SECONDS] [--hidden SECONDS] VESTAL... (Linux)
#
# What each VESTAL binary costs, as a Markdown table with a column per binary:
# the median of N runs (default 5) and their range. The runs of the binaries
# alternate, so a change in the machine's load falls on all of them. One run of
# one binary takes about 5 minutes. Use release builds, an otherwise idle
# machine, and the same render node every time ($VESTAL_RENDER_NODE, see
# sandbox.sh). It stops when the GTK UI draws on the CPU.
#
# Each run uses its own sandbox.sh: the default dashboard, with weather and
# calendar read from files, and wpctl and playerctl replaced by stubs that log
# their calls. There is a volume and no media player.
set -euo pipefail
export LC_ALL=C

fail() { echo "baseline.sh: $*" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
node=${VESTAL_RENDER_NODE:-/dev/dri/renderD128}

# --- One run, inside the sandbox: prints "metric<TAB>value" lines ---

record() { printf '%s\t%s\n' "$1" "$2"; }

start() {
  "$vestal" daemon "$@" > /dev/null 2> "$dir/daemon.log" &
  pid=$!
  for _ in $(seq 100); do
    if timeout 5 "$vestal" status > /dev/null 2>&1; then sleep 3; return; fi
    sleep 0.1
  done
  fail "$vestal daemon did not answer: $(tail -n 5 "$dir/daemon.log")"
}

quit() { timeout 10 "$vestal" quit > /dev/null; wait "$pid" || true; }
tell() { timeout 10 "$vestal" "$1" > /dev/null 2>&1 || fail "vestal $1 failed"; }
calc() { awk "BEGIN { printf \"%.${2:-1}f\", $1 }"; }
rss() { awk '/^VmRSS/ { printf "%.0f", $2 / 1024 }' "/proc/$pid/status"; }

# CPU time of the daemon so far, in ms, without its children.
cpu() { awk -v hz="$(getconf CLK_TCK)" '{ sub(/.*\) /, ""); print ($12 + $13) * 1000 / hz }' "/proc/$pid/stat"; }

# Its threads' voluntary context switches: "tid count" lines.
switches() { awk '/^Pid:/ { tid = $2 } /^voluntary/ { print tid, $2 }' "/proc/$pid"/task/*/status 2>/dev/null; }

# shown LABEL: CPU and programs started over $shown seconds. A busy machine changes
# its clock all the time, and CPU time with it; the cycles, that time multiplied
# by the average clock, stay comparable.
shown() {
  local before since lines name used clock
  before=$(cpu) since=$EPOCHREALTIME lines=$(wc -l < "$dir/calls.log")
  for _ in $(seq "$shown"); do sleep 1; cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq; done \
    > "$dir/clock" 2>/dev/null || true
  used=$(calc "($(cpu) - $before) / ($EPOCHREALTIME - $since)")
  clock=$(awk '{ n += $1 } END { print NR ? n / NR / 1e6 : 0 }' "$dir/clock")
  record "$1: CPU, ms per s" "$used"
  record "$1: CPU, million cycles per s" "$(calc "$used * $clock" 0)"
  tail -n "+$((lines + 1))" "$dir/calls.log" | cut -d' ' -f1 > "$dir/started"
  for name in playerctl wpctl; do record "$1: $name started" "$(grep -cx "$name" "$dir/started" || true)"; done
  record "$1: other programs started" "$(grep -cvxE 'playerctl|wpctl' "$dir/started" || true)"
}

# cli LABEL ARG...: CPU of one command, the lowest of 10.
cli() {
  local label=$1 times TIMEFORMAT='%U %S'
  shift
  times=$({ for _ in 1 2 3 4 5 6 7 8 9 10; do time "$vestal" "$@" > /dev/null 2>&1 || exit 1; done; } 2>&1) \
    || fail "vestal $* failed"
  record "$label" "$(awk '{ print ($1 + $2) * 1000 }' <<< "$times" | sort -g | head -n 1)"
}

# picture LABEL: from `vestal show` until the model has weather, agenda and
# system data (what the engine streams), to the first frame (the daemon's own
# log of what it sends the compositor), and to the first frame with that data.
picture() {
  local from full
  WAYLAND_DEBUG=client start
  : > "$dir/full"
  "$vestal" subscribe 2>/dev/null | {
    want=('Lisbon' 'Baseline event' '"CPU"')
    while [ ${#want[@]} -gt 0 ] && IFS= read -r line; do
      for i in "${!want[@]}"; do [[ $line != *"${want[i]}"* ]] || unset "want[i]"; done
    done
    echo "$EPOCHREALTIME" > "$dir/full"
  } &
  sleep 1
  from=$EPOCHREALTIME
  tell show
  for _ in $(seq 100); do [ ! -s "$dir/full" ] || break; sleep 0.1; done
  full=$(cat "$dir/full")
  [ -n "$full" ] || fail "the dashboard did not fill in 10 s"
  sleep 3
  quit
  # [HH:MM:SS.micros] in UTC; a commit with a new buffer is a frame.
  awk -F'[]:[]' -v label="$1" -v from="$from" -v full="$full" '
    BEGIN { data = (full - from) * 1000; printf "%s: all data, ms\t%.0f\n", label, data }
    /attach\(wl_buffer/ { drawn = 1 }
    /commit\(\)/ && drawn {
      drawn = 0
      ms = ($2 * 3600 + $3 * 60 + $4 - from % 86400) * 1000
      if (!first) { first = ms; printf "%s: first frame, ms\t%.0f\n", label, ms }
      if (ms >= data) { printf "%s: complete picture, ms\t%.0f\n", label, ms; exit }
    }' "$dir/daemon.log"
}

measure() {
  vestal=$1 shown=$2 hidden=$3 dir=${HOME%/home}
  local before fixtures=$root/Tests/VestalCoreTests/Fixtures/full
  local example=("--config" "$root/examples/full.json" "--data" "$fixtures" "--at" "2026-09-27T17:03:22Z")
  touch "$dir/calls.log"

  start --headless
  tell show
  sleep 5
  shown "Headless, shown"
  cli "\`toggle\`: CPU, ms" toggle
  quit

  GDK_DEBUG=opengl start
  record "GTK, hidden before the first show: memory, MB" "$(rss)"
  tell show
  sleep 5
  grep -q "Device: $node," "$dir/daemon.log" || fail "the GTK UI does not draw on $node (llvmpipe?); no timings"
  shown "GTK, shown"
  record "GTK, shown: memory, MB" "$(rss)"
  tell hide
  sleep 5
  before=$(cpu)
  switches > "$dir/switches"
  sleep "$hidden"
  record "GTK, hidden again: CPU, ms per min" "$(calc "($(cpu) - $before) * 60 / $hidden" 0)"
  # Threads that ended meanwhile are not counted.
  record "GTK, hidden again: wakeups per s" "$(switches | awk -v s="$hidden" '
    NR == FNR { old[$1] = $2; next } { n += $2 - old[$1] } END { printf "%.2f", n / s }' "$dir/switches" -)"
  quit

  rm -rf "$HOME/.cache/vestal"
  picture "First show, empty cache"
  picture "First show, warm cache"

  cli "\`check-config\`: CPU, ms" check-config "$root/examples/full.json"
  cli "\`render\`: CPU, ms" render "${example[@]}"
  # Binaries older than the command have no such rows.
  "$vestal" bench-tick "${example[@]}" 2>/dev/null \
    | awk '/lowest/ { printf "`bench-tick`: %s, ms\t%s\n", $1, $NF }' || true
}

if [ "${1:-}" = --measure ]; then
  shift
  measure "$@"
  exit
fi

# --- All runs ---

runs=5 shown=60 hidden=120
while [ $# -gt 0 ]; do
  case "$1" in
    --runs) runs=${2:?}; shift 2 ;;
    --shown) shown=${2:?}; shift 2 ;;
    --hidden) hidden=${2:?}; shift 2 ;;
    -*) fail "unknown option $1" ;;
    *) break ;;
  esac
done
[ $# -gt 0 ] || fail "no binary; see the top of $0"
[ "$(uname)" = Linux ] || fail "Linux only"

work=$(mktemp -d "${TMPDIR:-/tmp}/vestal-baseline.XXXXXX")
trap 'rm -rf "$work"' EXIT
binaries=()
for vestal in "$@"; do
  [ -x "$vestal" ] || fail "no binary $vestal"
  binaries+=("$(realpath "$vestal")")
  dir=$work/${#binaries[@]}
  mkdir -p "$dir/bin" "$dir/home/.config/vestal"
  cat > "$dir/bin/wpctl" <<'STUB'
#!/bin/sh
echo "wpctl $*" >> "${0%/*}/../calls.log"
echo "Volume: 0.40"
STUB
  cat > "$dir/bin/playerctl" <<'STUB'
#!/bin/sh
echo "playerctl $*" >> "${0%/*}/../calls.log"
case "$*" in *--follow*) exec sleep infinity ;; esac
echo "No players found" >&2
exit 1
STUB
  chmod +x "$dir/bin/wpctl" "$dir/bin/playerctl"
  printf '%s\r\n' BEGIN:VCALENDAR VERSION:2.0 BEGIN:VEVENT UID:1 "SUMMARY:Baseline event" \
    DTSTART:20260101T000000 DTEND:20260101T235900 RRULE:FREQ=DAILY END:VEVENT END:VCALENDAR > "$dir/calendar.ics"
  cat > "$dir/home/.config/vestal/config.json" <<JSON
{ "version": 1,
  "sources": {
    "weather": { "type": "file", "url": null, "path": "$root/Tests/VestalCoreTests/Fixtures/full/weather.json" },
    "calendar": { "ics": ["$dir/calendar.ics"] } } }
JSON
done

load=$(cut -d' ' -f1-3 /proc/loadavg)
for run in $(seq "$runs"); do
  for i in "${!binaries[@]}"; do
    echo "run $run of $runs: ${binaries[i]}" >&2
    "$root/scripts/sandbox.sh" --dir "$work/$((i + 1))" --display gpu \
      bash "$root/scripts/baseline.sh" --measure "${binaries[i]}" "$shown" "$hidden" > "$work/run"
    awk -v column="$((i + 1))" '{ print column "\t" $0 }' "$work/run" | tee -a "$work/results" >&2
  done
done

driver=$(readlink -f "/sys/class/drm/${node##*/}/device/driver")
echo "Median of $runs (lowest to highest); $shown s shown, $hidden s hidden; GTK drawn on ${node##*/} (${driver##*/}); load average at the start $load."
echo
printf '| |'
for i in "${!binaries[@]}"; do
  version=$("$root/scripts/sandbox.sh" "${binaries[i]}" --version)
  printf ' %s |' "${version#vestal }"
done
echo
sort -t$'\t' -k1,1n -k2,2 -k3,3g "$work/results" | awk -F'\t' -v columns="${#binaries[@]}" '
  FNR == NR { if (!($2 in seen)) { seen[$2] = 1; order[++rows] = $2 } next }
  { n[$1, $2]++; value[$1, $2, n[$1, $2]] = $3 }
  END {
    printf "| --- |"; for (c = 1; c <= columns; c++) printf " ---: |"; print ""
    for (r = 1; r <= rows; r++) {
      printf "| %s |", order[r]
      for (c = 1; c <= columns; c++) {
        k = n[c, order[r]]
        if (!k) { printf " |"; continue }
        middle = (value[c, order[r], int((k + 1) / 2)] + value[c, order[r], int(k / 2) + 1]) / 2
        printf " %s (%s to %s) |", middle, value[c, order[r], 1] + 0, value[c, order[r], k] + 0
      }
      print ""
    }
  }' "$work/results" -
