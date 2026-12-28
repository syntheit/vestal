# The vestal command

Every command below runs headlessly, on macOS and Linux, unless noted. Those that produce data take `--json`. `vestal <command> --help` (or `vestal help <command>`) prints a command's arguments.

## Exit codes

The same for every command:

| Code | Meaning |
|---|---|
| 0 | Success. Warnings may have been printed. |
| 1 | Runtime failure: the config is missing, unreadable or not JSON (`vestal: <file>: <problem>`; a command that reads the file itself never uses the built-in defaults instead; `sources` and `fetch` show what a running instance uses, and `vestal status` says when that is the defaults), a fetch failed, or no instance runs where one is required. |
| 2 | Usage error. |
| 3 | The config or expression has errors (`check-config`, `eval`, `render --strict`, `screenshot --strict`; with `check-config --strict`, warnings too). |
| 4 | Not found: an unknown source, view, docs topic or icon. A did-you-mean goes to stderr. |
| 5 | Not supported here, such as `screenshot` with no way to draw. |

With `--json`, a usage or lookup error (exit 2 or 4) goes to stderr as `{"error": {"code": "...", "message": "...", "suggestion": "..."}}`; `suggestion` is the closest name, when there is one. `eval` is the exception: with `--json` an unknown source or a failed expression is on stdout (below).

An option's value follows it or an `=`: `--view main`, `--view=main`. A mistyped option gets a did-you-mean. `--` ends the options: `vestal check-config -- --odd-name.json` reads that file.

## Common options

- `--config <path>` reads another config than the one vestal loads (`-` reads stdin, where supported). A config other than the running instance's is a draft.
- `$VESTAL_CONFIG` names your own config, never a draft. When the running instance loaded another file, `sources`, `fetch`, `render`, `eval` and `screenshot` don't ask it.
- `--at <time>` freezes `now`: epoch seconds or ISO 8601 (`2026-09-27T14:03:00Z`).
- `TZ` and `VESTAL_LOCALE` (such as `en_US`) fix the time zone and locale, for reproducible output. With `VESTAL_LOCALE`, `render`, `eval` and `screenshot` don't ask the running instance. It answers in its own time zone: with `TZ` add `--cached`, `--fetch` or `--data`.

For `render`, `eval`, `explain` and `screenshot`, data comes from:

| Mode | Option | |
|---|---|---|
| auto | (default) | The running instance's data when the config is its own (`explain` never asks it, but reads the cache it keeps); else the disk cache when the source's definition matches; else fetched now. |
| cached | `--cached` | The disk cache only; missing sources are not loaded. It is kept by source name, so the data may come from an older definition or from another config's source of that name. |
| fetch | `--fetch` | Fetch every source needed, now, in this process. |
| fixtures | `--data <dir>` | `<dir>/<source>.json` (`.txt` for `parse: "raw"`; an inline source may be named after its source template or its type; `<source>.error` for a failed fetch). Nothing is fetched. A folder that doesn't exist is an error (exit 1). |

What is fetched is what the render read and has no data for. The render is then done again, as a source inside another one's widget only turns up once that one has loaded: at most four times, all within `--timeout` (10 s). A running instance answers from its data; the command has it fetch what was missing, then asks again. With `--no-network` it doesn't. A source that still has no data is named on stderr with the reason, or with the fixture file that is missing (`vestal: hn: no fixture (hn.json)`); the exit code stays the same.

A draft makes HTTP requests and reads files, but its `command` sources and `command` secrets stay "not loaded" unless you pass `--allow-commands`. `--no-network` skips HTTP too. Actions never run from `render`, `eval` or `check-config`.

## The running instance

| Command | |
|---|---|
| `vestal` | Start the dashboard and show it, or show the instance that runs already. |
| `vestal daemon` | Start hidden (the launch agent and the systemd service run this). If an instance of this build runs, exit 0; one of another build is asked to quit and replaced. On Linux, with no display to connect to it exits 1 (the service restarts it). |
| `vestal --headless`, `vestal daemon --headless` | The same without a UI (also `VESTAL_HEADLESS=1`): sources, these commands and stats; show and hide only change the state it reports. |
| `vestal daemon --draft` | The same for a draft of `$VESTAL_CONFIG`, as `vestal-preview` starts it. No program of the config's runs: `command` and `flake` sources, `command` secrets, `claude`, `codex` and `media` stay without data. A click or key only changes the view or opens a popup, no picture is fetched, nothing is notified, and no fetched data or timer is kept. `http`, `calendar` and `file` sources work, with their secrets. |
| `vestal show [view]`, `vestal toggle [view]` | Show, or show or hide, the dashboard; start vestal if needed (on Linux as the systemd user service `vestal.service` when there is one, it answers within a few seconds and `$VESTAL_CONFIG` is unset, so also after a crash). `show` opens `view`, or `defaultView` without one (also when the dashboard is shown on another view). `toggle view` hides the dashboard when it is shown on that view, and otherwise shows that view. `view` must be a view of the running instance, or of the config when vestal has to start (exit 4 otherwise). |
| `vestal press <key>` | Send a key to the running dashboard, as if typed on it (`h`, `2`, `tab`, `shift+tab`, `alt+i`, `escape`). Exit 1 when none runs, it is hidden, or the key is not bound to anything there. |
| `vestal login-item on\|off\|status` | macOS, from `Vestal.app` (DMG or Homebrew): register or remove a login item that runs `vestal daemon` (hidden), through SMAppService; `status` prints `login-item: on`, `off` or that macOS waits for approval in System Settings. Off until turned on; independent of the Nix launch agent. Exit 1 from a bare executable and on Linux. |
| `vestal hide`, `vestal reload`, `vestal quit` | Tell the running instance. Exit 1 when none runs; they never start one. |
| `vestal status [--json]` | The running instance: pid, build, config file, warnings, each source's age and last error, and this machine's stats. |
| `vestal subscribe [--view <name>] [--while-hidden] [--role ui\|observer\|control] [--control] [--minor <n>] [--input]` | Print the live render-model stream (`vestal docs protocol`) until the instance hangs up or Ctrl-C; `--input` forwards JSON commands typed on stdin. Exit 1 when none runs. |

## Looking at the machine and the data

`vestal-preview <draft.json> [--port <n>] [--allow-commands]`

Linux: shows a draft in a browser, also on a server without a display, and follows the file as you edit it. It prints `http://127.0.0.1:<port>/<token>/` (any free port without `--port`) and serves that until Ctrl-C; from another machine, forward the port with `ssh -L 8000:127.0.0.1:<port>` and open the address with port 8000. It is a Node script and needs `node` on `PATH`; in the source tree it is `web/preview.mjs`. The draft runs in an instance of its own, `vestal daemon --draft` (above), with its own folders, so your vestal and its cache are left alone. After each change it prints what `check-config` finds, the programs the draft names, and the hosts it contacts with the secrets and the sources' data that each can get; the page lists the findings and the programs that did not run. A draft that can't be read leaves the last one on the page. `--allow-commands` runs everything as your own dashboard does, clicks included, and lists what clicks contact too; programs get the preview's own runtime, cache and temporary folders (`XDG_RUNTIME_DIR`, `XDG_CACHE_HOME`, `TMPDIR`). The page draws no pictures, and its text and layout can differ by a pixel or so from the real ones. On macOS use `vestal screenshot`.

`vestal capabilities [--json] [--config <path>]`

What this machine supports: the OS; for each built-in source type (`system`, `media`, `calendar`, `claude`, `codex`, and `audio`) its backend, whether it works here, and why not (for example `playerctl` missing, the players it sees, EventKit access, `ics` configured); the icon fonts found; screenshot support; whether a global hotkey works (macOS) or must be bound in the compositor (Linux); every program the config can run (as `check-config --commands` lists them), found or missing on `PATH`; and for each secret whether its file can be read, its variable is set in this shell or its program is found, and the sources that use it. A secret's value is never shown. A calendar source is not `ok` when a file or directory named in its `ics` can't be read. Exit 0.

`vestal sources [--json] [--config <path>]`

Every source (named, built-in, inline and the `host:<name>` of a `systemHealth` host) with its type, refresh, `when`, age, status and what reads it, in every view (widgets with their popups, keys, `enabled` expressions, the background). It asks the running instance, else reads the disk cache (status `cache`).

`vestal fetch <name> [--config <path>] [--raw] [--shape] [--json] [--cached] [--local] [--timeout <duration>] [--allow-commands] [--no-network]`

Fetches a source now and prints its data, after `transform`, as pretty JSON with sorted keys and whole numbers above 2^53 rounded, as widgets see them. It asks the running instance when there is one; `--local` fetches in this process (a draft always does). `--raw`: the data before `transform`, with whole numbers exact. `--cached`: the last data, without fetching; the cache is kept by source name, so it may come from an older definition or another config. `--shape`: an outline of every path with its type and a sample value (`--shape --json`: `[{"path", "types", "nullable", "count", "sample"}]`). `--timeout`: how long the source may take (30 s); the running instance stops at 5 minutes. Exit 1 when the fetch fails (the error, with secrets scrubbed, on stderr), 4 for an unknown source.

## Writing a config

`vestal check-config [path|-] [--config <path>] [--json] [--strict] [--platform macos|linux|all] [--commands]`

Checks a config file (default: the one vestal loads; `-` reads stdin) after merging, template expansion and the legacy adapter: unknown keys, types, sources, templates, views, widgets, colors and icons (each with a did-you-mean), type mismatches, bad durations and keys, key conflicts, sources, views and media commands that an action names, template definitions and parameters, the items of presets' lists, expressions that don't compile (with the position), unknown functions and variables, `sf:` icons outside `platform.macos`, literal-looking tokens. It prints `<file>: ok`, or one line per finding with its JSON path, and under it a line with the RFC 6901 pointer into your file, the line and column, and a did-you-mean. Exit 0 when the file is usable (warnings included), 1 when it can't be read or parsed, 2 for bad usage, 3 with error findings or, with `--strict`, any warning.

- `--json`: `{"file", "status", "counts": {"error", "warning", "info"}, "diagnostics": [...]}`. Each diagnostic has `severity`, `code`, `pointer`, `layer` (`user`, `platform.macos`, `platform.linux` or `defaults`), `message`, and where they apply `suggestion` (the best) and `suggestions` (up to 3), `expected` and `found`, `line` and `column`, `exprOffset`, and `platform` (for a finding only the other OS's block causes).
- `--platform macos|linux`: check as that OS loads the file. The default, `all`, checks this OS and also the other OS's block.
- `--commands`: list what the config can run, read and contact, wherever it is written: in a source, widget, view, key, template, preset or popup. Nothing is run, read or asked for it, text is given as written (holes are never evaluated), and no secret's value is shown. Exit 0. Three lists, each entry with where it is defined (`pointer`, `layer`) and what triggers it. A source runs `shown or hidden`, `while the dashboard is shown`, `when an action refreshes it` (no widget reads it, a `refresh` or `refreshAfter` names it), or only `when something reads it` (nothing in the config does now):
  - Programs (`commands` in the JSON): `command` and `flake` sources, `command` secrets, `run` actions, what `systemHealth` runs for its hosts, and what the built-in sources start when something can show them: `claude` and `codex`, on Linux `wpctl` (`system`), `playerctl` (`media`) and `notify-send` (`timer`, and `calendar` with `remind`), on macOS `security` (Claude Code's login) and `osascript` (the same notifications, where Vestal can't show notifications of its own). With the environment keys it adds, the argv, and whether the program is on this machine's `PATH`.
  - Files (`files`): what `file` and `calendar` sources, `file` secrets and pictures read, what a link opens, and the files `toggleTodo` and `toggleHabit` change.
  - Addresses (`addresses`): what `http`, `calendar`, `claude` and `flake` sources and `request` actions ask, and the addresses of pictures, of the `artmesh` background and of links. With the host (`null` when the config's own text does not settle it: a hole may hold it, or programs read the address differently, as with a `\` before the first `/`), the secrets and environment variables that are sent there (`secrets`, `env`), and the sources whose data the address can hold (`dataFrom`, printed as `can send data from source notes`).

  A template can make a new popup at every click, without end. When there are too many to follow, the output starts with `INCOMPLETE`, and `incomplete` in the JSON (else empty) has the pointers of the widgets, views or keys that open them.

  The lists show what vestal can see. They are no proof that a config is safe: they don't say what a listed program does, where a server redirects to, that the `optimistic` of a `run` or `request` action can copy the data of one source into another, or which programs the actions `open`, `copy`, `media` and `audio` use (`xdg-open`, `wl-copy`, `playerctl` and `wpctl` on Linux). Read a config from a stranger too.

Severities: error (that part won't work; the rest still runs), warning (ignored or defaulted), info (advice, such as `legacy` notes about linked widgets).

`vestal print-config [path|-] [--config <path>] [--origins | --expanded | --templates]`

The effective config: all layers merged, as pretty JSON with sorted keys. `--origins` prints each value as `pointer  value  layer`, showing which layer won. `--expanded` shows the config after template expansion and the legacy adapter, which is how you learn what a preset becomes. `--templates` prints every template, built-ins included.

`vestal schema [--config <path>] [--out <file>]`

The JSON Schema (draft 2020-12, `$id` `urn:vestal:config:1`) of the config. Every key has a description, its default, examples and `x-vestal-kind` (`expr`, `text` or `literal`). Widgets and sources are a `oneOf` on `type`. The keys that types share are written once, in `widgetCommon` and `sourceCommon`, and each type refers to them with `$ref`. `--config` adds that config's own templates as types. `--out` writes it to a file.

`vestal eval <expr> [--source <name> | --input <file|-> | --null-input | -n] [--template] [--config <path>] [--var <name>=<json>]... [--at <time>] [--cached|--fetch|--data <dir>] [--allow-commands] [--no-network] [--json] [--follow [--every <duration>]]`

Evaluates a jq expression exactly as a widget would: the vestal functions, the config's `functions`, `$sources`, `$history`, `$meta`, `$tz`, `now`. `.` is the source's data (`--source`), a file (`--input`), or `null` (`--null-input`, `-n`). Prints each output as compact JSON on its own line. `--template` reads the argument as a text field with `{{ }}` holes and prints the string. `--var` binds `$name`. `--json`: `{"ok": true, "outputs": [...]}` or `{"ok": false, "error": {"kind", "code", "message", "offset", "suggestion"}}`. A source it reads that has no data gives `null`, with the reason on stderr (`vestal: zpool: not loaded (draft: pass --allow-commands)`), or with `--json` in a `warnings` list; the exit code stays the same. Exit 3 for a compile or runtime error (with a caret under the position), 4 for an unknown source.

`--follow` stays running until Ctrl-C and prints the outputs again each time they change, for a status bar or a script. It asks the running vestal every 5 s, or `--every` (at least `1s`), waits for it when it isn't running, and goes on after a restart. It reads only the data that vestal has: how fresh a value is depends on the source's `refresh`. A source with `when: visible`, such as the built-in `system`, is fetched only while the dashboard is shown, and `--follow` says so on stderr. To follow it at all times, define a copy of your own with `"when": "always"`:

```json
{ "sources": { "stats": { "type": "system", "when": "always", "refresh": "5s" } } }
```

A built-in source that no view uses, such as `weather` after you took its widget out, isn't refreshed either, and there is no note about that: define a copy of it too.

A Waybar module with the CPU from `stats`, and a `class` for its color in Waybar's `style.css`:

```jsonc
"custom/cpu": {
  "exec": "vestal eval '.cpu.percent | {text: \"CPU \\(round)%\", class: step([[0, \"good\"], [70, \"warn\"], [90, \"bad\"]])}' --source stats --follow",
  "return-type": "json",
  "restart-interval": 10
}
```

With `--template` instead of an object, and without `return-type`, the module is only a text. An error while the value is computed goes to stderr and the last line stays (with `--json` it is printed as a line, like any other answer); a mistake in the expression or an unknown source ends the command at the start, as without `--follow`. `--input`, `--var`, `--config`, `--at` and the data options don't go with it.

## Seeing the result

`vestal render [path|-] [--config <path>] [--format tree|json|text] [--json] [--view <name>] [--cached|--fetch|--data <dir>] [--at <time>] [--press <key>]... [--strict] [--allow-commands] [--no-network] [--timeout <duration>] [--record <dir>]`

Builds the render model and prints it. `tree` (the default): an indented outline with node ids, the texts as shown and the style fields; the cheapest way to see what is on screen. `json` (or `--json`): the snapshot message (`vestal docs render-model`). `text`: a rough picture. `--press` presses keys first, in order: opening popups and switching views, never running commands. `tree` ends with a line for each widget left out because its source has no data (`hidden: main/news, source hn: no data yet`), then `diagnostics: N` and the diagnostics; `text` has both on stderr, and `json` has `hidden`, a list of `{"id", "source", "reason"}`, besides the snapshot's own `diagnostics`. A widget hidden by its `when` is not listed, and `hidden` ones don't count for `--strict`. `--strict` exits 3 when there are diagnostics or config errors; an unknown view exits 4.

`--record <dir>` also keeps the data as fixtures for `--data`. It fetches every source the render reads, in this process, and writes them as they were before `transform`, with each failed fetch's error and the recorded histories. `<dir>` must not exist yet; only you can open it (0700, files 0600). The values of the config's `secrets` are replaced by `<secret>`, but the files hold your real data: read them before you share them. It ends with the `--data` and `--at` that render the same again; a history's samples come back evenly spaced.

`vestal explain <node id or widget key> [--view <name>] [--press <key>]... [--json] [--config <path>] [--cached|--fetch|--data <dir>] [--at <time>] [--allow-commands] [--no-network] [--timeout <duration>]`

Everything about one widget, for "why is it missing or wrong": its template chain, source (name and `$meta`), `input`, each `vars` value, the `when` result, the widget as rendered (with `--json` also as written, its templates expanded), what it depends on (sources, `now`), its key and action, and its diagnostics, all as in the render. The widget may be anywhere in the view; when it is drawn several times (in a list's rows), this is the first and `places` says how many. For one that isn't drawn, `stopped at` says why: no data, its `when`, the hidden widget it is in, or the views that do have it. A node id (a list row, or one from `render`) explains that node and the innermost widget around it. An unknown view exits 4.

## Keys

`vestal press <key> --dry-run [--json] [--view <name>] [--press <key>]... [--config <path>|-] [--cached|--fetch|--data <dir>] [--at <time>] [--allow-commands] [--no-network] [--timeout <duration>]`

Says what a key is bound to and what it would do, without running anything and without an instance: the binding's level (`reserved`, `popup`, `widget` with its node id, `view`, `global`, `view-key`, `tab`, `page`, `select` for `up`, `down` and `enter`, `help` for `?`), the action as written, and each effect (`run [argv]…`, `open <url>`, `copy "…"`, `refresh …`, `media …`, `audio …`, `hide the dashboard`, `show view …`, `select <node id>`, `open a popup`). `--press` presses keys first (open a popup, switch views). `command` sources don't run either, not even with `--allow-commands`. Exit 1 when the key is unbound.

`vestal screenshot <out.png|-> [--view <name>] [--press <key>]... [--config <path>|-] [--cached|--fetch|--data <dir>] [--at <time>] [--size <w>x<h>] [--scale <n>] [--background solid|transparent] [--background-time <seconds>] [--frames <file.json>] [--json] [--strict] [--allow-commands] [--no-network] [--timeout <duration>]`

The same render as `vestal render`, drawn by the dashboard's own renderer. macOS: offscreen with the SwiftUI renderer, into a PNG. It needs no window, no running instance and no screen-recording permission, and shows nothing. The data is `vestal render`'s. The desktop blur can't be captured: the background is the palette's `bg`, or transparent; the aurora (the default `theme.background`) and a background of the library (`mesh`, `sky`, ...) are drawn over it, frozen at `--background-time` seconds (default 14), with `sky` at the hour of `--at`. When that background can't be drawn (no Metal), the command fails; `--background transparent` leaves it out. `--size` defaults to the main screen in points, `--scale` to 2. `--frames` also writes every node's frame with `clipped` and `truncated` flags (`-` as the PNG path writes only the frames). It prints the path, or with `--json` `{"path", "width", "height", "scale", "clipped", "truncated"}`. Linux: the same, drawn offscreen by the GTK UI: by the running dashboard when one answers (from any shell, SSH included; while it is hidden nothing appears on screen, and while it is shown the model is drawn in place for a moment, without the desktop behind it), else by this process, which needs a Wayland session (exit 5 without one) and shows nothing either: its window is transparent, takes no clicks and, on a compositor with layer-shell, no keyboard. Either way it draws the screen as it is, so `--size`, `--scale` and `--background` are macOS-only (exit 2) and the reported size is the PNG's in pixels (scale 1). With the same `--data`, `--at` and `--background-time`, the PNG is the same every time.

`vestal gallery [--out <dir>] [--only <name>...] [--scale <n>] [--samples <dir>] [--json]`

Draws every sample (`vestal docs samples`) as `vestal screenshot` would, from the sample's own config and data at its time, in UTC: `<dir>/<name>.png` (default `<dir>` is `vestal-gallery`, `--scale` 2; macOS-only, exit 2 on Linux), `index.json` (each sample's metadata, image, and counts of config errors, diagnostics, clipped and truncated nodes) and `README.md`. Where nothing can be drawn (Linux without Wayland) the samples are still checked and `index.json` has `"image": null`; exit 0. Exit 1 when a sample has config errors or diagnostics, 4 for an unknown name. See `vestal docs samples`.

## Starting a config

`vestal init [--starter <id>] [--list] [--print] [--force] [--path <file>] [--starters <dir>]`

Writes a starter dashboard's config (`vestal docs starters`) to the config path: `$VESTAL_CONFIG`, else `$XDG_CONFIG_HOME/vestal/config.json`, else `~/.config/vestal/config.json`; `--path` names another file. Without `--starter` it writes `default`. A running vestal switches to it at once, unless you gave `--path`. It prints what you must provide (a login, coordinates, a token) and how to edit the result with your agent (`vestal docs agents`). `--list` prints each starter's id, title and pitch; `--print` prints the config and writes nothing. `--starters` reads the starters from another folder. An existing file is not replaced unless `--force`, which first copies it to `<file>.bak-<timestamp>`. A config that is a link into `/nix/store` is never touched: `init` prints `programs.vestal.starter = "<id>";` instead. Exit 4 for an unknown starter (with a did-you-mean), 1 when it refuses or can't write.

## Documentation

`vestal docs [topic] [--list] [--json] [--search <text>] [--legacy]`

The documentation built into the binary. With no topic, a short index; start with `vestal docs agents`. `--list` lists the topics and topic families (`widget/<type>`, `source/<type>`, `preset/<name>`, `recipe/<name>`) with their members. A member's bare name is enough: `vestal docs headlines` prints `preset/headlines`, a preset before a widget type, a source type or a recipe, and ends with the others of that name. `--search` finds lines in all topics and exits 4 when there are none, `--json` gives any of these as data, and for a preset its JSON too, as `template` and, for `theme.density` `"compact"`, `compact`. `--legacy` adds the legacy helpers to `functions`. An unknown topic exits 4 with a suggestion.

`vestal icons [query] [--limit <n>] [--json]`

Searches the bundled icon set (Phosphor, `regular` and `fill`): `name  weights  code point`. A query lists at most 50 matches unless `--limit <n>` says otherwise (`--limit 0`: all); with no query, every icon. An unknown name exits 4. See `vestal docs icons`.

## Other

| Command | |
|---|---|
| `vestal claude-statusline [--then <command...>]` | Retired: prints a notice. With `--then` it runs that command in its place, for a Claude Code `statusLine` that still chains one. See `vestal docs ai-usage`. |
| `vestal version` | The version and build. |
| `vestal help [command]` | The commands, or the arguments of one. |
