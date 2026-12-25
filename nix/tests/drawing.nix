# Checks that draw with the GTK UI, in a headless sway with Mesa's software
# renderer (scripts/sandbox.sh --display software).
#   backgrounds  every `theme.background` draws a picture of its own
#   frames       where every node of the starters and ten samples ends up, at two
#                sizes, is what nix/tests/frames says. After a wanted change:
#                  cp --no-preserve=mode $(nix build --no-link --print-out-paths .#checks.x86_64-linux.frames.drawn)/* nix/tests/frames/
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
      for sample in ${../../Resources/samples}/{starter-*,${lib.concatStringsSep "," samples}}; do
        vestal screenshot - --frames "$TMPDIR/frames.json" --config "$sample/config.json" --data "$sample/data" \
          --at "$(jq -r .at "$sample/sample.json")" 2>&1 > /dev/null | tee "$TMPDIR/log" >&2
        # A failed expression leaves a widget out: that is not a layout to compare.
        if grep -q "diagnostics;" "$TMPDIR/log"; then
          echo "''${sample##*/} at $size has diagnostics. Rendered again:" >&2
          vestal render --config "$sample/config.json" --data "$sample/data" \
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
in
{
  backgrounds = drawing "backgrounds" [ pkgs.imagemagick ] ''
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
  '';

  frames = pkgs.runCommand "vestal-frames" { passthru.drawn = framesDrawn; } ''
    diff -U0 -r ${./frames} ${framesDrawn}
    touch $out
  '';
}
