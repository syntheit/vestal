# Presets

The presets are templates that ship with vestal, written in the same config language as yours (`vestal docs templates`). Use them like any widget type. `vestal docs preset/<name>` prints one's parameters and full JSON, which is also the best way to learn how to build something similar: copy it into your `templates` under a new name and change it. With `theme.density` `"compact"` most presets use a denser body with the same parameters; the page shows that one too.

Every preset ships a sample (its config and data, drawn by `vestal gallery`): `vestal docs samples`, and `docs/reference/samples.md` for the format. A new preset must ship one.

A preset can't be edited in place: a template of your own with a preset's name is an error unless it sets `"override": true`, which replaces the preset whole (a preset that came after 0.5.0 gives way without it).

## Options they share

- `title` draws a header with a rule over the preset, as a [`section`](#section) around it would, and hides with it: `{"type": "watchlist", "title": "Stocks"}`. It is text and can read the preset's data (`"Reviews ({{ length }})"`). Exceptions: on `containers`, `title` is the label before its badges, and `clock` has none. `agendaList`, `systemHealth`, `keyValueList` and `weatherCard` have a title by default; `"title": ""` leaves the header of any other preset out.
- `refresh` is how often a preset asks the source it brings: `{"type": "headlines", "refresh": "1h"}`. `headlines`, `cryptoTicker`, `watchlist`, `homeAssistant`, `containers`, `tailnet`, `backups`, `reviewQueue`, `ciStatus`, `commitActivity`, `flakeInputs`, `todoFile`, `habits`, `topProcesses`, `media` and `nowPlaying` take it. It does nothing for a source of your own (`source`), which has its own `refresh`; `check-config` warns about that on `headlines`, `cryptoTicker` and `watchlist`, as about `coins` and `symbols`.
- `source` replaces the source a preset reads. `uptimeMonitors` and `transfers` bring none, so they need it.
- `limit` is how many rows to show, and `tz` an IANA time zone, wherever a preset has them. The older names `maxEvents` (`agendaList`), `count` (`topProcesses`) and `zone` (`worldClocks`, `clockAnalog`, and the `analog` widget) keep working; with both, `limit` and `tz` win.

## General-purpose

### `section`

A titled block: the title in upper case (size 11, bold, `dim`, tracking 1.5) followed by a thin rule, then `children`. It fills the width. When none of its children is drawn, because their data has not arrived for example, the title is hidden too; a `section` written without `children` is a title by itself.

```json
{ "type": "section", "title": "Disks", "source": "system", "children": [
  { "type": "list", "items": ".disks", "row": { "type": "text", "text": "{{ .mount }} {{ .percent | round }}%" } }
] }
```

### `stat`

A label, a big value, and an optional delta: `▲` or `▼` colored by `trend` (`up-good`: up is `good`; `up-bad`: up is `bad`; `none`). `size` is `sm` (value 14), `md` (24) or `lg` (36). `value` and `delta` are expressions; `format`, `prefix` and `suffix` work as on `text`.

```json
{ "type": "stat", "source": "system", "label": "Memory", "value": ".memory.percent", "format": "percent", "size": "lg" }
```

### `badge`

A small pill: `text` (size 10, semibold) in `color`, on `color` at 15%, with an optional `icon`.

```json
{ "type": "badge", "text": "HN", "color": "orange" }
```

## System

Widgets over the detail fields of the `system` source (`vestal docs source/system`), and `problems`. All but `topProcesses` and `problems` take `source` (default `system`: any source in the `system` shape, such as a named copy or a remote host mapped to it) and hide themselves when the machine can't give their data.

### `cpuCores`

One column per logical core, 0 to 100, labeled `P1`..`P4` (performance) and `E1`..`E6` (efficiency); cores at or above `warn` are `warn`-colored, the rest `cyan` (performance) or `teal` (efficiency). Beside them: the CPU total, the load averages, and the layout with the CPU temperature (`4P + 6E · 61°`). Where the OS doesn't tell the kinds, the columns are numbered and the layout reads `16 cores`.

| Parameter | Default | |
|---|---|---|
| `source` | `system` | |
| `warn` | `70` | The percentage from which a core is drawn in `warn`. |

```json
{ "type": "cpuCores" }
```

```nix
programs.vestal.settings.views.main.children = [ { type = "cpuCores"; warn = 80; } ];
```

### `memoryBreakdown`

"In use / total" (everything but free: the cache counts as in use because the bar shows it apart), the memory pressure state as a badge (`normal`, `warning`, `critical`; hidden where unknown), and a bar split into App, Wired, Compressed, Cached and Free with a legend of their sizes. Linux maps the same five parts (`vestal docs source/system`).

| Parameter | Default | |
|---|---|---|
| `source` | `system` | |

```json
{ "type": "memoryBreakdown" }
```

```nix
programs.vestal.settings.views.main.children = [ { type = "memoryBreakdown"; } ];
```

### `diskBreakdown`

Every volume the source lists (its `disks`, `["/"]` by default): the first with its name, "used / total" and a bar, the others as one row each with a bar colored `good`, `warn` from 80% and `bad` from 95%. With `usage` naming a `diskUsage` source, the first volume's bar is split by those categories and an "Other" part for the rest, with a legend; until that source has data, and without `usage`, it is one bar. List more volumes with `disks` on the `system` source.

| Parameter | Default | |
|---|---|---|
| `source` | `system` | A `system` source; its `disks` are drawn. |
| `usage` | none | A `diskUsage` source (or any source giving `[{label, bytes}]`). |

```json
{
  "sources": {
    "system": { "type": "system", "disks": ["/", "/Volumes/Media"] },
    "usage": { "type": "diskUsage", "paths": [ { "label": "Developer", "path": "~/Developer" }, { "label": "Nix store", "path": "/nix" } ] }
  },
  "widgets": { "disks": { "type": "diskBreakdown", "usage": "usage" } }
}
```

```nix
programs.vestal.settings = {
  sources.usage = { type = "diskUsage"; paths = [ { label = "Developer"; path = "~/Developer"; } ]; };
  views.main.children = [ { type = "diskBreakdown"; usage = "usage"; } ];
};
```

### `networkRates`

Download and upload: the rate with its unit (`4.8 MB/s`) and a sparkline of the last `samples` (one every 3 seconds, kept across restarts), then a line with today's totals (`today 18.2 GB down, 1.4 GB up`), the interface's name when the source names exactly one `interfaces`, and the history's length (`last 3m`, right for a source that refreshes at least every 3 seconds, as `system` does). The histories record on the source, which samples only while the dashboard is shown.

| Parameter | Default | |
|---|---|---|
| `source` | `system` | |
| `samples` | `60` | Samples kept per sparkline, at most 10000 (20 per minute). `minutes`, which only changed the label, is accepted and ignored. |

```json
{ "type": "networkRates" }
```

```nix
programs.vestal.settings.views.main.children = [ { type = "networkRates"; samples = 200; } ];
```

### `topProcesses`

The busiest processes by CPU: name, CPU in percent of one core (`warn`-colored from `warn`), resident memory and a bar. It reads its own `system` source with `processes` set to `limit`, so no process is read for configs that don't place it. Linux shows every process but kernel threads; macOS shows the current user's processes only (system daemons are not visible). The first reading after a start ranks by memory: CPU needs two.

| Parameter | Default | |
|---|---|---|
| `limit` | `5` | Processes shown, at most 20. |
| `warn` | `70` | The CPU percentage from which a row is `warn`-colored. |

```json
{ "type": "topProcesses", "limit": 8 }
```

```nix
programs.vestal.settings.views.main.children = [ { type = "topProcesses"; limit = 8; } ];
```

### `batteryPower`

A ring with the charge and "On battery", "Charging" or "Plugged in" under it; the time left (`5h 12m left`, from the OS or computed from the energy and the power); the power draw in watts with a sparkline of its last 10 minutes; and `health 91% · 212 cycles · 31°`. Parts the machine doesn't report are left out; hidden without a battery.

| Parameter | Default | |
|---|---|---|
| `source` | `system` | |
| `samples` | `60` | Power samples kept (one every 10 seconds). |

```json
{ "type": "batteryPower" }
```

```nix
programs.vestal.settings.views.main.children = [ { type = "batteryPower"; } ];
```

### `problems`

The sources that fail, one per row: its name, the reason, and the age of the data still shown when that is a minute or more. A widget without data is hidden, so this is where you see that it is broken and not empty. It lists only sources that something on your dashboard can read, on any view, and never makes vestal fetch one. Hidden when all is well.

The default dashboard and the first or main page of every starter end with it, as the widget `sourceProblems`; `"widgets": {"sourceProblems": null}` removes it. In a view with its own `children`, add `"sourceProblems"` at the end. `alt+i` shows the same rows.

| Parameter | Default | |
|---|---|---|
| `limit` | `5` | At most this many sources; the rest are counted. |

```json
{ "type": "problems" }
```

```nix
programs.vestal.settings.views.main.children = [ "clock" "agenda" "sourceProblems" ];
```

## Developer widgets

Four presets for a developer's day. `reviewQueue`, `ciStatus` and `flakeInputs` with `behind` talk to GitHub through the `github` source template (`vestal docs source/github`) with one token for all of them: the `github` secret, which is `gh auth token` (log in once with `gh auth login`) until your config defines a secret of that name:

```json
{ "secrets": { "github": { "env": "GITHUB_TOKEN" } } }
```

They run only while the dashboard is shown, and hide until their first answer arrives or when it fails (`vestal sources` shows why). Each reads one source; give a widget your own `source` (a name) to feed it the data shape described under it. Under Home Manager, add what they run to `programs.vestal.extraPackages` (`pkgs.gh`, `pkgs.git`, `pkgs.nix`); `vestal check-config --commands` lists the programs.

### `reviewQueue`

Pull requests waiting on your review, newest first, one row each: a state icon (`accent` waiting, `warn` changes requested, `good` approved, `dim` a draft), `repo#number`, the title, `+additions` and `−deletions`, `@author` and the age (`2h`, `5d`), then a summary badge (`4 waiting on you`) with the age of the oldest. With none, a green tick and "No reviews waiting on you". A row's key (1 to 9) or a click opens the pull request. One GraphQL request per refresh.

| Parameter | Default | |
|---|---|---|
| `search` | `is:pr is:open review-requested:@me archived:false` | A GitHub issue search; every pull request it finds is listed (add `-draft:true` to skip drafts, or `team-review-requested:org/team`). |
| `limit` | `5` | Rows shown (the summary counts all that were found, up to 30). |
| `refresh` | `5m` | |
| `numberKeys` | `true` | Keys `1` to `9` open the rows' pull requests. They win over a page's `key`: set `false` where `1`, `2` and `3` change pages, as the `developer` and `agentops` starters do. |

The source's data: a list of `{repo, nameWithOwner, number, title, url, additions, deletions, author, created (epoch seconds), draft, state}` where `state` is `review`, `changes`, `approved` or `draft`.

```json
{ "type": "reviewQueue", "limit": 6 }
```

```nix
programs.vestal.settings.widgets.reviews = { type = "reviewQueue"; limit = 6; };
programs.vestal.extraPackages = [ pkgs.gh ];
```

### `ciStatus`

The latest GitHub Actions results per repository and branch: a state icon (`check-circle` green, `x-circle` red, `circle-notch` yellow while running, `minus-circle` for canceled), the repository, the branch, the last `runs` results as small cells (older ones half as strong, the newest full), and how long the newest took (`4m 12s`, `running 2m`). A row opens the repository's Actions page for that branch.

One GraphQL request per refresh covers every repository: it reads each branch's last 30 commits and the check suites GitHub Actions ran for them. A commit is one cell: running when any of its suites is still running, failed when one failed or timed out, canceled when one was canceled, else passed; commits no workflow ran for (skipped suites, path filters) have no cell. So a cell is a commit's result rather than a single workflow run, and the duration spans the commit's suites. Use a `repos` entry per branch you care about.

| Parameter | Default | |
|---|---|---|
| `repos` | required | `["owner/name", "owner/name@branch"]`: a repository on its default branch, or on the branch after the first `@`. An entry that is not `owner/name` is skipped. |
| `runs` | `12` | Cells per repository, at most 30. |
| `refresh` | `5m` | |

The source's data: a list, in `repos` order, of `{repo, nameWithOwner, branch, url, runs (oldest first: success, failure, running, cancelled), state (the newest, none or unavailable), started, finished (epoch seconds)}`. A repository or branch that GitHub can't find, or that the token may not read, is `unavailable`: its row says `not found or no access`.

```json
{ "type": "ciStatus", "repos": ["acme/api", "acme/web", "acme/infra@update-flake"] }
```

```nix
programs.vestal.settings.widgets.ci = { type = "ciStatus"; repos = [ "acme/api" "acme/infra@update-flake" ]; };
```

### `commitActivity`

Commits per day across your repositories, as GitHub draws its contribution graph: a column per week (the last one the current week), a row per weekday from Sunday, `weeks` columns of cells in five shades of green, then `1,284 commits in 30 weeks`, the current streak (`9d`; a day without a commit yet today does not break it) and a legend.

It runs `git log --branches --since=<weeks>.weeks --format=%cs --author=<email>` in each directory of `paths` and counts the lines per day (`sort | uniq -c`), through `sh -c` with the script fixed and the paths, the author and the period passed as arguments (so nothing you configure is ever interpreted as shell). The author is each repository's own `git config user.email` unless you set `author`; a repository with neither, or that is not a repository, adds nothing. One source for all repositories because a template can't loop over a list of sources; the loop is the fixed script's. It needs `sh`, `git`, `sort` and `uniq` on the daemon's `PATH`. Commits count on any local branch, once each per repository.

| Parameter | Default | |
|---|---|---|
| `paths` | required | Repository directories; `~/` expands. |
| `weeks` | `30` | Columns of the grid. |
| `author` | none | A `git log --author` pattern (a regular expression: `me@example.com\|me@work.example`), for every repository. |
| `levels` | `[1, 3, 6, 10]` | Commits in a day from which a cell takes the 1st, 2nd, 3rd and 4th shade; a day with none is empty. |
| `cell`, `gap` | `10`, `3` | Cell size and spacing, in points. |
| `refresh` | `10m` | |

The source's data: `{"days": {"<days since 1970-01-01>": commits}}`, from lines of a count and a date (`3 2026-09-27`); a date alone counts one commit.

```json
{ "type": "commitActivity", "paths": ["~/code/api", "~/code/web", "~/config"], "weeks": 30 }
```

```nix
programs.vestal.settings.widgets.commits = { type = "commitActivity"; paths = [ "~/code/api" "~/config" ]; };
programs.vestal.extraPackages = [ pkgs.git ];
```

### `flakeInputs`

How old each locked input of a Nix flake is, oldest first, as a table: the input, the age of its lock (`19d`; green under `fresh` days, then neutral, yellow from `warn`, red from `bad`) and, with `behind: true`, how far its branch has moved on (`412 commits`, `up to date`, a dash for what can't be asked: inputs not on GitHub, or pinned to a revision). Above it: the flake's path, a badge (`3 updates` with `behind`, else `2 old`) and when it was checked.

The locks come from `nix flake metadata --json` (the `flake` source, `vestal docs source/flake`), which reads the lock file and fetches nothing. `behind` adds one GitHub GraphQL request per refresh for all GitHub inputs, comparing each locked revision with the branch the flake follows (or the default branch). It is off by default because it needs the token; without a token the table still shows the lock ages. It uses GraphQL's `compare` field, the same comparison as GitHub's REST compare endpoint, so one request covers every input and the answer is a few bytes instead of a list of commits.

| Parameter | Default | |
|---|---|---|
| `path` | required | The flake's directory or reference; `~/` expands. |
| `behind` | `false` | Also ask GitHub how many commits each GitHub input is behind. |
| `fresh`, `warn`, `bad` | `3`, `14`, `30` | Days: the lock age colors. |
| `sort` | `age` | `age` (oldest lock first) or `name`. |
| `limit` | `8` | Rows shown. |
| `refresh` | `1h` | |

```json
{ "type": "flakeInputs", "path": "~/config", "behind": true }
```

```nix
programs.vestal.settings.widgets.flake = { type = "flakeInputs"; path = "~/config"; behind = true; };
programs.vestal.extraPackages = [ pkgs.nix pkgs.gh ];
```

## The original widgets

These are the original widget types, kept as presets with their names, parameters and meaning (`vestal docs config`, Older configs). They set the space before them: 28 points before `systemBar` and `claudeUsage`, 24 before the ones with a title, 20 before `media`, 14 before `aiUsage`, none before `clock`; `spaceBefore` on the widget changes it.

### `clock`

The local time (size 56, ultralight, mono), the date, and `worldClocks` under them: `[{"label": "NYC", "tz": "America/New_York"}]`. A world clock in the local zone, or with an unknown zone, is skipped. Times are 24-hour on every system (`13:46:38`); `hour12: true` shows `1:46:38 PM`, and `hour12: "auto"` follows the system's 12 or 24 hour setting (macOS: the user's time format; Linux: `LC_ALL`, `LC_TIME` or `LANG`). A top-level `"hour12"` with one of these values sets it for every preset here, those without an `hour12` of their own too; `true` or `false` on a widget wins over it. The date follows the locale.

`face` picks the look. The text faces (`mono` through `breathe`) are built from `text`, `row`, `stack`, `list`, `progress` and `icon`. Each shows the world clocks and sets its time in the `display` font role (`vestal docs styling`): the theme's `display` family (a `typeface` or `theme.fonts.display`) when it sets one, else the face's own, which ships with vestal. `theme.density: "compact"` draws every face, about two thirds the size (flip on smaller tiles, analog and ring about 120 points across), with the date and up to three world clocks on one line; `worldStyle: "chips"` draws a plain row there.

| `face` | Looks like | Own family (point size) | Parameters it reads |
|---|---|---|---|
| `mono` | Today's clock: time with seconds, the date, world clocks. The default. | the `mono` role (56) | `seconds`, `date`, `size`, `hour12` |
| `thin` | Hairline hours and minutes, the date in spaced capitals. | Inter Tight 100 (168) | `seconds`, `date`, `size`, `hour12` |
| `stacked` | Hours over minutes, the minutes in `minutesColor`; weekday, date, a seconds bar and a column of world clocks beside. | Space Grotesk 300 (128) | `minutesColor`, `secondsBar`, `date`, `size`, `hour12` |
| `serif` | A magazine time; `date: "words"` writes the date out; world cities set like a byline. | Instrument Serif (136) | `date`, `seconds`, `size`, `hour12` |
| `condensed` | Tall narrow numerals with the seconds beside them; the date line in tracked capitals with the ISO week. | Big Shoulders Display 200 (212) | `seconds`, `date`, `size`, `hour12` |
| `rounded` | Light rounded numerals, seconds small and gray; `worldStyle: "chips"` makes world clocks pills with a sun or moon. | Nunito 300 (108) | `seconds`, `worldStyle`, `date`, `size`, `hour12` |
| `breathe` | Hours and minutes with a colon that fades over four seconds. | Manrope 200 (132) | `colon`, `seconds`, `date`, `size`, `hour12` |

```json
{ "type": "clock", "face": "serif", "date": "words", "hour12": "auto",
  "worldClocks": [ { "label": "NYC", "tz": "America/New_York" }, { "label": "TYO", "tz": "Asia/Tokyo" } ] }
```

The breathing colon steps its opacity once a second (the dashboard redraws each second while a clock shows), which approximates a fade without an animation in the render model. Italic is not part of the render model, so the `serif` face's am and pm are lower-case roman.

The drawn faces (`analog`, `flip`, `ring`, `matrix`) are the same `face` parameter, registered like the others but drawn by the UIs from the `clockAnalog`, `clockFlip`, `clockRing` and `clockMatrix` widgets below; `seconds` takes `true` or `false` on the text faces and `flip`, and `false`, `"step"` or `"sweep"` on `analog`, `hour12` takes `"auto"` on all. The drawn faces, each with the world clocks under it:

| `face` | Parameters | |
|---|---|---|
| `analog` | `size` (236, or 260 with ticks), `ticks` (`none`; `hours`, `minutes`), `seconds` (`false`; `"step"`, `"sweep"`), `dateWindow` (false), `numerals` (false), `subdials` (`"none"`; `"worldClocks"`) | A round dial the UI draws and runs ([`analog`](widgets.md)), with the date under it (in a window at three o'clock with `dateWindow`). `subdials: "worldClocks"` replaces the row of world times with a small dial per world clock (64 points, twelve dots), filled light by day and dark by night there, with the city, its time and the offset from here (`+9h · night`): `{"face": "analog", "subdials": "worldClocks", "worldClocks": [{"label": "NYC", "tz": "America/New_York"}, {"label": "TYO", "tz": "Asia/Tokyo"}]}`. Quiet: `{"face": "analog"}`. With a sweeping seconds hand: `{"face": "analog", "size": 260, "ticks": "minutes", "seconds": "sweep", "dateWindow": true}`. |
| `flip` | `size` (90), `seconds` (false: seconds on small tiles) | Split-flap tiles ([`flip`](widgets.md)) that fold when a digit changes, with the date and, with `hour12`, an AM or PM tag under them. |
| `ring` | `size` (272), `span` (`"day"`; `"work"` is 09:00 to 18:00, or `["09:00", "18:00"]`) | The time inside a ring that fills across the span, with 24 marks, four hour labels and a dot on the end ([`gauge`](widgets.md)), and under the time the share of the span gone and what is left. |
| `matrix` | `cells` (`"dots"`; `"segments"`), `color` (`cyan`), `size` (84, the height of a dot matrix), `seconds` (true), `hour12`, `date` | A 5 by 7 dot grid per digit, or slanted seven-segment digits, drawn by the UI ([`matrix`](widgets.md)) with every unlit cell faintly visible like a real panel; the date in spaced mono capitals under it, with an AM or PM tag in `color` for `hour12`. It needs no font. `{"face": "matrix", "cells": "dots", "color": "cyan"}`. |

```json
{ "type": "clock", "face": "ring", "span": "work", "worldClocks": [{ "label": "NYC", "tz": "America/New_York" }] }
```

### `systemBar`

A row of this machine's stats from the `system` source. `show` lists the items left to right: `uptime`, `disk` (used and total space of the first of the source's `disks`), `battery`, `cpu`, `memory`, `temperature` (of the CPU; hidden without a sensor), `claudeUsage`, `codexUsage`, `network`, `privacy` (absent or empty: `uptime`, `disk`, `battery`, `claudeUsage`, `network` and `privacy`; `privacy` only shows when it is configured). `privacy` is `{"command": [argv], "stateFile": "path"}`: a microphone and camera toggle drawn at the right end, green while the state file exists, which runs the command on click. It needs both keys. `p` does the same, for the first system bar of the default view; `privacyKey` gives another bar's toggle a key. `claudeSource` and `codexSource` name the sources of the Claude and Codex usage items. `trailing` is a list of extra widgets drawn at the right end after the privacy toggle, each with its own `source`, `action` and `key`. A toggle for one microphone (Linux, with a script of your own that prints its state as JSON and switches it):

```json
{
  "sources": {
    "mic": { "type": "command", "argv": ["usb-toggle", "mic", "waybar"], "refresh": "2s", "when": "visible" }
  },
  "widgets": {
    "systemBar": {
      "type": "systemBar",
      "trailing": [
        { "type": "icon", "source": "mic", "when": ".class != null", "size": 11, "weight": "fill",
          "name": { "expr": "if .class == \"on\" then \"microphone\" else \"microphone-slash\" end" },
          "color": { "expr": "if .class == \"on\" then \"bad\" else \"good\" end" },
          "action": { "run": ["sudo", "-n", "usb-toggle", "mic", "toggle"],
                      "optimistic": ". + {class: (if .class == \"on\" then \"off\" else \"on\" end)}" },
          "key": "ctrl+m" }
      ]
    }
  }
}
```

### `media`

What a music player is playing, with play/pause (click the icon) and the output volume (click to mute). `player` (default `auto`: on Linux the first MPRIS player that plays, a browser too; on macOS Spotify, then Music) and `hideWhenOff` (default `true`; with `false` the row stays while nothing is loaded, with the player's name or `Nothing playing`). The type `spotify` is this one with `player` `Spotify`. For player names on Linux, see `vestal docs source/media`.

### `agendaList`

The next `limit` (5) events of `source` (a `calendar` source, or any source with the same event list) under `title` (`Today`), with 24-hour start times (`hour12: true` for `1:46 PM`, by default the config's). The first timed event shows how soon it starts, in `warn` within 15 minutes. When the source reads more than one day (`"days": 2` on a `calendar` source), each later day starts with a small heading: `Tomorrow`, then the weekday and date. A long title is cut, on one line. Hidden when there are no events left.

### `systemHealth`

Hosts under `title` (`Systems`), each a row with CPU and RAM bars, temperature and uptime. `hosts`: `{"name", "url"}` for a remote host polled through `provider` (default `foyer`), `{"source": "local"}` for this machine, or `{"name", "source": "<a source>"}` whose data is a foyer health payload (`vestal docs config` lists a host's keys). A name listed twice, in one widget or two, shows the first entry's data. Each row gets a key (`key`, or the first free letter of its name, never `p` or `i`) that opens the host's detail popup (`hostDetail`), as does a click. The hosts that name a `key` get theirs first. An offline host, whose latest poll failed, shows a red dot.

### `keyValueList`

Labeled values picked out of JSON sources with dot paths: `items` of `{label, source, match, pick | picks, format}`, where `format` takes the same names as on `text` (`vestal docs functions`). `match` picks an element of a list: `{ "label": "Card", "match": { "kind": "card" }, "picks": { "buy": "bid", "sell": "ask" }, "format": "int" }` shows `bid / ask` of the first one whose `kind` is `card`. New configs: use `keyValue`, whose values are jq.

### `weatherCard`

Current weather from `source` with dot paths in `fields` (`location`, `region`, `condition`, `temp`, `sunrise`, `sunset`). Without `fields` it reads the JSON of wttr.in; with them it shows those you give and no others. Hidden when none of the paths leads to anything. `units` (`metric` or `imperial`) only picks the °C or °F suffix: for Fahrenheit from wttr.in also set `"temp": ".current_condition[0].temp_F"`.

### `claudeUsage`

The Claude plan's usage as a status row: `session% / weekly%` from the `claude` source (`–` for a window it doesn't report; only `weekly%` on a plan without a 5-hour window). `path`, `fiveHourLimit` and `weeklyLimit` are accepted and ignored.

### `aiUsage`

Claude and Codex plan usage in one row: each service's 5-hour and weekly windows as small bars with their percentage, each followed by when it resets (`in 4h`), all on one line. A bar turns red from 90%. `show` (default `["claude", "codex"]`) picks the services and their order; `claudeSource` and `codexSource` (defaults `claude`, `codex`) what they read. A service whose source has no data yet is left out, and so is a 5-hour window the plan doesn't have (higher Claude Max tiers, some Codex plans). See `vestal docs ai-usage`.

### `worldClocks`

Cities side by side: the time there, a sun or moon for day (07:00 to 19:00) or night, the offset from here (`+5h`, `−3h`, `local`) and `· working` in green while it is working hours in that city. `cities` is `[{label, tz}]` with IANA zones (a zone that isn't known is skipped, a label repeated shows once); the default is San Francisco, New York, London and Tokyo. The zones come from the system's time zone database, on Linux too (the Nix build points Foundation at tzdata).

| Parameter | Default | |
|---|---|---|
| `cities` | four cities | `[{label, tz}]`. |
| `workHours` | `[9, 18]` | The city's own hours that count as working. |
| `columns` | `4` | Cities per row. |
| `hour12` | the config's | 12-hour times with AM/PM. |

```json
{ "type": "worldClocks", "cities": [{ "label": "Lisbon", "tz": "Europe/Lisbon" }, { "label": "Sydney", "tz": "Australia/Sydney" }], "workHours": [8, 17], "columns": 2 }
```

Under Home Manager: `programs.vestal.settings.widgets.world = { type = "worldClocks"; cities = [ { label = "Lisbon"; tz = "Europe/Lisbon"; } ]; };`

### `sunMoon`

The sun's place on today's arc (a line from sunrise to sunset, a dot where the sun is now, drawn only while it is up), sunrise and sunset under it, `sets in 1h 22m` (or `rises in`), the day's length with its change from yesterday (`day 11h 57m · −2m 30s/day`), and the moon: a drawn disc lit on the side its phase says, its name, how much is lit and `full in 4d` (`new in` while it wanes). All of it is computed offline by the [`astro` source](sources.md) from a latitude and a longitude, so it needs no network. In polar day or night the arc and the times are left out.

| Parameter | Default | |
|---|---|---|
| `source` | `"astro"` | An `astro` source. |
| `hour12` | the config's | 12-hour sunrise and sunset. |

```json
{
  "sources": { "astro": { "type": "astro", "latitude": 38.72, "longitude": -9.14 } },
  "widgets": { "sky": { "type": "sunMoon" } }
}
```

Under Home Manager: `programs.vestal.settings.sources.astro = { type = "astro"; latitude = 38.72; longitude = -9.14; };` and `programs.vestal.settings.widgets.sky.type = "sunMoon";`.

### `countdowns`

Days until the dates you care about, soonest first, each with how much of the wait has passed. `items` is `[{title, date, since?, color?}]` with dates as `2026-12-24`: the number of days from today (local date) is shown large, then the title and a thin bar of the time passed since `since`. Without `since` there is no bar. A date in the past is left out. The color is automatic (`warn` within 14 days, `accent` within 60, else plain), or `color` on the item.

| Parameter | Default | |
|---|---|---|
| `items` | `[]` | `[{title, date, since?, color?}]`. |
| `limit` | `6` | At most this many. |

```json
{ "type": "countdowns", "items": [
  { "title": "Trip", "date": "2026-12-24", "since": "2026-10-01" },
  { "title": "Lease ends", "date": "2027-04-30" }
] }
```

Under Home Manager: `programs.vestal.settings.widgets.dates = { type = "countdowns"; items = [ { title = "Trip"; date = "2026-12-24"; since = "2026-10-01"; } ]; };`

### `forecast`

Twelve hours of temperature as bars (hour labels under them, blue where the rain chance is 40% or more), a row of rain-chance marks under those, the current temperature with `Rain from 19:00` (nothing when the data has no rain chances), and the next five days as low-to-high range bars with the weather's icon. The data is the `openMeteo` source template (below): Open-Meteo is free and needs no key.

| Parameter | Default | |
|---|---|---|
| `source` | `"forecast"` | An `openMeteo` source. |
| `hours` | `12` | Hours of bars. |
| `days` | `5` | Days of range bars, today first. |

```json
{
  "sources": { "forecast": { "type": "openMeteo", "latitude": 38.72, "longitude": -9.14, "units": "metric" } },
  "widgets": { "outlook": { "type": "forecast" } }
}
```

Under Home Manager: `programs.vestal.settings.sources.forecast = { type = "openMeteo"; latitude = 38.72; longitude = -9.14; };` and `programs.vestal.settings.widgets.outlook.type = "forecast";`.

### `aiPlan`

Claude and Codex plan windows, one full-width bar each: the label (`5 hours`, `Week`, and a `<model> week` for each of Claude's per-model windows), the percentage and when it resets (`resets 19:20` within a day, else `resets Wed`). The weekly bars carry a white tick where usage would be at an even pace through the week: the elapsed share of the window, found from `resetsAt` (the windows are 5 hours and 7 days long). A bar turns red from 90%. A plan badge follows the service's name when known: Codex says its plan; Claude's usage endpoint doesn't, so set `claudePlan`. A service with no data yet is left out; without any, so is the line about the tick. See `vestal docs ai-usage`.

| Parameter | Default | |
|---|---|---|
| `show` | `["claude", "codex"]` | Which services, in order. |
| `claudeSource`, `codexSource` | `"claude"`, `"codex"` | What each reads. |
| `claudePlan`, `codexPlan` | none | The badge text (`"Max"`); Codex's default is what the app server reports. |
| `hint` | `true` | The line explaining the tick. |
| `hour12` | the config's | 12-hour reset times. |

```json
{ "type": "aiPlan", "claudePlan": "Max" }
```

Under Home Manager: `programs.vestal.settings.widgets.plan = { type = "aiPlan"; claudePlan = "Max"; };`

## Homelab

Widgets for a home server or a few machines. Each reads a source (a "data pack", described under [Sources](#sources) below) and turns it into rows with the same look as the rest of the dashboard. A widget whose data has not arrived stays hidden, so a machine without Docker or Tailscale shows nothing where they would be; `vestal capabilities` lists the programs a config runs that are not on `PATH`, and `vestal sources` shows each source's last error.

### `containers`

The containers of a Docker or Podman host: a badge for how many are running, unhealthy and exited (red when one exited with an error), then a row each with the name, the state (`up 12d`, `exited (1) 2h ago`, colored by health), CPU and memory. It runs `docker ps -a --format json` every 15 seconds while the dashboard is shown, and `docker stats --no-stream --format json` for the last two columns (`stats: false` skips it; a stopped container shows `–`). When `limit` cuts the list, failed, unhealthy and restarting containers are kept first and `+ N more` says how many are not shown. Podman needs `program: "podman"` and nothing else.

| Key | Type | Default | |
|---|---|---|---|
| `title` | string | none | A label before the badges, such as the host's name. |
| `program` | string | `docker` | `docker`, `podman` or the path of either. |
| `host` | string | none | Another machine: a Docker host URL such as `ssh://nas`, set as `DOCKER_HOST` (and `CONTAINER_HOST` for Podman) in the program's environment. No shell is involved, and ssh needs a key that works without a prompt. Default: this machine. |
| `stats` | boolean | `true` | The CPU and memory columns. |
| `limit` | integer | `10` | Rows shown. |

```json
{ "type": "containers", "title": "nas", "host": "ssh://nas", "limit": 8 }
```

```nix
programs.vestal.settings.widgets.containers = { type = "containers"; title = "nas"; host = "ssh://nas"; };
programs.vestal.extraPackages = [ pkgs.docker-client ];
```

### `tailnet`

Your Tailscale devices from `tailscale status --json`: a dot (green online, dim offline), the name, the Tailscale IPv4 address and a status (`this device`, `active`, `idle 14m` since the last traffic, `last seen 26d`), with badges for the roles: `exit node` (the device offers to be one; `exit node in use` when you route through it), `subnet` (it advertises subnet routes) and `key expired`. This device comes first, then the online ones, then the offline ones (dimmed), each group by name. As in `tailscale status`, Mullvad's exit nodes are left out unless one is in use. When Tailscale is stopped, logged out or waiting for approval the widget says so.

| Key | Type | Default | |
|---|---|---|---|
| `program` | string | `tailscale` | The CLI. With the macOS app and no CLI installed: `/Applications/Tailscale.app/Contents/MacOS/Tailscale`. |
| `showOffline` | boolean | `true` | List devices that are offline. |
| `limit` | integer | `12` | Devices shown. |

```json
{ "type": "tailnet", "showOffline": false }
```

```nix
programs.vestal.settings.widgets.tailnet = { type = "tailnet"; limit = 8; };
programs.vestal.extraPackages = [ pkgs.tailscale ];
```

### `uptimeMonitors`

One row per monitored service: a status dot, the name, 45 small bars (green good, yellow degraded, red down, empty no data), the uptime and, under the rows, one incident (`Mail: down 41 min, Tuesday 03:12`): one that is still going on, a down service before a degraded one, else the latest. What the bars cover is on the right. The dot is red while the service is down, yellow when it is degraded or its uptime is under `warnBelow`, green otherwise and dim when the state is unknown or paused. The widget reads a source in the monitors shape, which two data packs produce: `uptimeKuma` and `healthchecks` (below, with what each API can tell).

| Key | Type | Default | |
|---|---|---|---|
| `limit` | integer | `12` | Services shown. |
| `warnBelow` | number | `99.5` | Uptime percent under which the dot turns yellow. |

```json
{
  "version": 1,
  "sources": { "status": { "type": "uptimeKuma", "url": "https://status.example.com", "slug": "main" } },
  "widgets": { "monitors": { "type": "uptimeMonitors", "source": "status" } },
  "views": { "main": { "children": ["monitors"] } }
}
```

```nix
programs.vestal.settings = {
  sources.status = { type = "uptimeKuma"; url = "https://status.example.com"; slug = "main"; };
  widgets.monitors = { type = "uptimeMonitors"; source = "status"; };
};
```

The shape, for a source of your own (any `transform` that produces it works):

```jsonc
{
  "notice": null,                 // or {"text": "Planned maintenance tonight", "at": 1790000000}: shown in place of the incident line
  "window": "last 45 checks",     // what the bars cover, drawn at the right of the last line; or null
  "services": [
    { "name": "Website",
      "state": "up",              // up, degraded, down, maintenance, paused, unknown
      "days": ["good", "good", "warn", "bad", "none"],   // 45 bars, oldest first; null for none (a pinged-at line replaces them)
      "uptime": 99.98,            // percent, or null
      "lastPing": 1790000000,     // epoch seconds, shown when days is null; optional
      "incident": { "status": "down", "at": 1790000000, "seconds": 2460, "ongoing": false } }   // or null; at and seconds may be null
  ]
}
```

### `backups`

One row per backup job: a tick, a warning or a cross; the name and the tool; a line saying how long ago it ran and, for a failure, why (`failed 26h ago · lock held by pid 4410`); and when it runs next. Failed jobs come first, then late ones, then the rest. The data is a directory of small JSON files, one per job, which a wrapper around your backup tool writes (below); a job that did not run within `expectEvery` is late (`2d ago · late by 1d`).

| Key | Type | Default | |
|---|---|---|---|
| `dir` | string | `~/.local/state/vestal/backups` | The directory of status files. |
| `expectEvery` | string | `1d` | How long a job may go without running: `26h`, `1d`, `7d`. A file's own `expectEvery` (a number of seconds or the same text) wins; text it can't read counts as absent, and `1d` applies when neither can be read. |
| `limit` | integer | `8` | Jobs shown. |

A status file:

| Key | |
|---|---|
| `name` | Shown for the job; the file name without `.json` when absent. |
| `tool` | `restic`, `borg`, `local`, anything: shown small after the name. Optional. |
| `lastRun` | When the job last finished: epoch seconds or an ISO 8601 time. The file's modification time when absent. |
| `ok` | `false` marks the job failed; anything else, or absent, is success. |
| `message` | Why it failed (or any note): shown in the second line. Optional. |
| `size` | A number of bytes, or text such as `"640 GB free"`. Optional; shown for a successful job. |
| `next` | When it runs next: epoch seconds or ISO 8601 (shown as `next 02:00` while in the future), or text such as `hourly`. Optional. |
| `expectEvery` | This job's own limit. Optional. |

Wrappers: a script that runs the tool and writes the file. Write to a temporary name and `mv` it, so vestal never reads half a file. One script, `vestal-backup`, serves restic and borg:

```sh
#!/bin/sh
# vestal-backup <file> <name> <tool> -- <command...>
dir=${VESTAL_BACKUPS:-$HOME/.local/state/vestal/backups}; mkdir -p "$dir"
file=$1 name=$2 tool=$3; shift 4
out=$("$@" 2>&1); status=$?
jq -n --arg name "$name" --arg tool "$tool" --arg msg "$(printf '%s' "$out" | tail -n 1)" --argjson st "$status" \
  '{name: $name, tool: $tool, lastRun: (now | floor), ok: ($st == 0)} + (if $st == 0 then {} else {message: $msg} end)' \
  > "$dir/$file.tmp" && mv "$dir/$file.tmp" "$dir/$file.json"
exit $status
```

```sh
vestal-backup home-b2 "Home to B2" restic -- restic backup ~
vestal-backup photos "Photos to nas" borg -- borg create nas:photos::'{now}' ~/Photos
```

Time Machine runs by itself; a periodic job (a launchd agent, hourly) reads the time of its latest backup. The folder name `tmutil latestbackup` prints is the backup's time (`2026-09-27-120311`); running `tmutil` from launchd needs Full Disk Access for the shell or script:

```sh
b=$(tmutil latestbackup 2>/dev/null) && t=$(date -j -f %Y-%m-%d-%H%M%S "$(basename "$b" .backup)" +%s) \
  && printf '{"name":"Time Machine","tool":"tmutil","lastRun":%s,"ok":true,"next":"hourly"}\n' "$t" > ~/.local/state/vestal/backups/tm.json
```

```json
{ "type": "backups", "expectEvery": "26h" }
```

```nix
programs.vestal.settings.widgets.backups = { type = "backups"; expectEvery = "26h"; };
```

### `transfers`

Downloads and long jobs: for each, an icon, the name, the percentage, a bar, and a line with a detail on the left (the speed) and a note on the right (the time left). The widget reads any source whose data is a list of `{name, percent, detail, right}`; the `aria2` data pack makes that from aria2's JSON-RPC, and a file written by a script makes it for anything else.

| Key | Type | Default | |
|---|---|---|---|
| `limit` | integer | `6` | Rows shown. |

The progress shape, one object per transfer:

| Key | |
|---|---|
| `name` | The transfer's name, shown in mono. |
| `id` | Its identity, when two may have the same name. Optional. |
| `percent` | 0 to 100, or `null` when unknown (an empty bar). |
| `detail`, `right` | Text on the left and the right of the line under the bar. Either may be empty. |
| `icon` | A Phosphor icon name (`vestal icons`). Default `download`. |
| `color` | A color. Default `accent`, `good` at 100. |

```json
{
  "version": 1,
  "sources": { "downloads": { "type": "aria2", "auth": "token:{{ $secrets.aria2 }}" } },
  "secrets": { "aria2": { "file": "~/.config/vestal/secrets/aria2.token" } },
  "widgets": { "transfers": { "type": "transfers", "source": "downloads" } },
  "views": { "main": { "children": ["transfers"] } }
}
```

```nix
programs.vestal.settings = {
  secrets.aria2.file = "/run/secrets/aria2-rpc";
  sources.downloads = { type = "aria2"; auth = "token:{{ $secrets.aria2 }}"; };
  widgets.transfers = { type = "transfers"; source = "downloads"; };
};
```

Anything else: a script writes a file, and a `file` source reads it. One file with a list, or (to let several scripts each own their transfer) a directory with one object per file, which a `file` source reads as a list:

```json
{ "sources": { "jobs": { "type": "file", "path": "~/.local/state/vestal/transfers" } } }
```

```sh
# a nix build wrapper: the file exists while the build runs
f=~/.local/state/vestal/transfers/nix-build.json; mkdir -p "${f%/*}"
printf '{"name":"nix build","percent":null,"detail":"building","right":"","icon":"snowflake","color":"cyan"}\n' > "$f"
nix build "$@"; rm -f "$f"
```

## Feeds, markets and home

These read free APIs through the data packs of `vestal docs sources` (`hackerNews`, `coingecko`, ...). Each works with no `source` of its own, from the pack's defaults; give `source` to read a named source instead. A widget whose data has not arrived yet draws nothing.

### `headlines`

Top stories: the key that opens it, the title on one line, the points (in `orange`) and the comment count (`138c`) at the right, then a row of source badges and `updated 4m ago`. A story from a feed with no points shows its age (`3h ago`) instead. Each row opens its link on click, and on the key drawn before it: the first letter of its title that nothing else took (none when all are taken). `source` is a headlines source (default Hacker News) and `also` names more, whose stories are interleaved with its own; a link that several have is listed once, and the others still show when one fails; a `parse: "feed"` source works as it is.

| Parameter | Default | |
|---|---|---|
| `source` | Hacker News | `hackerNews`, `lobsters`, `rssFeed`, or any source whose data is `[{title, link, published, source, points, comments}]` (or a feed's `{items}`). |
| `also` | `[]` | Names of further sources to show with it, round-robin. |
| `limit` | `5` | Rows. |
| `keys` | `true` | A key per row; `false` for none, with the row numbers in their place. |

```json
{
  "version": 1,
  "sources": { "hn": { "type": "hackerNews" }, "lobsters": { "type": "lobsters" } },
  "widgets": { "news": { "type": "headlines", "source": "hn", "also": ["lobsters"], "limit": 6 } },
  "views": { "main": { "children": ["clock", "news"] } }
}
```

```nix
programs.vestal.settings.widgets.news = { type = "headlines"; limit = 6; };
```

### `cryptoTicker`

A row per coin: symbol, name, a day's line (green up, red down) with its area, the price (below 0.01 with three significant digits) and the 24-hour change in color. Clicking a row opens the coin on CoinGecko. Data from the `coingecko` pack, so one request every 5 minutes for all the coins.

| Parameter | Default | |
|---|---|---|
| `coins` | Bitcoin, Ethereum, Solana | CoinGecko coin ids, in the order to show. For the pack; a `source` of your own has its own. |
| `source` | `coingecko` pack | A `coingecko` source, or any with `[{id, symbol, name, price, change24h, history}]`, and a `currency` code (`eur`) in each row for its sign. |
| `limit` | `8` | Rows. |
| `currency` | `auto` | Written before each price. `auto` follows the data's currency, which is the pack's `currency`: `$`, `€`, `£`, or the code (`CHF 84,000`); `$` when the data names none. |

```json
{ "type": "cryptoTicker", "title": "Crypto", "coins": ["bitcoin", "ethereum", "monero"] }
```

```nix
programs.vestal.settings.widgets.crypto = { type = "cryptoTicker"; coins = [ "bitcoin" "ethereum" ]; };
```

### `watchlist`

A short stock list: symbol, the session's line, the last price and the day's change in color, under a Symbol / Last / Day header, and a line for the market: `market open`, `some markets open` or `market closed`, the time of the last quote and a reminder that it may be delayed. A symbol's market counts as open while its last quote is under 30 minutes old. Clicking a row opens the symbol on Yahoo Finance. Data from the `yahooQuotes` pack (Yahoo's unofficial chart endpoint, no key, one request for all symbols); `vestal docs sources` says why and what a keyed source would need.

| Parameter | Default | |
|---|---|---|
| `symbols` | five large caps | Tickers, in the order to show. For the pack; a `source` of your own has its own. |
| `source` | `yahooQuotes` pack | A `yahooQuotes` source, or any with `[{symbol, last, change, history, time}]`. |
| `limit` | `8` | Rows. |
| `header` | `true` | The header row. |

```json
{ "type": "watchlist", "symbols": ["AAPL", "MSFT", "VWRL.L"], "refresh": "15m" }
```

```nix
programs.vestal.settings.widgets.stocks = { type = "watchlist"; symbols = [ "AAPL" "MSFT" ]; };
```

### `homeAssistant`

A grid of tiles, one per entity: an icon and a label, the state with its unit (numbers rounded to one decimal, `°` and `%` joined to the number, other units after a space) and a second line. A binary sensor reads as its device class says: `Open` or `Closed` (`door`, `garage_door`, `window`, `opening`), `Connected` or `Disconnected`, `Unlocked` or `Locked`, `Detected` or `Clear` (`motion`), `Low` or `Normal` (`battery`), `Problem` or `OK`; the others `On` or `Off`. A `timestamp` sensor reads as the distance from now (`in 3h`). The state's color: `color` of the entity if set; for a number, its `thresholds`; for a word, `stateColors` (`locked`, `closed`, `home` and `connected` `good`; `on`, `open` and `unlocked` `warn`; `disconnected` `bad`; `unavailable` and `unknown` `dim`; anything else `text`). The icon follows the state's color (`subtle` for `text`). An entity Home Assistant doesn't know shows `–` in `dim`. Data from the `haStates` pack: the long-lived token is the secret named `homeAssistant`.

| Parameter | Default | |
|---|---|---|
| `entities` | required | `[{id, label, icon, attribute, attributeUnit, attributeLabel, since, precision, unit, thresholds, colors, color, toggle}]`; a plain string is an id. |
| `url` | `http://homeassistant.local:8123` | Home Assistant's base URL. `toggle` sends there, so give it beside a `source` of your own too, written out. |
| `columns` | `3` | Tiles per row. |
| `stateColors` | see above | Word to color: the word shown, in lower case (`open`), or else Home Assistant's state (`on`). |

An entity takes: `label` (default its friendly name), `icon` (a Phosphor name; default from the device class, else the domain: `light` is `lightbulb`, `lock` is `lock`, `sensor` is `gauge`, ...), `attribute` (an attribute shown on the second line, with `attributeUnit` right after it and `attributeLabel` after that: `48` `%` `humidity` is `48% humidity`), `since` (`true`: the second line is `since 18:02`, the time of the last change; `since Tue 18:02` after a day, `since 3 Oct` after six), `precision` (decimals, default 1), `unit` (replaces the entity's, and is also written after a word such as `Rinse`), `thresholds` (`[[0, "cyan"], [18, "text"], [26, "warn"]]`, as `step`), `colors` (as `stateColors`, for this entity and before it; Home Assistant's state comes first), `color` and `toggle`.

`"toggle": true` makes the tile clickable: a `light`, `switch`, `fan` or `input_boolean` that is on is turned off, or the other way round, and the tile shows it at once. A `lock` or a `cover` asks first (`Unlock Front door?`). Other entities, and one that is `unavailable`, have no click. It is a `request` action (`vestal docs actions`) to `url` with the token in the secret `homeAssistant`, so define that one also beside a `source` of your own.

```json
{
  "version": 1,
  "secrets": { "homeAssistant": { "file": "~/.config/vestal/secrets/home-assistant.token" } },
  "widgets": {
    "home": {
      "type": "homeAssistant",
      "url": "http://homeassistant.local:8123",
      "entities": [
        { "id": "sensor.living_room_temperature", "label": "Living room", "attribute": "humidity", "attributeUnit": "%", "attributeLabel": "humidity" },
        { "id": "lock.front_door", "label": "Front door", "since": true },
        { "id": "light.kitchen", "label": "Kitchen", "toggle": true },
        { "id": "sensor.solar_power", "label": "Solar", "icon": "lightning", "color": "good" }
      ]
    }
  },
  "views": { "main": { "children": ["home"] } }
}
```

```nix
programs.vestal.settings = {
  secrets.homeAssistant.file = "/run/secrets/home-assistant-token";
  widgets.home = {
    type = "homeAssistant";
    url = "http://homeassistant.local:8123";
    entities = [ { id = "lock.front_door"; label = "Front door"; since = true; } ];
  };
};
```

### `nowPlaying`

Album art (72 points), the title, `artist — album`, a progress bar with the elapsed and total time (m:ss) and previous, pause (play while paused) and next at the right. The icons run the `media` actions on the widget's player: AppleScript on macOS (`Spotify`, `Music`), `playerctl` on Linux. The elapsed time moves every second between the source's 3-second reads. Without a duration (a stream) there is no progress line; without a cover the art is an empty rounded square. Hidden while nothing plays. The cover is the `artwork` field of the `media` source (`vestal docs source/media`).

| Parameter | Default | |
|---|---|---|
| `player` | `auto` | As the `media` source's `player`. |
| `hideWhenOff` | `true` | `false` keeps the widget, reading `Nothing playing`. |
| `artSize` | `72` | The cover's side in points. |

```json
{ "type": "nowPlaying", "player": "Spotify" }
```

```nix
programs.vestal.settings.widgets.nowPlaying = { type = "nowPlaying"; player = "auto"; };
```

## Your day

Calendar, a pomodoro timer and two small files, drawn as widgets with keys. They work on macOS and Linux. Samples: `vestal gallery --only dayTimeline nextMeeting focusTimer todoFile habits`.

### `dayTimeline`

Today's timed events on a strip with a line at now, so gaps and overlaps show without reading times. Events that overlap go on rows of their own, finished events are dimmed, and a line under the strip says how many there are and how many overlap another (`6 events · 3 overlap`) and what is next: `free until 11:00`, `busy until 12:45` while one is on, or `free for the rest of the day`. All-day events are not on the strip. Hidden when today has no events. Colors go by calendar: `calendarColors` names them, otherwise a hash of the calendar's name picks one of `palette`.

The `calendar` source starts at now, so events that have ended are not in its data. Set `"includePast": true` on it to read from the start of today (the other calendar widgets filter on the end time and are not affected); without it the strip shows what is still to come.

| Parameter | Default | |
|---|---|---|
| `source` | `calendar` | A `calendar` source, or any source with the same list. |
| `hours` | `10` | How many hours the strip covers. |
| `lead` | `3` | How many of them are before now. Late in the day the strip starts earlier so it ends at midnight, and it never starts before midnight. |
| `height` | `56` | Points; 56 holds two rows. |
| `palette` | `accent`, `cyan`, `orange`, `purple`, `teal`, `good` | Colors for calendars. |
| `calendarColors` | none | `{"Work": "accent"}`. |
| `hour12` | the config's | `1:46 PM` in the summary. |

```json
{
  "version": 1,
  "sources": { "calendar": { "type": "calendar", "includePast": true, "refresh": "5m" } },
  "widgets": { "day": { "type": "dayTimeline", "calendarColors": { "Work": "accent", "Home": "orange" } } },
  "views": { "main": { "children": ["day"] } }
}
```

```nix
programs.vestal.settings = {
  sources.calendar.includePast = true;
  widgets.day = { type = "dayTimeline"; calendarColors.Work = "accent"; };
  views.main.children = [ "clock" "day" "systemBar" ];
};
```

### `nextMeeting`

The next timed event that has not ended, with the time left (`in 15m`, in the warning color from `warn` minutes before it, `now` while it runs), its times (after `Tomorrow` or the weekday when it is not today), `video call` or its location, and the first line of its notes. When the event has a call link, a Join button and a copy hint show: `J` opens the link (and hides the dashboard) and `C` copies it. Without a link there are no buttons and the keys are free. Hidden when nothing is left in the days the source reads (`days`, 1).

The link is found by `meeting_link` (`vestal docs functions`) in the event's `url`, `location` and `notes`: a link to Zoom, Google Meet, Microsoft Teams, Webex and a few other call services wins wherever it is, else the first `https` link. The calendar's own fields give them: EventKit's URL and notes, `.ics` `URL`, `CONFERENCE`, `X-GOOGLE-CONFERENCE` and `DESCRIPTION`, the same through CalDAV, and Thunderbird's URL and description. Notes are kept to 4000 characters.

| Parameter | Default | |
|---|---|---|
| `source` | `calendar` | A `calendar` source. |
| `joinKey` | `j` | Opens the link. |
| `copyKey` | `c` | Copies it. |
| `warn` | `15` | Minutes before the start from which the countdown is `warn`-colored. |
| `hour12` | the config's | `1:46 PM`. |

```json
{ "type": "nextMeeting", "source": "calendar", "joinKey": "j", "copyKey": "c" }
```

```nix
programs.vestal.settings.widgets.meeting = { type = "nextMeeting"; warn = 10; };
```

### `focusTimer`

A pomodoro ring with the phase (`Focus`, `Break`, `Long break`), the round (`2 of 4`), a bar per round filling as it goes, the task and the keys. Space starts and pauses, `R` resets (when the phase is untouched, again: the whole cycle) and `N` skips to the next phase. These keys exist only while the widget is on the current view, and a widget key takes precedence over view and global `keys` (`vestal docs keys`), so a global `r` still works on every other page. The keys and the ring are clickable too.

The state lives in the running vestal, in the built-in `timer` source (`vestal docs source/timer`): lengths, rounds and the task are that source's settings. A round goes on while the dashboard is hidden and after vestal restarts, and a desktop notification says when a phase is over (`"notify": false` on the source turns that off); the next phase then waits, ready, unless the source has `autoStart`.

Without `source` the preset brings a `timer` source with the usual 25m focus, 5m break and a 15m long break after 4 rounds; name your own to change them.

| Parameter | Default | |
|---|---|---|
| `source` | a `timer` source | A `timer` source. |
| `task` | the source's `task` | The task shown. |
| `focusColor`, `breakColor` | `orange`, `good` | The ring. |
| `toggleKey`, `resetKey`, `skipKey` | `space`, `r`, `n` | |

```json
{
  "version": 1,
  "sources": { "timer": { "type": "timer", "focus": "50m", "shortBreak": "10m", "rounds": 3, "task": "Writing: onboarding copy" } },
  "widgets": { "focus": { "type": "focusTimer", "source": "timer" } },
  "views": { "main": { "children": ["focus"] } }
}
```

```nix
programs.vestal.settings = {
  sources.timer = { type = "timer"; focus = "50m"; task = "Write the report"; };
  widgets.focus = { type = "focusTimer"; source = "timer"; };
  views.focus.children = [ "focus" ];
};
```

### `todoFile`

The tasks of a markdown checklist: `- [ ] task` and `- [x] task` lines (also `*`, `+` and `1.` markers, and indented ones; lines inside code fences are skipped), with the file's path and the `## section` above them. Each open task gets a key (`asdfqwetyuzxvbm`, in order) shown as a chip; pressing it, or clicking the row, ticks the task off in the file. Ticked tasks follow, dimmed (`showDone: false` leaves them out); a click on one unticks it. Under the list: `3 open · press a letter to tick it off`. A missing file shows the error under the path.

`section` limits the list to the tasks under that heading, at any depth (`## Today` includes the tasks under `### Calls` within it). The file is read every `refresh` (10s) while the dashboard is shown, and again after a tick.

Ticking writes your file. Besides `habits` it is the one place vestal changes a file of yours, and does it narrowly: only `[ ]` becomes `[x]`, or back, on the line pressed, and every other byte stays as it was (line endings, spacing, the rest of the line). It refuses, writing nothing and showing the reason, unless the file is still exactly what was read (size and SHA-256 compared) and the line is still that task; so an edit made in between is never overwritten, and the list simply catches up. The new content goes to a temporary file in the same directory (permissions copied), the original is checked once more, and the temporary file is renamed over it, so a reader sees the old file or the new one. A symbolic link is followed: the file it points to is replaced, the link stays. The action is `toggleTodo` (`vestal docs actions`).

| Parameter | Default | |
|---|---|---|
| `path` | `~/notes/todo.md` | The file. |
| `section` | whole file | A heading's text: `Today`. |
| `limit` | `8` | At most this many tasks. |
| `showDone` | `true` | Also list ticked tasks. |
| `keys` | `asdfqwetyuzxvbm` | Letters for the open tasks, in order. |
| `refresh` | `10s` | Read interval while shown. |

```json
{ "type": "todoFile", "path": "~/notes/todo.md", "section": "Today", "limit": 6 }
```

```nix
programs.vestal.settings.widgets.todo = { type = "todoFile"; path = "~/notes/todo.md"; section = "Today"; };
```

### `habits`

One strip per habit: `weeks` (5) of days, ending today, a cell each, with the current streak after it (`4d`). A done day is filled in the habit's color; today is outlined until it is done. The streak counts the days in a row up to today, or up to yesterday while today is still open. Colors: the habit's `color`, else `colors` in order. Hidden when the file is missing or has no habits.

A click on a habit (or the arrow keys and `enter`) marks today, and another clears it. That writes your file: today's date goes into the habit's `days` or out of it, and everything else stays as it was (`toggleHabit`, `vestal docs actions`). With a `source` of your own, it is that source's file, which must be a `file` source; `path` is then not used.

The file is JSON, written by anything that can write JSON, such as a phone shortcut:

```jsonc
{ "habits": [
  { "name": "Run", "color": "good", "days": ["2026-09-24", "2026-09-26", "2026-09-27"] },
  { "name": "Read 20 min", "days": ["2026-09-27"] }
] }
```

`days` are local dates, `YYYY-MM-DD`; a habit without `days` hasn't been done yet. To mark a day done from a shell or a shortcut, append today's date to the habit (the file is read again every 30s while the dashboard is shown):

```sh
f=~/.local/share/vestal/habits.json
jq --arg d "$(date +%F)" '(.habits[] | select(.name == "Run") | .days) |= ((. + [$d]) | unique)' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
```

| Parameter | Default | |
|---|---|---|
| `path` | `~/.local/share/vestal/habits.json` | The file. |
| `weeks` | `5` | Weeks shown. |
| `nameWidth` | `116` | Width of the names column. |
| `colors` | `good`, `accent`, `purple`, `orange`, `cyan`, `teal` | For habits without a `color`. |
| `refresh` | `30s` | Read interval while shown. |

```json
{ "type": "habits", "path": "~/.local/share/vestal/habits.json", "weeks": 5 }
```

```nix
programs.vestal.settings.widgets.habits = { type = "habits"; weeks = 8; };
```

## Helpers

### `claudeItem`

An icon (`icon`, default `hourglass`) and `session% / weekly%` of a `claude` or `codex` source; the system bar and `claudeUsage` use it.

### `aiService`

One service of `aiUsage`: `name` and `color`, reading the `claude` or `codex` shape of the widget's `source`.

### `aiWindow`

One window of `aiService`: `label`, `window` (an expression such as `.session`) and `color`.

### `aiPlanService`

One of `aiPlan`'s blocks: `name`, `color`, `plan` and `hour12`, reading the `claude` or `codex` shape of the widget's source.

### `clockAnalog`, `clockFlip`, `clockMatrix`, `clockRing`

The drawn faces of `clock` (above), as widgets of their own: `clockAnalog` (`size`, `ticks`, `seconds`, `dateWindow`, `numerals`, `tz`, `date`), `clockFlip` (`size`, `seconds`, `animate`, `hour12`, `date`), `clockMatrix` (`size`, `cells`, `color`, `seconds`, `hour12`, `date`) and `clockRing` (`size`, `span`, `hour12`); `hour12` takes `true`, `false` or `"auto"`, and `date: "none"` hides the date line (the clock's `date` parameter reaches them). `clock` picks one with its `face` param; a size of 0 is the face's own.

### `hostDetail`

The host popup of `systemHealth`: CPU, RAM, GPU, pools or mounts, network, docker and services. Parameters `host` (a host object with its health) and `provider`.

## Sources

### `foyer`

A source template: `{"type": "foyer", "url": "https://box.example.com"}` runs `foyer-api --host <url> /api/health` every 5 seconds while shown, and maps the payload to the `system` shape.

### `diskUsage`

A source template: `{"type": "diskUsage", "paths": [{"label": "Developer", "path": "~/Developer"}]}` runs `du -sk` over the paths once a day while shown and gives `[{label, bytes}]`, for `diskBreakdown`'s `usage` (`vestal docs source/diskUsage`).

### `openMeteo`

A source template for [Open-Meteo](https://open-meteo.com/) (free, no key): `{"type": "openMeteo", "latitude": 38.72, "longitude": -9.14, "units": "metric"}` (`units` `metric` or `imperial`) fetches the forecast every 30 minutes while shown and maps it to `{tz, temp, code, hours: [{time, temp, rain}], days: [{time, code, min, max, rain}]}`: `time` epoch seconds, `rain` the chance in percent (`null` for an hour without one), `code` a WMO weather code, `tz` the place's time zone. `forecast` draws it.


### `github`

A source template for GitHub's GraphQL API with the `github` secret's token: `{"type": "github", "query": "{ viewer { login } }"}`. The developer widgets use it; `vestal docs source/github` has its parameters and the token.

### Data packs

Source templates that make the [homelab widgets](#homelab) work, usable on their own under `sources` (`vestal docs templates`). Each turns a program's or a server's answer into one small shape, so a widget does not depend on a tool's field names; `vestal fetch <name>` shows it. Their programs are listed by `vestal check-config --commands` and `vestal capabilities`.

### `dockerPs`

`{"type": "dockerPs"}` runs `docker ps -a --format json` every 15 seconds while shown. Parameters `program` (`docker`, `podman` or a path) and `host` (a Docker host URL such as `ssh://nas`, set as `DOCKER_HOST` and `CONTAINER_HOST`). Docker's one object per line and Podman's array both read. The data is a list of containers:

```jsonc
[ { "name": "jellyfin", "image": "jellyfin/jellyfin:10.10", "state": "running",
    "kind": "up",                // up, starting, unhealthy, restarting, paused, exited, failed, created
    "code": null,                // the exit code of an exited container
    "text": "up 12d" } ]         // the status, shortened: "up ~1h", "up 45s (unhealthy)", "exited (1) 2h ago"
```

`exited` is an exit code of 0, 130 (Ctrl-C) or 143 (a program that ended on the stop signal), `failed` any other. That includes 137, killed: `docker stop` ends a program that ignores the signal that way, but so does running out of memory, and `docker ps` doesn't say which. Podman's `stopped` state reads as `exited`.

### `dockerStats`

`docker stats --no-stream --format json`, every 15 seconds while shown, with the same parameters. Data: `[{"name": "jellyfin", "cpu": 14.02, "mem": 1288490188}]`, percent and bytes, for running containers (Podman's `cpu_percent` and `mem_usage` read too). `containers` reads it once per row.

### `tailscaleStatus`

`tailscale status --json` every 10 seconds while shown; parameter `program` (default `tailscale`). Data: `{"state": "Running", "tailnet": "user@example.com", "devices": [...]}` with, per device, `name` (the first label of its MagicDNS name, or its host name without one), `ip` (IPv4), `os`, `online`, `self`, `active`, `exitNode` (offers one), `usingExit`, `subnet` (advertises routes), `expired`, `tags`, `since` (the last traffic, epoch seconds) and `lastSeen`. This device is first, then the online ones, each group by name. Mullvad's exit nodes are left out unless one is in use, and so are the devices of people you shared one of yours with. `devices` is empty unless `state` is `Running`.

### `uptimeKuma`

`{"type": "uptimeKuma", "url": "https://status.example.com", "slug": "main"}` reads a public status page of an Uptime Kuma server: `/api/status-page/<slug>` for the monitors' names and the newest pinned incident (`notice`), and `/api/status-page/heartbeat/<slug>` for their beats, fetched together (the `also` key of `http`, `vestal docs sources`) every minute while shown. No login is needed, and only the monitors on that page are visible. Limits of the API: it returns the last 100 heartbeats of each monitor (50 in Uptime Kuma 1) and the uptime of the last 24 hours, nothing longer. So the 45 bars are the last 45 heartbeats (a check each, a few hours with a one-minute interval; `window` says `last 45 checks`), and `uptime` is the 24-hour figure. A monitor without heartbeats has no `uptime`. Pending and maintenance beats are yellow. The incident is the latest run of failed beats in what the API returns.

### `healthchecks`

`{"type": "healthchecks", "key": "{{ $secrets.healthchecks }}"}` lists the checks of a Healthchecks.io project (`/api/v3/checks/`, with the project's API key in `X-Api-Key`; a read-only key is enough); `url` points at a self-hosted server. The list endpoint has no history: there are no bars and no uptime percentage, and a row shows when the check last pinged (`pinged 3h ago`) instead. A check that is late (`grace`) is yellow and one that is down is red, each with an incident line. A late check's counts from when it was due. The API gives no such time for a check that is down, so its line counts from the last ping, whether that reported success or failure. Per-day history needs one request per check (`/api/v3/checks/<uuid>/flips/`), which a single source cannot make.

### `aria2`

`{"type": "aria2"}` asks aria2's JSON-RPC (`http://localhost:6800/jsonrpc`, set `url` for another) for `aria2.tellActive` and `aria2.tellWaiting` in one batch request every 3 seconds while shown. With an `rpc-secret`, `auth` is `"token:{{ $secrets.aria2 }}"`. The data is the progress shape of [`transfers`](#transfers), with aria2's `gid` as `id`: active downloads first (speed, time left; `seeding` once a torrent is complete), then queued and paused ones. The name is the torrent's name or the file name. An RPC error (a wrong secret) fails the fetch and `vestal sources` shows its message. Finished and failed downloads are not listed. Enable the RPC server with `aria2c --enable-rpc`.

### Data packs

`hackerNews`, `lobsters`, `rssFeed`, `coingecko`, `yahooQuotes` and `haStates` are source templates that read an API and give the shape the presets above read: `vestal docs sources` ("Data packs") has their keys, the endpoints and the shapes.
