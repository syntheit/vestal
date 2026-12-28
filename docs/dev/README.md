# Developing vestal

Notes for working on vestal itself. For configuring it, start with [AGENTS.md](../../AGENTS.md); `vestal docs config` lists every key.

## Build

```sh
swift build                    # debug
swift build -c release         # release
nix build 'path:.#default'     # the package (Vestal.app on macOS, vestal on Linux)
nix build 'path:.#site'        # the website, as static files
nix develop                    # a shell with the toolchain the package uses
```

The package needs Swift 6.0 or later (`swift-tools-version:6.0`) and is written in Swift 5 language mode. It is built with Swift 6.3.3 (nixpkgs) and 6.1 (Xcode 16.4, macOS CI). It runs on macOS 14 and up. There are no third-party SwiftPM dependencies, so the Nix build runs offline.

## Tests

The tests are XCTest, in `Tests/VestalCoreTests`. A test that needs an internal of `VestalCore` imports it with `@testable`. What several files share is in `RuntimeSupport.swift`, `RenderSupport.swift` and `Fixture.swift`: look there before writing a helper.

- Linux: `nix develop -c swift test`, or part of it with `--filter ExprTests` or `--filter ExprTests/testName`. A test that compares with a golden file rewrites it with `VESTAL_UPDATE_GOLDENS=1`; do that on Linux, whose date texts they hold.
- macOS: `swift test` needs Xcode; the Command Line Tools have no XCTest.
- Web renderer and website: `node --test web/*.test.mjs web/renderer/*.test.mjs site/src/*.test.mjs`. Browser checks are in [web/README.md](../../web/README.md).

Every sample has such a golden, the text tree. It leaves out paddings, backgrounds, click targets and popups, so a refactor of presets or the render engine also runs `scripts/render-snapshots.sh write DIR` before the change and `scripts/render-snapshots.sh compare DIR` after it. For every page of the samples, starters, recipes, examples and frozen 0.5.0 configs that compares the whole render model, what each click and key does, and the popups they open (all but the built-in `alt+i` one).

A change to the checks of `check-config` shows its effects in `Fixtures/check-config.golden.txt`: `CheckConfigCorpusTests` records there what is found, on both platforms, in every sample, starter, recipe, example and frozen config and in about 300 of the frozen ones with a mistake put in.

Configs written for 0.5.0 keep their meaning. `CompatibilityTests` compares what vestal makes of the configs of that version with what 0.5.0 made of them; [its README](../../Tests/VestalCoreTests/Fixtures/compat-0.5.0/README.md) says what may change there. `scripts/compat-0.5.0.sh VESTAL` (Linux) runs a new binary against the 0.5.0 one, headless: the commands of each with the daemon of the other, and each daemon taking over from the other. Run it at the end of each milestone, on a binary built by Nix.

`nix flake check` runs all of these, builds the package and the website, and smoke-tests the CLI.

CI (`.github/workflows/ci.yml`) runs `nix flake check` on Linux. On macOS, with Xcode 16.4, it builds the app bundle with `scripts/release-macos.sh build`, runs `bench-render --verify` on five samples, with rows that come, go and change places, and `bench-render --steps` on the three largest starters, compares pictures with the base of the pull request (below), starts, reloads and quits the app with `scripts/smoke-macos.sh` (which also checks the `system` source against `sysctl`, every sample and starter in the bundle, and that no starter is cut off at 1280x720), then runs `swift test`.

## Checks that draw

On Linux `nix flake check` also draws, in a headless sway with Mesa's software renderer ([nix/tests/drawing.nix](../../nix/tests/drawing.nix)). Run one with `nix build -L .#checks.x86_64-linux.<name>`.

- `backgrounds`: every `theme.background` draws, none is blank and no two are the same. The pictures are in the result.
- `frames`: where every node of the starters and ten samples ends up at 1280x720 and 1920x1080, compared with `nix/tests/frames`. When a change moves something on purpose, copy the new frames over with the command at the top of the file.
- `clicks`: a mouse click opens a link and a key opens another, on a running vestal; a held key acts once unless its action has `"repeat": true`; and a click counts in a view that is shrunk to fit, and when a patch replaces its node before the release. A view that a patch makes too tall must look the same as one that was so from the start. Then it prints how many times vestal calls `gtk_widget_measure` for the first layout and for one patch.
- `steps`: 200 random steps from the models of the full example and the starters, 5 at a time: patches, whole snapshots, and patches that fail and are answered with a snapshot. Then every node's frame and every pixel must equal a fresh render of the last model. It says which step went wrong. `scripts/gtk-steps.mjs` runs it on a debug build and takes a seed for other steps. A change to how the GTK UI applies updates should pass with a few seeds.

The two tools behind `clicks` are in `scripts/gtk-tools`; `nix build .#checks.x86_64-linux.clicks.tools` builds both. The keyboard is nixpkgs' `wtype`: `wtype -s 500 -P o -s 2000 -p o` holds `o` for 2 s (the first wait lets vestal see the new keyboard). For example, with `vestal daemon` shown in `scripts/sandbox.sh --display software --size 1280x720`:

```sh
pointer 1280x720 wait 500 move 640 300 wait 100 down wait 50 up
LD_PRELOAD=$tools/lib/count-measure.so vestal render-file model.json --patch patch.json --interval 3 --exit-after 6
```

On macOS every pull request is compared with its base. `scripts/compare-macos.sh BEFORE AFTER DIR` draws all samples, all backgrounds and a popup (with the default palette and a light one) with both builds on one Mac, at a fixed time, size and scale, and reports nodes that moved by more than 0.01 points and pixels whose channels are off by more than 2 of 255. The job's summary lists what differs; the `macos-pictures` artifact has `after/` and `changes/` (before, after and the changed pixels in red, plus the moved nodes as text). Differences don't fail the job, so say in the pull request which ones you meant. It does fail when the branch can't draw a sample without diagnostics, or when a background is flat or the same as another. A changed sample is drawn by both builds, so it shows no difference.

## Run it without touching your account

`scripts/sandbox.sh COMMAND` runs a vestal binary of any version, or a script that calls one, with its own home, config, cache and runtime folders, without a display or D-Bus, and with stubs for `claude`, `codex`, `gh`, `playerctl` and `notify-send`. The top of the script lists its options.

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

[architecture.md](architecture.md) follows a config through the core to the screen, says what each folder of `VestalCore` holds, and lists the files to touch for a new source, widget, preset or command.

| Path | What it holds |
| --- | --- |
| `Sources/VestalCore` | Everything portable (Foundation only), in folders: the config, the jq engine, sources, the render engine, the CLI. Builds and tests on Linux. |
| `Sources/VestalMac` | The macOS app: SwiftUI renderer, hotkeys, EventKit, IOKit and CoreAudio bridges. Every file is wrapped in `#if os(macOS)`. |
| `Sources/VestalLinux` | The Linux app: GTK 4 with layer shell. |
| `Sources/CGtk4`, `CSQLite`, `CWaylandCapture` | C modules: GTK headers, the system SQLite (Thunderbird caches), Wayland screen capture for the Linux blurred backdrop. |
| `Sources/vestal` | `main.swift`, the entry point. |
| `Sources/vestal-ui` | The GTK program, Linux only. `vestal` replaces itself with it for the dashboard and starts it to draw a screenshot, so commands do not load GTK. It has to be in the same directory. |
| `web/renderer` | The web renderer used by the site, `web/preview.mjs` and `web/build-gallery.mjs`, dependency-free JavaScript. |
| `Resources` | Bundled fonts, Phosphor icons, background shaders, preset samples and starters. |
| `nix` | Package checks, the Home Manager module, the site build and the generators below. |
| `site` | The website; `node site/build.mjs` writes `site/dist`. See [site/README.md](../../site/README.md). |

## Compatibility

People run released versions, so within `version: 1`:

- Every key, value, type, preset, parameter and jq function that shipped keeps working and keeps its meaning. New ones may be added; a new built-in template, function or palette also goes in `Sources/VestalCore/Config/NewerNames.swift`, so that a config's own one of that name keeps winning. Removing one waits for `version: 2`.
- For a rename, the old name keeps working. When both are set the new one wins with a warning, as `children` does over `order`.
- Looks (spacing, sizes, colors, wording) may change, with a line in [CHANGELOG.md](../../CHANGELOG.md).
- A command or a Nix option may go, with a line in the changelog and, for an option, `lib.mkRemovedOptionModule`.

Four fixes to wrong behavior are accepted exceptions, each with a changelog line when it lands: an unset `$env.X` becomes `null`, not an empty string; `^` in a global match or `gsub` matches only at the start of the text; of a key written twice, the last counts; holding a key repeats a `run` action only with `"repeat": true`.

## Not planned

Three things that keep suggesting themselves, and why vestal does without them:

- An MCP server. Every command that produces data takes `--json`, exit codes are fixed and the docs are in the binary, so an agent with a shell would gain nothing, and there would be a second interface to keep equal to the first.
- Plugins as code (JavaScript, WASM, native). Widgets are data that expands into 18 node types drawn by three renderers; a plugin would need a runtime in the resident process and could not draw the same in SwiftUI, GTK and the browser. A `command` source runs any language, and templates make new widgets.
- Installing widgets from an address. A pack can hold `command` sources and `run` actions, so fetching one is fetching programs to run. Share config files with git or Nix, and read what they run with `vestal check-config --commands`.

## Generated files

These are committed. A test fails when one drifts from its source, so rerun the generator after editing the source and never merge them by hand.

| File | Source | Command |
| --- | --- | --- |
| `Sources/VestalCore/Generated/EmbeddedDocs.swift` | `AGENTS.md`, `docs/reference/*.md`, `docs/guide/*.md` | `python3 nix/gen.py` |
| `Sources/VestalCore/Generated/IconMapData.swift` | `Resources/icons/*.css` | `python3 nix/gen.py` |
| `Sources/VestalCore/Generated/EmbeddedShaders.swift` | `Resources/shaders` | `python3 nix/gen.py` |
| `docs/vestal.schema.json` | the widget and source registries | `vestal schema --out docs/vestal.schema.json` |
| `Tests/VestalCoreTests/Fixtures/expr-cases.json` | `expr-cases.txt`, run through the real jq | `scripts/gen-expr-fixtures.py` |
| `nix/tests/frames` | the GTK layout, the samples and starters | see [Checks that draw](#checks-that-draw) |

## Benchmarks

Hidden subcommands (not in `vestal --help`) measure CPU use without showing a window. The last two are macOS-only.

- `vestal bench-tick --data <dir> [--ticks <n>] [--config <path>] [--view <name>] [--at <time>]` prints the CPU time of the engine alone: a whole render, a tick (the next second), the diff into a patch, and the encoded model. Use it for changes to the expression engine or the render pass.
- `vestal bench-render --config <path> --data <dir> [--seconds <n>] [--at <time>] [--size <w>x<h>] [--view <name>] [--poll <n>] [--other <dir>] [--realtime] [--verify]` runs what a shown dashboard does every second (render the tick, diff, apply the patch, lay out in a window that is never shown) and prints CPU time per step. Every `n` ticks it polls all sources, with the same data or, with `--other`, the other folder's and back. `--verify` instead keeps the key help open, checks at every step that nodes that stay keep their views, and after each poll and at the end that the frames and the picture are those of a fresh render, and exits 1 when not. `--steps` instead prints how long a whole model, a popup and a change of page take to be laid out.
- `vestal bench-background [name... | all | burst <name>] [--seconds <n>] [--fps <n>] [--size <w>x<h>] [--scale <x>]` draws backgrounds (default: all, aurora first) in the `MTKView` the dashboard uses and prints the process CPU percentage. `burst` prints the time of one draw instead.

### Baselines (Linux)

`scripts/baseline.sh VESTAL...` measures release builds of vestal side by side: headless and in the GTK UI, shown and hidden, the first show, and the commands. It prints a table with a column per binary: the median of five runs, and the lowest and highest. It needs a graphics card, not a display, and refuses to time the GTK UI when it draws on the CPU, where the aurora hides everything else. Run it on an otherwise idle machine, always on the same render node. A gain counts only when it is larger than the spread. When the machine is busy its clock jumps, and every time with it: compare the counts, the memory and the cycles, which `perf` counts in user space for the daemon and the programs it starts.

On NixOS, measure packages built by Nix, or run `nix develop -c scripts/baseline.sh .build/release/vestal`: outside that shell a `swift build` binary crashes when it formats a time. Keep `TMPDIR` short, because sway's socket is in it and its path has a length limit.

Add a column at the end of each milestone. These two were taken at the same time on a busy machine, whose clock moved between 0.8 and 4 GHz (renderD128, amdgpu), before the script counted cycles. Their times are too rough to judge a gain: take both again with one call on an idle machine before judging M1-17 or M2-06, and until then run the old and the new binary side by side. Before M1-17 is `cleanup` at 43b35be, without M1-01. `bench-tick` for 0.5.0 is 0.5.0 with the command added; its rows were measured separately, the two binaries in turns. For `bench-tick` and the commands (`toggle`, `check-config`, `render`), the value of a run is its lowest.

| | 0.5.0 (70cc196) | Before M1-17 |
| --- | ---: | ---: |
| Headless, shown: CPU, ms per s | 16.6 (8 to 21.2) | 17.3 (8.6 to 22.5) |
| Headless, shown: playerctl started | 20 (20 to 21) | 20 (20 to 21) |
| Headless, shown: wpctl started | 20 (19 to 20) | 19 (19 to 20) |
| Headless, shown: other programs started | 2 (2 to 2) | 2 (2 to 2) |
| `toggle`: CPU, ms | 61 (39 to 264) | 62 (38 to 190) |
| GTK, hidden before the first show: memory, MB | 72 (72 to 72) | 72 (72 to 72) |
| GTK, shown: CPU, ms per s | 76.2 (43.1 to 100.5) | 76.6 (49.1 to 104.4) |
| GTK, shown: playerctl started | 20 (20 to 21) | 20 (20 to 21) |
| GTK, shown: wpctl started | 20 (19 to 20) | 20 (19 to 20) |
| GTK, shown: other programs started | 2 (2 to 2) | 2 (2 to 2) |
| GTK, shown: memory, MB | 180 (180 to 196) | 181 (179 to 196) |
| GTK, hidden again: wakeups per s | 1.06 (1.06 to 1.12) | 1.06 (1.05 to 1.19) |
| First show, empty cache: all data, ms | 1127 (170 to 3061) | 676 (186 to 2423) |
| First show, empty cache: first frame, ms | 1868 (271 to 3013) | 1071 (219 to 2399) |
| First show, empty cache: complete picture, ms | 1868 (271 to 3633) | 1071 (248 to 3153) |
| First show, warm cache: all data, ms | 188 (63 to 1155) | 139 (73 to 348) |
| First show, warm cache: first frame, ms | 1136 (254 to 2396) | 598 (248 to 1404) |
| First show, warm cache: complete picture, ms | 1136 (254 to 2396) | 598 (248 to 1404) |
| `check-config`: CPU, ms | 108 (94 to 186) | 106 (100 to 182) |
| `render`: CPU, ms | 394 (363 to 738) | 419 (379 to 747) |
| `bench-tick`: render, ms | 2.315 (2.059 to 3.584) | 2.242 (2.042 to 3.577) |
| `bench-tick`: tick, ms | 1.031 (0.619 to 3.45) | 1.072 (0.704 to 3.568) |
| `bench-tick`: patch, ms | 0.039 (0.022 to 0.124) | 0.04 (0.027 to 0.133) |
| `bench-tick`: encode, ms | 1.604 (0.825 to 4.801) | 1.71 (0.91 to 4.873) |

## More

- [architecture.md](architecture.md): the way from config file to screen, and where to add things.
- [expression-engine.md](expression-engine.md): the jq interpreter, its API and how it differs from jq 1.7.1.
- [docs/reference/render-model.md](../reference/render-model.md) and [protocol.md](../reference/protocol.md): the render model the three renderers draw.
