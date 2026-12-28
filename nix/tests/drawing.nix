# Checks that draw with the GTK UI, in a headless sway with Mesa's software
# renderer (scripts/sandbox.sh --display software).
#   backgrounds  every `theme.background` draws a picture of its own, and a white
#                desktop behind it is darkened
#   frames       where every node of the starters and ten samples ends up, at two
#                sizes, is what nix/tests/frames says. After a wanted change:
#                  cp --no-preserve=mode $(nix build --no-link --print-out-paths .#checks.x86_64-linux.frames.drawn)/* nix/tests/frames/
#   clicks       a virtual mouse and keyboard work the shown dashboard, a held
#                key and a click during a patch included; a view that a patch
#                makes too tall is drawn like one that always was; and the
#                measure calls of one patch are counted
#   steps        after random patches and snapshots every node and pixel is where a
#                fresh render puts it (scripts/gtk-steps.mjs)
{ pkgs, vestal }:

let
  inherit (pkgs) lib;

  # Runs `script` (its $1 is $out) with a compositor.
  drawing =
    name: tools: script:
    pkgs.runCommand "vestal-${name}"
      {
        nativeBuildInputs = [
          vestal
          pkgs.jq
          pkgs.sway-unwrapped
        ]
        ++ tools;
        __EGL_VENDOR_LIBRARY_DIRS = "${pkgs.mesa}/share/glvnd/egl_vendor.d";
        LIBGL_DRIVERS_PATH = "${pkgs.mesa}/lib/dri";
        GBM_BACKENDS_PATH = "${pkgs.mesa}/lib/gbm";
        # Vestal brings its own fonts; this one has the symbols they lack.
        FONTCONFIG_FILE = pkgs.makeFontsConf { fontDirectories = [ pkgs.dejavu_fonts ]; };
        TZ = "UTC";
      }
      ''
        bash ${../../scripts/sandbox.sh} --display software --size 1280x720 \
          bash -euo pipefail ${pkgs.writeText "${name}.sh" script} "$out"
      '';

  samples = [
    "agendaList"
    "aiUsage"
    "clock-analog-world"
    "countdowns"
    "cpuCores"
    "dashboard-default"
    "dashboard-full"
    "homeAssistant"
    "topProcesses"
    "weatherCard"
  ];
  framesDrawn = drawing "frames-drawn" [ ] ''
    mkdir "$1"
    for size in 1280x720 1920x1080; do
      swaymsg "output * mode --custom $size"
      for sample in ${../../Resources}/samples/{starter-*,${lib.concatStringsSep "," samples}}; do
        data=$sample/data
        [ -d "$data" ] || data=$sample
        vestal screenshot - --frames "$TMPDIR/frames.json" --config "$sample/config.json" --data "$data" \
          --at "$(jq -r .at "$sample/sample.json")" 2>&1 > /dev/null | tee "$TMPDIR/log" >&2
        # A failed expression leaves a widget out: that is not a layout to compare.
        if grep -q "diagnostics;" "$TMPDIR/log"; then
          echo "''${sample##*/} at $size has diagnostics. Rendered again:" >&2
          vestal render --config "$sample/config.json" --data "$data" \
            --at "$(jq -r .at "$sample/sample.json")" | sed -n '/^diagnostics/,$p' >&2
          exit 1
        fi
        # One line a node, so a changed gap reads well in a diff.
        jq -r '.[] | [.id, .x, .y, .width, .height, if .clipped then "clipped" else empty end,
          if .truncated then "truncated" else empty end] | map(tostring) | join(" ")' \
          "$TMPDIR/frames.json" > "$1/''${sample##*/}-$size.txt"
      done
    done
  '';

  # scripts/gtk-tools, also at .#checks.x86_64-linux.clicks.tools.
  tools =
    pkgs.runCommandCC "vestal-gtk-tools"
      {
        nativeBuildInputs = [
          pkgs.pkg-config
          pkgs.wayland-scanner
        ];
        buildInputs = [
          pkgs.glib
          pkgs.wayland
        ];
      }
      ''
        mkdir -p $out/bin $out/lib
        xml=${pkgs.wlr-protocols}/share/wlr-protocols/unstable/wlr-virtual-pointer-unstable-v1.xml
        wayland-scanner client-header $xml wlr-virtual-pointer.h
        wayland-scanner private-code $xml wlr-virtual-pointer.c
        $CC -Wall -I. ${../../scripts/gtk-tools/pointer.c} wlr-virtual-pointer.c -o $out/bin/pointer \
          $(pkg-config --cflags --libs wayland-client)
        $CC -Wall -shared -fPIC ${../../scripts/gtk-tools/count-measure.c} -o $out/lib/count-measure.so \
          $(pkg-config --cflags --libs glib-2.0)
      '';
in
{
  backgrounds = drawing "backgrounds" [ pkgs.imagemagick pkgs.grim pkgs.swaybg ] ''
    mkdir "$1"
    for name in $(vestal schema | jq -r '."$defs".background.properties.type.enum[] | strings'); do
      jq --arg name "$name" '.theme.background = $name | .views = { main: { children: [] } }' ${../../Resources/samples/dashboard-full/config.json} |
        vestal screenshot "$1/$name.png" --config - --data ${../../Resources/samples/dashboard-full/data} \
          --at 2026-09-27T17:03:22Z --background-time 14 2>&1 | tee -a "$TMPDIR/log"
    done
    if grep "can't" "$TMPDIR/log"; then exit 1; fi
    # `none` is the palette's flat color, and so is `blur` without a desktop.
    # Every other background covers it with more than one, and no two are the same.
    rm "$1/blur.png"
    for picture in "$1"/*.png; do
      echo "$(magick identify -format '%# %k colors' "$picture") ''${picture##*/}"
    done | sort | tee "$TMPDIR/pictures"
    [ "$(grep -c " 1 colors " "$TMPDIR/pictures")" = 1 ]
    [ -z "$(uniq -D -w 64 "$TMPDIR/pictures")" ]

    # The middle of the screen, away from the ribbons, over a white desktop: at
    # most RenderTheme.backdropCap (0.3) bright, but as bright as the blur and
    # `bg` make it with `dim` set or a light palette.
    swaybg -c ffffff &
    over_white() { # PICTURE THEME LEAST MOST
      jq -n "{ type: \"snapshot\", protocol: 1, seq: 1, view: \"main\", views: [], visible: true, diagnostics: [], theme: $2,
        root: { id: \"main\", type: \"stack\", axis: \"v\" } }" > "$TMPDIR/model.json"
      for seconds in 4 15 60; do
        vestal render-file "$TMPDIR/model.json" --exit-after $((seconds * 2)) > /dev/null &
        shown=$!
        sleep $seconds
        grim "$1"
        wait $shown
        brightness=$(magick "$1" -gravity center -crop 100%x20%+0+0 +repage -grayscale Rec709Luma -format '%[fx:mean]' info:)
        echo "$brightness ''${1##*/}"
        if jq -en "$brightness >= $3 and $brightness <= $4" > /dev/null; then return; fi
      done
      exit 1
    }
    over_white "$1/white-aurora.png" '{ background: "aurora" }' 0.25 0.305
    over_white "$1/white-stars.png" '{ background: "stars" }' 0.25 0.305
    over_white "$1/white-dim.png" '{ background: "stars", dim: 0.5 }' 0.5 0.53
    over_white "$1/white-light.png" '{ background: "aurora", colors: { bg: "#f5f5f5ff", text: "#111111ff" } }' 0.9 0.96
  '';

  frames = pkgs.runCommand "vestal-frames" { passthru.drawn = framesDrawn; } ''
    diff -U0 -r ${./frames} ${framesDrawn}
    touch $out
  '';

  steps = drawing "steps" [ pkgs.nodejs ] ''
    node ${
      lib.fileset.toSource {
        root = ../..;
        fileset = lib.fileset.unions [
          ../../scripts/gtk-steps.mjs
          ../../web/renderer/patch.js
          ../../Resources
        ];
      }
    }/scripts/gtk-steps.mjs "$TMPDIR/steps" | tee "$1"
  '';

  clicks =
    (drawing "clicks" [ pkgs.grim pkgs.wtype tools ] ''
      # The dashboard is vestal-ui, so that commands don't load GTK.
      ${pkgs.glibc.bin}/bin/ldd ${vestal}/libexec/vestal/vestal > "$HOME/libraries"
      if grep libgtk "$HOME/libraries"; then exit 1; fi

      # A link, a key, and a named time zone, which ends a vestal-ui that runs
      # against nixpkgs' own Foundation. The sandbox has no xdg-open: this one
      # writes down what it is asked to open.
      mkdir -p "$HOME/.config/vestal"
      cat > "$HOME/.config/vestal/config.json" <<'JSON'
      {
        "widgets": {
          "link": { "type": "text", "text": "A link", "action": { "open": "https://example.com/click" } },
          "tokyo": { "type": "text", "text": "{{ now | fmt_time(\"HH:mm\"; \"Asia/Tokyo\") }}" }
        },
        "keys": {
          "o": { "open": "https://example.com/key" },
          "h": { "run": ["xdg-open", "held"] },
          "r": { "run": ["xdg-open", "repeated"], "repeat": true }
        },
        "views": { "main": { "children": ["clock", "link", "tokyo"] } }
      }
      JSON
      bin=$(dirname "$(command -v gh)")
      printf '#!%s\necho "$1" >> "$HOME/opened"\n' "$(command -v bash)" > "$bin/xdg-open"
      chmod +x "$bin/xdg-open"
      # Up to a minute for a command to succeed.
      wait_for() {
        for _ in $(seq 600); do if "$@" > /dev/null 2>&1; then return; fi; sleep 0.1; done
        echo "never: $*" >&2
        cat "$HOME/log" >&2
        exit 1
      }
      state() { vestal status | grep -qE "^running: pid [0-9]+, $1"; }
      # Sends the input until it has opened the URL, which also hides the
      # dashboard. A busy machine can lose the first ones.
      opens() {
        for _ in $(seq 20); do
          wait_for vestal show
          "''${@:2}"
          for _ in $(seq 20); do
            if grep -qsxF "$1" "$HOME/opened" && state hidden; then return; fi
            sleep 0.1
          done
        done
        echo "never opened $1" >&2
        cat "$HOME/log" >&2
        exit 1
      }

      vestal daemon 2> "$HOME/log" &
      wait_for state hidden
      wait_for vestal show
      wait_for state shown
      wait_for vestal screenshot - --frames "$HOME/frames.json"
      read -r x y < <(jq -r '.[] | select(.id == "main/link") | "\(.x + .width / 2 | floor) \(.y + .height / 2 | floor)"' "$HOME/frames.json")
      opens https://example.com/click pointer 1280x720 wait 500 move "$x" "$y" wait 100 down wait 50 up wait 500
      opens https://example.com/key wtype -s 500 -P o -s 50 -p o -s 500

      # A held key acts once, or on and on with `"repeat": true`.
      wait_for vestal show
      wait_for state shown
      count() { grep -cxF "$1" "$HOME/opened" || true; }
      for _ in $(seq 20); do
        sed -i '/^held$/d' "$HOME/opened"
        wtype -s 500 -P h -s 1500 -p h -s 200 -P r -s 1500 -p r -s 200
        [ "$(count held)" -le 1 ]
        if [ "$(count held)" = 1 ] && [ "$(count repeated)" -gt 2 ]; then break; fi
      done
      [ "$(count held)" = 1 ]
      [ "$(count repeated)" -gt 2 ]
      vestal quit || true
      if grep "can't" "$HOME/log"; then exit 1; fi

      # One second on the clock, as the resident sends it.
      sample=${../../Resources/samples/dashboard-full}
      vestal render --json --config $sample/config.json --data $sample/data --at 2026-09-27T17:03:22Z > "$HOME/model.json"
      jq '{ type: "patch", protocol: 1, base: .seq, seq: (.seq + 1), ops: [{ op: "replace", id: "main/clock/0",
        node: (first(.root | .. | objects | select(.id == "main/clock/0")) | .text = "17:03:23") }] }' \
        "$HOME/model.json" > "$HOME/patch.json"

      # A patch replaces the button between the press and the release. The view is
      # 1000 points tall, so it is drawn at 0.72 and the button from y 576.
      node='{ id: "button", type: "text", text: "A button", action: true, width: 400, height: 200 }'
      jq -n "{ type: \"snapshot\", protocol: 1, seq: 1, view: \"main\", views: [], visible: true, theme: { background: \"none\" }, diagnostics: [],
        root: { id: \"main\", type: \"stack\", axis: \"v\", width: \"fill\", height: \"fill\", children: [{ id: \"above\", type: \"spacer\", height: 800 }, $node] } }" > "$HOME/button.json"
      jq -n "{ type: \"patch\", protocol: 1, base: 1, seq: 2, ops: [{ op: \"replace\", id: \"button\", node: $node }] }" > "$HOME/button-patch.json"
      for seconds in 4 15 60; do
        vestal render-file "$HOME/button.json" --patch "$HOME/button-patch.json" --interval $seconds --exit-after $((seconds * 2)) > "$HOME/invoked" &
        pointer 1280x720 wait $((seconds * 500)) move 300 700 wait 100 down wait $((seconds * 1000)) up wait 100
        wait $!
        if grep -qxF '{"cmd":"invoke","id":"button"}' "$HOME/invoked"; then break; fi
      done
      grep -xF '{"cmd":"invoke","id":"button"}' "$HOME/invoked"

      # A view that grows past the window by a patch looks like one that was so
      # tall from the start.
      sample=${../../Resources}/samples/starter-homelab
      vestal render --json --config $sample/config.json --data $sample/data --at "$(jq -r .at $sample/sample.json)" |
        jq '.theme.background = "none"' > "$HOME/tall.json"
      jq '.root.children[0] |= { id, type: "spacer", height: 1 }' "$HOME/tall.json" > "$HOME/short.json"
      jq '{ type: "patch", protocol: 1, base: .seq, seq: (.seq + 1), ops: [{ op: "replace", id: .root.children[0].id, node: .root.children[0] }] }' \
        "$HOME/tall.json" > "$HOME/grow.json"
      for seconds in 4 15 60; do
        vestal render-file "$HOME/tall.json" --exit-after $((seconds * 2)) > /dev/null &
        sleep $seconds
        grim "$HOME/tall.png"
        wait $!
        vestal render-file "$HOME/short.json" --patch "$HOME/grow.json" --interval $seconds --exit-after $((seconds * 3)) > /dev/null &
        sleep $((seconds / 2))
        grim "$HOME/short.png"
        sleep $((seconds * 3 / 2))
        grim "$HOME/grown.png"
        wait $!
        if ! cmp -s "$HOME/short.png" "$HOME/tall.png" && cmp -s "$HOME/grown.png" "$HOME/tall.png"; then break; fi
      done
      if cmp "$HOME/short.png" "$HOME/tall.png"; then exit 1; fi
      cmp "$HOME/grown.png" "$HOME/tall.png"

      # One count for the first layout, one for the patch. On a busy machine they
      # run together or the second is cut off: then again with more time between.
      for seconds in 3 15 60; do
        LD_PRELOAD=${tools}/lib/count-measure.so vestal render-file "$HOME/model.json" --patch "$HOME/patch.json" \
          --interval $seconds --exit-after $((seconds * 2)) 2> "$1"
        cat "$1"
        if [ "$(grep -c '^gtk_widget_measure: [1-9][0-9]* calls$' "$1")" = 2 ]; then exit; fi
      done
      exit 1
    '').overrideAttrs
      { passthru = { inherit tools; }; };
}
