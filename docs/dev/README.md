# Developing vestal

Notes for working on vestal itself. For configuring it, start with [AGENTS.md](../../AGENTS.md) and [docs/CONFIG.md](../CONFIG.md).

## Build

```sh
swift build                    # debug
swift build -c release         # release
nix build 'path:.#default'     # the package (Vestal.app on macOS, vestal on Linux)
nix build 'path:.#site'        # the website, as static files
nix develop                    # a shell with the toolchain the package uses
```

The code targets Swift 5.10 (`swift-tools-version:5.9`), macOS 14 and up. There are no third-party SwiftPM dependencies, so the Nix build runs offline.

## Tests

The tests are XCTest, in `Tests/VestalCoreTests`. A test that needs an internal of `VestalCore` imports it with `@testable`. What several files share is in `RuntimeSupport.swift` and `Fixture.swift`: look there before writing a helper.

- Linux: `nix develop -c swift test`, or part of it with `--filter ExprTests` or `--filter ExprTests/testName`. A test that compares with a golden file rewrites it with `VESTAL_UPDATE_GOLDENS=1` (the clock line, which the comparison masks, changes with the time zone).
- macOS: `swift test` needs Xcode; the Command Line Tools have no XCTest.
- Web renderer and website: `node --test web/renderer/*.test.mjs site/src/*.test.mjs`. Browser checks are in [web/README.md](../../web/README.md).

`nix flake check` runs all of these, builds the package and the website, and smoke-tests the CLI.

CI (`.github/workflows/ci.yml`) runs `nix flake check` on Linux. On macOS, with Xcode 16.4, it builds the app bundle with `scripts/release-macos.sh build`, runs `bench-render --verify` and `screenshot` on two samples, starts, reloads and quits the app with `scripts/smoke-macos.sh` (which also checks the `system` source against `sysctl`), then runs `swift test`.

## Run it without touching your account

`scripts/sandbox.sh COMMAND` runs a vestal binary of any version, or a script that calls one, with its own home, config, cache and runtime folders, without a display or D-Bus, and with stubs for `claude`, `codex`, `gh` and `playerctl`. The top of the script lists its options.

```sh
scripts/sandbox.sh .build/debug/vestal capabilities
scripts/sandbox.sh --dir /tmp/v --display software bash -c 'vestal daemon & sleep 3; vestal screenshot /tmp/a.png'
```

`--display` starts a private headless sway (Linux). Compare pictures only in `software` mode, with a fixed `--at` and `--background-time`. Take timings only in `gpu` mode, always on the same render node.

## What the hosted Mac can draw

Tried once on GitHub's `macos-15` runner (macOS 15.8, Apple M1 (Virtual), 3 cores) with the app bundle from `scripts/release-macos.sh build`, in [this run](https://github.com/syntheit/vestal/actions/runs/51791495459) of 25 December 2026. CI can rely on all four:

| Tried | Works | Seen |
| --- | --- | --- |
| `bench-render --verify` | yes | Four sample dashboards, 85 to 231 frames each, identical to a fresh render. |
| `screenshot --frames` with a PNG | yes | The same four. Two runs on one machine give the same frames and the same pixels. |
| Metal backgrounds | yes | The aurora and the 11 library backgrounds, all different, none one flat color (238 to 15,787 colors; `none` has 1). `bench-background` runs too. |
| The app's window | yes | Started directly and by `vestal show`: on screen, in a `screencapture`, gone after `vestal hide`. |

- The Metal device is "Apple Paravirtual device", which lacks the Apple 7 GPU family. The screen is 1024x768 at scale 1, so give `--size`.
- `screencapture` needs no permission there, but the app's calendar prompt covers part of the window.
- The window's background did not move between two captures 2 s apart, only the clock did. The reason was not looked into (Reduce Motion may be on), so don't count on the runner to show motion.

## Code layout

| Path | What it holds |
| --- | --- |
| `Sources/VestalCore` | Everything portable (Foundation only): config loading and validation, the jq engine (`Expr`), sources, the render model, the CLI. Builds and tests on Linux. |
| `Sources/VestalMac` | The macOS app: SwiftUI renderer, hotkeys, EventKit, IOKit and CoreAudio bridges. Every file is wrapped in `#if os(macOS)`. |
| `Sources/VestalLinux` | The Linux app: GTK 4 with layer shell. |
| `Sources/CGtk4`, `CSQLite`, `CWaylandCapture` | C modules: GTK headers, the system SQLite (Thunderbird caches), Wayland screen capture for the Linux blurred backdrop. |
| `Sources/vestal` | `main.swift`, the entry point. |
| `web/renderer` | The web renderer used by the site and `vestal gallery`, dependency-free JavaScript. |
| `Resources` | Bundled fonts, Phosphor icons, background shaders, preset samples and starters. |
| `nix` | Package checks, the Home Manager module, the site build and the generators below. |
| `site` | The website; `node site/build.mjs` writes `site/dist`. See [site/README.md](../../site/README.md). |

## Generated files

These are committed. A test fails when one drifts from its source, so rerun the generator after editing the source and never merge them by hand.

| File | Source | Command |
| --- | --- | --- |
| `Sources/VestalCore/Generated/EmbeddedDocs.swift` | `AGENTS.md`, `docs/reference/*.md`, `docs/guide/*.md` | `python3 nix/gen-docs.py` |
| `Sources/VestalCore/Generated/IconMap.swift`, `web/renderer/icons.js` | `Resources/icons/*.css` | `python3 nix/gen-iconmap.py` |
| `Sources/VestalCore/Generated/EmbeddedShaders.swift` | `Resources/shaders` | `python3 nix/gen-shaders.py` |
| `docs/vestal.schema.json` | the widget and source registries | `vestal schema --out docs/vestal.schema.json` |
| `Tests/VestalCoreTests/Fixtures/expr-cases.json` | `expr-cases.txt`, run through the real jq | `scripts/gen-expr-fixtures.py` |

## Benchmarks

Two hidden macOS-only subcommands measure CPU use headlessly (no window opens). They are not in `vestal --help`.

- `vestal bench-render --config <path> --data <dir> [--seconds <n>] [--at <time>] [--size <w>x<h>] [--view <name>] [--poll <n>] [--realtime] [--verify]` runs what a shown dashboard does every second (render the tick, diff, apply the patch, lay out in an offscreen view) and prints CPU time per step. `--verify` also checks that patched layouts match a fresh render and exits 1 when they differ.
- `vestal bench-background [name... | all | burst <name>] [--seconds <n>] [--fps <n>] [--size <w>x<h>] [--scale <x>] [--mode view|texture]` draws backgrounds (default: all, aurora first) and prints the process CPU percentage. `view` drives a real `MTKView`, `texture` encodes into an offscreen texture.

## More

- [expression-engine.md](expression-engine.md): the jq interpreter, its API and how it differs from jq 1.7.1.
- [docs/reference/render-model.md](../reference/render-model.md) and [protocol.md](../reference/protocol.md): the render model the three renderers draw.
