#!/usr/bin/env bash
# sandbox.sh [--dir DIR] [--display software|gpu] [--size WxH] COMMAND [ARG...]
#
# Runs COMMAND, a vestal binary of any version or a script that calls one, away
# from your account: its own home, config, cache and runtime folders, no
# display, no D-Bus, and few of your environment variables (add some with
# `sandbox.sh env NAME=value vestal ...`). It is not a security boundary: the
# network and your files stay reachable by absolute path.
#
#   --dir DIR   keep everything in DIR (default: a folder deleted at the end).
#               The home is DIR/home, the config DIR/home/.config/vestal/config.json.
#   --display   start a private headless sway for COMMAND (Linux):
#                 software  everything drawn by the CPU, for comparing pictures
#                 gpu       drawn on $VESTAL_RENDER_NODE (default
#                           /dev/dri/renderD128), for every timing
#   --size WxH  its output (default 1920x1080)
#
# DIR/bin comes first on PATH. It holds stubs for claude, codex, gh, playerctl
# and notify-send, which fail and add a line to DIR/calls.log; one already there
# is kept, so put your own first. On Linux, whatever COMMAND leaves running is
# stopped when it ends.
set -euo pipefail

fail() { echo "sandbox.sh: $*" >&2; exit 2; }

dir='' display='' size=1920x1080
while [ $# -gt 0 ]; do
  case "$1" in
    --dir) dir=${2:?}; shift 2 ;;
    --display) display=${2:?}; shift 2 ;;
    --size) size=${2:?}; shift 2 ;;
    -*) fail "unknown option $1" ;;
    *) break ;;
  esac
done
[ $# -gt 0 ] || fail "no command; see the top of $0"
case "$display" in '' | software | gpu) ;; *) fail "--display is software or gpu" ;; esac

# macOS keeps vestal's socket in a folder no variable can move.
if [ "$(uname)" = Darwin ] && [ -S "$(getconf DARWIN_USER_TEMP_DIR)vestal-$(id -u).sock" ]; then
  fail "a vestal is running and the sandbox would reach it; quit it first"
fi

temporary=
if [ -z "$dir" ]; then
  temporary=1
  dir=$(mktemp -d "${TMPDIR:-/tmp}/vestal-sandbox.XXXXXX")
fi
mkdir -p "$dir"
dir=$(cd "$dir" && pwd)
mark="VESTAL_SANDBOX=$dir:$$"

# The processes started here, found by the variable they all inherit.
running() { { grep -lzxF "$mark" /proc/[0-9]*/environ 2>/dev/null || true; } | cut -d/ -f3; }

cleanup() {
  for signal in TERM KILL; do
    for _ in $(seq 30); do
      pids=$(running)
      [ -n "$pids" ] || break 2
      # shellcheck disable=SC2086
      kill -"$signal" $pids 2>/dev/null || true
      sleep 0.1
    done
  done
  [ -z "$temporary" ] || rm -rf "$dir"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$dir/home/.config" "$dir/home/.cache" "$dir/bin" "$dir/run" "$dir/tmp"
chmod 700 "$dir/run"
for name in claude codex gh playerctl notify-send; do
  [ ! -e "$dir/bin/$name" ] || continue
  cat > "$dir/bin/$name" <<'STUB'
#!/bin/sh
echo "${0##*/} $*" >> "${0%/*}/../calls.log"
echo "${0##*/}: sandbox stub" >&2
exit 1
STUB
  chmod +x "$dir/bin/$name"
done

vars=(
  "$mark"
  PATH="$dir/bin:$PATH"
  HOME="$dir/home"
  CFFIXED_USER_HOME="$dir/home" # vestal 0.5.0 and older ignore HOME
  CLAUDE_CONFIG_DIR="$dir/home/.claude" # and macOS doesn't ask the keychain
  XDG_CONFIG_HOME="$dir/home/.config"
  XDG_CACHE_HOME="$dir/home/.cache"
  XDG_DATA_HOME="$dir/home/.local/share"
  XDG_STATE_HOME="$dir/home/.local/state"
  XDG_RUNTIME_DIR="$dir/run"
  TMPDIR="$dir/tmp"
  DBUS_SESSION_BUS_ADDRESS="unix:path=$dir/run/no-bus"
  DBUS_SYSTEM_BUS_ADDRESS="unix:path=$dir/run/no-bus"
)
for name in TERM LANG LC_ALL TZ TZDIR LOCALE_ARCHIVE LD_LIBRARY_PATH FONTCONFIG_FILE VESTAL_FONT_DIRS \
  __EGL_VENDOR_LIBRARY_DIRS LIBGL_DRIVERS_PATH GBM_BACKENDS_PATH; do
  [ -z "${!name:-}" ] || vars+=("$name=${!name}")
done

if [ -n "$display" ]; then
  if [ "$display" = software ]; then
    vars+=(WLR_RENDERER=pixman LIBGL_ALWAYS_SOFTWARE=1)
  else
    node=${VESTAL_RENDER_NODE:-/dev/dri/renderD128}
    [ -w "$node" ] || fail "no render node $node"
    driver=$(readlink -f "/sys/class/drm/${node##*/}/device/driver")
    echo "sandbox.sh: drawing on $node (${driver##*/})" >&2
    vars+=(WLR_RENDERER=gles2 WLR_RENDER_DRM_DEVICE="$node")
  fi
  # The flake's sway, unless there is one on PATH.
  if ! sway=$(command -v sway); then
    rev=$(sed -n 's/.*"rev": "\(.*\)".*/\1/p' "$(dirname "$0")/../flake.lock")
    sway=$(nix build --no-link --print-out-paths "github:nixos/nixpkgs/$rev#sway-unwrapped^out")/bin/sway
  fi
  rm -f "$dir/run/sway.env"
  cat > "$dir/run/sway.conf" <<CONF
xwayland disable
output * mode $size@60Hz
exec env > '$dir/run/sway.tmp' && mv '$dir/run/sway.tmp' '$dir/run/sway.env'
CONF
  env -i "${vars[@]}" WLR_BACKENDS=headless WLR_LIBINPUT_NO_DEVICES=1 \
    "$sway" --unsupported-gpu -c "$dir/run/sway.conf" > "$dir/run/sway.log" 2>&1 &
  for _ in $(seq 100); do
    if [ -e "$dir/run/sway.env" ] || ! kill -0 $! 2>/dev/null; then break; fi
    sleep 0.1
  done
  [ -e "$dir/run/sway.env" ] || { tail -n 20 "$dir/run/sway.log" >&2; fail "sway did not start"; }
  while IFS= read -r line; do vars+=("$line"); done < <(grep -E '^(WAYLAND_DISPLAY|SWAYSOCK)=' "$dir/run/sway.env")
fi

env -i "${vars[@]}" "$@" <&0 &
wait $!
