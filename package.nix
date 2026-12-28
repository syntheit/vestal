# The vestal package, built with SwiftPM (nixpkgs' `swiftpm` setup hook runs
# `swift build -c release`). flake.nix calls this with callPackage.
#
# darwin: $out/Applications/Vestal.app, plus $out/bin/vestal for the CLI.
# Linux: $out/bin/vestal, the CLI, which starts the GTK 4 UI,
# $out/libexec/vestal/vestal-ui. The wrapper of vestal puts wpctl (WirePlumber),
# playerctl and notify-send (libnotify) on PATH, after the caller's own, for
# the volume, the media player and the timer's notifications. The UI's fonts
# (Geist, Geist Mono, Phosphor) are installed in
# $out/share/vestal/{fonts,icons}, where the binaries look for them.
# $out/bin/vestal-preview is web/preview.mjs.
{
  lib,
  stdenv,
  # Linux: SwiftPM compiles C targets (CWaylandCapture) with $CC and clang's
  # flags, so the build needs clang, as nixpkgs' own SwiftPM packages use.
  clangStdenv,
  swift,
  swiftpm,
  swiftPackages,
  makeBinaryWrapper,
  replaceVars,
  callPackage,
  pkg-config,
  # libsqlite3 and its header, for reading Thunderbird's calendar caches.
  sqlite,
  geist-font,
  # Linux runtime tools: `wpctl get-volume`, `playerctl` and `notify-send`.
  wireplumber,
  playerctl,
  libnotify,
  # Linux: the time zone data the patched Foundation falls back to.
  tzdata,
  patchelf,
  # Short commit hash shown in the info popup (BuildInfo.commit).
  commit ? "dev",
}:

let
  # The version lives in one place: BuildInfo.version.
  version =
    let
      m = builtins.match ''.*static let version[^"]*"([^"]+)".*'' (
        builtins.readFile ./Sources/VestalCore/BuildInfo.swift
      );
    in
    if m == null then throw "package.nix: no BuildInfo.version found" else builtins.head m;

  # The Linux UI's libraries as one pkg-config module. The icon fonts (both
  # UIs) are vendored in Resources/icons (Phosphor, see the README there).
  gtkPkgConfig = callPackage ./nix/gtk-pkgconfig.nix { };

  # Linux: Swift's Foundation reads time zones only from its compile-time
  # TZDIR, /usr/share/zoneinfo/, which NixOS doesn't have. Two libraries:
  # - swift-foundation (FoundationEssentials) has TimeZone itself. It finds
  #   zones in ICU's data, but names TimeZone.current only from an
  #   /etc/localtime link into TZDIR, so on NixOS it is GMT.
  # - swift-corelibs-foundation (CoreFoundation) backs NSTimeZone and the
  #   formatters: DateFormatter or ISO8601DateFormatter with a named zone
  #   traps when CFTimeZone can't read that zone's file.
  # These builds pick the directory at run time ($TZDIR, /usr/share/zoneinfo,
  # NixOS's /etc/zoneinfo, then this tzdata) and name the local zone from the
  # /etc/localtime link wherever it points. vestal runs against them (postFixup).
  swiftFoundation = swiftPackages.swift-foundation.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./nix/swift-foundation-tzdir.patch ];
    postPatch = (old.postPatch or "") + ''
      substituteInPlace Sources/FoundationEssentials/TimeZone/TimeZone.swift \
        --replace-fail '@tzdir@' '${tzdata}/share/zoneinfo/'
    '';
  });
  # Built against the patched swift-foundation, so its own RUNPATH loads that one too.
  foundation =
    (swiftPackages.swift-corelibs-foundation.override { swift-foundation = swiftFoundation; })
    .overrideAttrs
      (old: {
        # nixpkgs since November 2026 carries a TZDIR patch for the same lines.
        # This one replaces it: it also falls back to the tzdata it was built
        # with, and names the zone from any /zoneinfo/ link.
        patches =
          lib.filter (p: !(lib.hasInfix "Read-TZDIR" (baseNameOf (toString p)))) (old.patches or [ ])
          ++ [ ./nix/foundation-tzdir.patch ];
        postPatch = (old.postPatch or "") + ''
          substituteInPlace Sources/CoreFoundation/CFTimeZone.c \
            --replace-fail '@tzdir@' '${tzdata}/share/zoneinfo/'
        '';
      });
  # The RUNPATH entries the swap replaces: the libraries' directories in
  # nixpkgs' builds, and in the patched ones.
  stockFoundationLibs = [
    "${swiftPackages.swift-foundation}/lib"
    "${swiftPackages.swift-corelibs-foundation}/lib"
  ];
  foundationLibs = [
    "${swiftFoundation}/lib"
    "${foundation}/lib"
  ];

  # Contents/Info.plist of Vestal.app; scripts/release-macos.sh fills in the same file.
  infoPlist = replaceVars ./packaging/macos/Info.plist { VERSION = version; };
in
(if stdenv.hostPlatform.isLinux then clangStdenv else stdenv).mkDerivation {
  pname = "vestal";
  inherit version;

  # Only what SwiftPM reads and the draft preview, so editing docs doesn't
  # trigger a rebuild.
  # Package.swift declares the test target, and SwiftPM refuses the package
  # without its directory even when it builds no tests.
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./Package.swift
      ./Sources
      ./Tests
      ./Resources/icons/Phosphor.ttf
      ./Resources/icons/Phosphor-Fill.ttf
      ./Resources/icons/LICENSE
      ./Resources/fonts
      ./Resources/samples
      ./Resources/starters
      ./Resources/shaders
      ./web/preview.mjs
      ./web/samples.mjs
      (lib.fileset.fileFilter (file: file.hasExt "js") ./web/renderer)
    ];
  };

  nativeBuildInputs = [
    swift
    swiftpm
    makeBinaryWrapper
  ]
  ++ lib.optionals stdenv.hostPlatform.isLinux [
    pkg-config
    patchelf
  ];

  buildInputs = [
    sqlite
  ]
  ++ lib.optionals stdenv.hostPlatform.isLinux [ gtkPkgConfig ];

  # SwiftPM compiles and runs Package.swift, which on Linux needs libdispatch
  # on the library path (nixpkgs' own swift-format does the same).
  env.LD_LIBRARY_PATH = lib.optionalString stdenv.hostPlatform.isLinux (
    lib.makeLibraryPath [ swiftPackages.swift-corelibs-libdispatch ]
  );

  # Stamp the commit into BuildInfo. The full literal assignment is replaced
  # so the word "dev" anywhere else in the file (comments etc.) is untouched.
  postPatch = ''
    substituteInPlace Sources/VestalCore/BuildInfo.swift \
      --replace-fail 'let commit  = "dev"' 'let commit  = "${commit}"'
  '';

  # SwiftPM writes caches under $HOME. Without a sandbox, HOME is
  # /homeless-shelter, which must not exist (Nix refuses to build once it
  # does) and cannot be created on macOS.
  preConfigure = ''
    export HOME="$TMPDIR"
  '';

  # On darwin, bin/vestal is a compiled wrapper that execs the bundle's
  # executable by its absolute path, not a symlink to it. macOS finds a
  # process's bundle (Bundle.main, and so the Info.plist and the TCC identity
  # for calendar and Apple Events access) from the path it was exec'd with,
  # which for a symlink on PATH is the symlink's own path outside the bundle.
  # The wrapper also passes the bundle path as argv[0], so relaunching self
  # from argv[0] starts the bundle too.
  installPhase = ''
    runHook preInstall
  ''
  + (
    if stdenv.hostPlatform.isDarwin then
      ''
        app="$out/Applications/Vestal.app"
        install -Dm755 "$(swiftpmBinPath)/vestal" "$app/Contents/MacOS/vestal"
        install -Dm644 ${infoPlist} "$app/Contents/Info.plist"
        printf 'APPL????' > "$app/Contents/PkgInfo"
        # The Phosphor icon fonts, for icons without an SF Symbol; the app
        # registers them with CoreText at launch (VestalMac/Render/RenderIcons.swift).
        install -Dm644 Resources/icons/Phosphor.ttf "$app/Contents/Resources/Fonts/Phosphor.ttf"
        install -Dm644 Resources/icons/Phosphor-Fill.ttf "$app/Contents/Resources/Fonts/Phosphor-Fill.ttf"
        install -Dm644 Resources/icons/LICENSE "$app/Contents/Resources/Fonts/LICENSE-Phosphor"
        # The typefaces (theme.typeface), one directory per family with its license.
        cp -r Resources/fonts/. "$app/Contents/Resources/Fonts/"
        # The sample of every preset, which `vestal gallery` draws.
        cp -r Resources/samples "$app/Contents/Resources/samples"
        cp -r Resources/starters "$app/Contents/Resources/starters"
        # The background shaders (GLSL), embedded in the binary too.
        cp -r Resources/shaders "$app/Contents/Resources/shaders"
        makeBinaryWrapper "$app/Contents/MacOS/vestal" "$out/bin/vestal"
      ''
    else
      # --suffix: a wpctl, playerctl or notify-send the user has on PATH comes first.
      ''
        # `vestal` looks for vestal-ui in its own directory.
        install -Dm755 -t "$out/libexec/vestal" "$(swiftpmBinPath)/vestal" "$(swiftpmBinPath)/vestal-ui"
        mkdir -p "$out/share/vestal/fonts" "$out/share/vestal/icons"
        ln -s ${geist-font}/share/fonts/opentype "$out/share/vestal/fonts/geist"
        # The other typefaces (theme.typeface), a directory per family with its
        # license. Geist and Geist Mono come from nixpkgs above.
        for family in Resources/fonts/*/; do
          case "$(basename "$family")" in geist|geist-mono) continue ;; esac
          cp -r "$family" "$out/share/vestal/fonts/"
        done
        install -m644 Resources/icons/Phosphor.ttf Resources/icons/Phosphor-Fill.ttf Resources/icons/LICENSE \
          "$out/share/vestal/icons/"
        # The sample of every preset, which `vestal gallery` draws.
        cp -r Resources/samples "$out/share/vestal/samples"
        cp -r Resources/starters "$out/share/vestal/starters"
        # The background shaders (GLSL), embedded in the binary too.
        cp -r Resources/shaders "$out/share/vestal/shaders"
        # The draft preview, which runs on the user's own node, with the two
        # typefaces under the names that the web renderer asks for.
        mkdir -p "$out/share/vestal/web/fonts" "$out/bin"
        cp -r web/. "$out/share/vestal/web/"
        cp -r Resources/fonts/geist Resources/fonts/geist-mono "$out/share/vestal/web/fonts/"
        ln -s ../share/vestal/web/preview.mjs "$out/bin/vestal-preview"
        makeBinaryWrapper "$out/libexec/vestal/vestal" "$out/bin/vestal" \
          --suffix PATH : ${
            lib.makeBinPath [
              wireplumber
              playerctl
              libnotify
            ]
          }
      ''
  )
  + ''
    runHook postInstall
  '';

  # Linux: load Foundation from the time-zone-patched builds (same sources,
  # same ABI) instead of nixpkgs' ones. After the fixup phase, which shrinks
  # the RUNPATH; fails if a stock entry isn't there to replace.
  postFixup = lib.optionalString stdenv.hostPlatform.isLinux (
    ''
      swap() {
        case ":$rpath:" in
          *":$1:"*) ;;
          *) echo "vestal: $bin's RUNPATH has no $1: $rpath" >&2; exit 1 ;;
        esac
        rpath=":$rpath:"
        rpath=''${rpath//":$1:"/":$2:"}
        rpath=''${rpath#:}
        rpath=''${rpath%:}
      }
      for bin in "$out"/libexec/vestal/*; do
        rpath=$(patchelf --print-rpath "$bin")
    ''
    + lib.concatStrings (
      lib.zipListsWith (stock: patched: ''
        swap ${stock} ${patched}
      '') stockFoundationLibs foundationLibs
    )
    + ''
        patchelf --set-rpath "$rpath" "$bin"
      done
    ''
  );

  passthru = {
    inherit infoPlist;
    # Linux: the Foundation vestal runs against (see `foundation` above),
    # and the library directories of both patched builds.
    foundation = if stdenv.hostPlatform.isLinux then foundation else null;
    foundationLibs = lib.optionals stdenv.hostPlatform.isLinux foundationLibs;
    # Whether `vestal daemon` runs on this platform; the Home Manager module
    # only installs a login service when it does.
    supportsDaemon = true;
  };

  meta = {
    description = "Keypress-toggled full-screen dashboard overlay";
    homepage = "https://github.com/syntheit/vestal";
    platforms = [
      "aarch64-darwin"
      "aarch64-linux"
      "x86_64-linux"
    ];
    mainProgram = "vestal";
  };
}
