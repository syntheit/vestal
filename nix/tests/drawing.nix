# Checks that draw with the GTK UI, in a headless sway with Mesa's software
# renderer (scripts/sandbox.sh --display software).
#   backgrounds  every `theme.background` draws a picture of its own
{ pkgs, vestal }:

let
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
}
