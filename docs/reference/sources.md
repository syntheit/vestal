# Sources

A source fetches data on a schedule and keeps the last good result. Widgets read it by name (`"source": "prs"`), and every widget reading one source shares its fetches. `vestal docs source/<type>` gives each type's keys and data shape.

```json
{
  "version": 1,
  "sources": {
    "rates": { "type": "http", "url": "https://api.frankfurter.app/latest?from=USD", "refresh": "4h" }
  },
  "widgets": {
    "eur": { "type": "text", "source": "rates", "text": "1 USD = {{ .rates.EUR | fmt_fixed(3) }} EUR" }
  },
  "views": { "main": { "children": ["clock", "eur"] } }
}
```

## Looking at the data

| Command | What you get |
|---|---|
| `vestal sources` | Every source: type, refresh, `when`, age, status and what reads it, in every view: widgets (`main/weather`), keys (`keys/w`), `views/<view>/enabled`, `theme.background`. |
| `vestal fetch <name> --shape` | Every path in the data with its type and a sample value: write your paths against this. |
| `vestal fetch <name>` | The data as widgets see it (after `transform`), as pretty JSON. |
| `vestal fetch <name> --raw` | The data before `transform`. |
| `vestal fetch <name> --config draft.json` | A source of a draft config, fetched in this process. `command` sources need `--allow-commands`. |

`vestal fetch` asks the running instance when there is one (so macOS permissions belong to the app), `--local` fetches in this process, and `--cached` prints the last data without fetching.

## Keys every source takes

| Key | Default | Meaning |
|---|---|---|
| `type` | required | `http`, `command`, `file`, `calendar` (alias `eventkit`), `timer`, `system`, `media`, `claude`, `codex`, `astro`, `flake`, or a source template such as `foyer`, `openMeteo` or `github`: `vestal docs sources` ends with all of them, with their `refresh` and `when`. |
| `refresh` | per type | How often to fetch: `"30s"`, `"5m"`, `"4h"`, `"1d"`. |
| `when` | per type | `always`: fetched whether or not the dashboard is shown. `visible`: only while it is shown and something in the current view can read it, `refresh` after its last fetch ended, with an immediate fetch on show when stale. A fetch that has started ends and is kept, also when you hide the dashboard. |
| `transform` | none | A jq expression applied to the data before widgets see it. The cache keeps the untransformed data, so editing a transform needs no refetch. |
| `history` | none | Named number histories for sparklines (below). |
| `maxAge` | none | Cached data older than this is not shown at startup. |
| `cache` | `true` | `false`: the data is never written to disk (for sensitive responses); widgets start empty after a restart. |

The defaults define `system`, `media` (`player: "auto"`), `claude`, `codex`, `calendar` and `weather` (wttr.in). They cost nothing until something uses them: a `visible` source that nothing in the view can read is not fetched, and `calendar` and `weather`, although `always`, are fetched only when something that can come on screen reads them: a widget of the current view, of the default view, of a page, of a view with a `key` or of one that a `view` action of those opens, a popup or a key of those, a global key, a view's `enabled` expression or the background. An `always` source that your config defines or changes is fetched whether or not anything reads it.

What reads a source is worked out from the config, not from the data. A widget counts also while its `when` hides it, and with its popups, so a popup's sources refresh while the dashboard is shown and are there when it opens. What a preset's `show` list or `"stats": false` leaves out does not count. A computed name (`$sources[$x]`, or `$sources` passed on whole) counts as every source, `claude` and `codex` included: write `$sources.<name>` where you can. `$sources | keys | map(meta(.))` lists the sources without fetching any.

Wherever a widget takes `source`, it may give a definition instead of a name: `"source": {"type": "file", "path": "~/notes/today.md", "parse": "lines"}`. Identical definitions share one fetch. Its name in `vestal sources` and the cache is `inline:<8 hex digits>`, made from the definition: change anything in it, `refresh` included, and it is a new source that starts empty, its histories too. Give a source whose chart should survive edits a name under `sources`. The files of inline sources that the config no longer has are removed when vestal starts and they are over 30 days old, unless `$VESTAL_CONFIG` is set or the config has errors or warnings. One that only a popup reads is `visible` unless it sets `when`. A definition is fixed when the config loads: when a part of it comes from a template parameter that is computed (`{"expr": …}`, or a value of the click that opens a popup), the source is never fetched and the widget reports `unknown-source`.

`url`, `also`, `argv`, `env`, `headers`, `path`, `ics`, `caldav`, a text `body` and the strings of a JSON `body` are text fields evaluated before each fetch, with only `$env` (the environment), `$secrets` and template parameters in scope: `"url": "https://api.example.com/v1?key={{ $secrets.apiKey }}"`. A variable that is not set is `null`: `{{ $env.X }}` inserts nothing and `{{ $env.X // "default" }}` the default, but text functions fail on it and `@uri` and `\(…)` write the word `null`, so give those `($env.X // "")`. check-config notes each variable that is not set where it runs (`unset-variable`). There is no data and no `now` there, so one source can't depend on another's data: to chain fetches, write a `command` source. Keep secrets out of `argv`: while a program runs, every user of the machine can read its arguments. Give a `command` source its secret in `env`; use `argv` only for a program that takes it no other way, on a machine you share with nobody. In `argv` and `path`, a leading `~/` expands to the home directory (in `argv`, a `HOME` set in `env` counts).

The last good data of each source is kept on disk, in `~/Library/Caches/Vestal/<name>.json` on macOS and `$XDG_CACHE_HOME/vestal/<name>.json` (default `~/.cache/vestal`) on Linux. A start shows it at once, and fetches again only when it is older than `refresh` or the source's definition has changed.

A failed fetch (an answer other than 2xx, a program that exits non-zero, output that is not valid JSON) keeps the last good data on screen and is tried again after a minute, then after 2, 4, 8 and at most 15 minutes, give or take 10%, until one works, but never later than `refresh`. Showing the dashboard or reloading the config tries it again at once. When a server answers HTTP 429 or 503 with `Retry-After`, vestal waits at least that long (at most a day). `$meta` (`vestal docs expressions`) tells a widget whether its data is current: `{{ if $meta.stale then "(old)" else "" end }}`. A source that can't work, such as an `http` one without a usable `url` or one of an unknown `type`, reports an error and is never fetched.

An HTTP body, a command's output or a file over 10 MiB fails the fetch. A feed keeps its first 500 items. Transformed data over 4 MiB fails. The cache directory is trimmed to 256 MiB, oldest first, is private (`0700`, files `0600`) and holds a hash of each source's definition, not the definition.

## Secrets

```json
{
  "version": 1,
  "secrets": {
    "ha": { "file": "~/.config/vestal/secrets/home-assistant.token" },
    "gh": { "command": ["gh", "auth", "token"] },
    "owm": { "env": "OPENWEATHER_KEY" }
  },
  "sources": {
    "owm": { "type": "http", "url": "https://api.openweathermap.org/data/2.5/weather?q=Lisbon&units=metric&appid={{ $secrets.owm }}", "refresh": "30m" }
  }
}
```

A secret has exactly one of `file`, `env` and `command`. It is read the first time a source needs it after the config loads (a `command` secret has 10 seconds; sources that need it at the same time share one run), trimmed, kept in memory, and usable only in source-definition text as `{{ $secrets.<name> }}`. It is read again after `vestal reload`, SIGHUP or saving the config, even when the config is the same, and a source that had failed then tries at once. It is also read again when a server answers HTTP 401 or 403 to an `http`, `calendar` or `flake` source that uses it, and the fetch is repeated if the value changed; a `command` secret runs at most every 5 minutes for that. A `command` source that uses a secret has no such answer: after its token changed, reload. One name has a built-in definition: `github`, the token of the `github` source template and of the GitHub presets (`reviewQueue`, `ciStatus`, `flakeInputs` with `behind`), is `["gh", "auth", "token"]` until the config defines a secret of that name (`"github": {"env": "GITHUB_TOKEN"}`, or a `file`). It is added only when something reads it, so a config without those widgets never runs `gh`, and `vestal check-config --commands` lists it when it applies. Never write a secret's value into the config: under Nix the config is in the world-readable store. `print-config`, `render`, `status` and the logs never show secret values, and fetch errors are scrubbed of them. check-config warns about a literal-looking token in a URL, header, body, command argv or env, and reports a secret that is used but not defined (`unknown-secret`).

## History

Sparklines need past values. A source keeps named ring buffers, and they survive restarts:

```json
{
  "version": 1,
  "sources": {
    "btc": {
      "type": "http",
      "url": "https://api.coingecko.com/api/v3/simple/price?ids=bitcoin&vs_currencies=usd",
      "refresh": "5m",
      "history": { "price": { "value": ".bitcoin.usd", "size": 288, "every": "5m" } }
    }
  },
  "widgets": {
    "btcChart": { "type": "sparkline", "values": "$history.btc.price", "height": 32 }
  },
  "views": { "main": { "children": ["clock", "btcChart"] } }
}
```

- Each successful fetch evaluates `value` against the transformed data and records the number; anything else is skipped. `every` (default: the source's `refresh`) is the least time between samples; `size` (default 120, at most 10000) caps the buffer.
- Read it as `$history.<source>.<name>` (numbers, oldest first) or `history_times("<source>"; "<name>")` (their times).
- A history whose `value` changes starts over.
- They are kept in the cache directory. A source that refreshes faster than every 30 seconds writes them at most every 30 seconds, and when the dashboard hides, the config reloads or vestal quits, so `vestal render` beside a running vestal can be that far behind.
- `visible` sources (`system` included) sample only while the dashboard is shown. To keep a CPU history while hidden, define a named copy: `{"type": "system", "when": "always", "refresh": "30s", "history": {...}}`.
- Shortcut: a `sparkline` with `value` and `history` records its own history on its source, with no source edit.

## Types

### `http`

Fetches a URL, as `vestal/<version>` in the User-Agent; the answer must have a 2xx status. The data is the body as `parse` reads it, or with `also` a list of the bodies, `url`'s first; one that fails is named (`HTTP 404 from also[0]`).

A `parse: "feed"` source (on `http`, `command` or `file`) reads RSS 2.0, Atom 1.0 or JSON Feed 1.1, all as one shape. Items keep the feed's order; `date` is epoch seconds or `null`; `summary` is plain text, at most 500 characters:

```jsonc
{
  "title": "Hacker News: Front Page",
  "url": "https://news.ycombinator.com/",
  "items": [
    { "id": "https://news.ycombinator.com/item?id=1", "title": "Show HN: …", "url": "https://example.com/", "date": 1790000000, "author": "pg", "summary": "…" }
  ]
}
```

### `command`

Runs a program without a shell and reads its standard output; it must exit with status 0. `argv[0]` is looked up on `PATH`, then in `~/.nix-profile/bin`, `/etc/profiles/per-user/$USER/bin`, `/run/current-system/sw/bin`, `/opt/homebrew/bin`, `/usr/local/bin` and `~/.local/bin`; under Home Manager, add the program to `programs.vestal.extraPackages`. Pipes, globs and `$VARS` don't work; to use a shell, say so: `["sh", "-c", "…"]`. The data is that output as `parse` reads it, with the same values as for `http`.

A draft config (`--config` naming another file than the running instance's) never runs `command` sources by itself: `vestal fetch`, `render` and `eval` need `--allow-commands`. `vestal check-config --commands` lists the programs, files and addresses of its sources, with where each is defined (`vestal docs cli`).

### `file`

`parse` `json` (the default), `raw`, `lines` and `feed` read the file as for `http` and fail while it is missing. `exists` never fails: the data is `{"exists": true, "modified": 1790000000}`, or `{"exists": false, "modified": null}`. A `visible` source with `watch` is watched while it is shown and read again on show.

`checklist` reads a markdown task list (the `todoFile` preset, `vestal docs preset/todoFile`):

```jsonc
{ "path": "/home/me/notes/todo.md", "size": 214, "hash": "9f2c…", "modified": 1790000000,
  "items": [ { "line": 5, "text": "Reply to the landlord", "done": false, "indent": 0, "section": "Today", "sections": ["Notes", "Today"] } ] }
```

An item is a line `- [ ] text` or `- [x] text` (also `*`, `+` and `1.` markers; the bracket must be followed by a space). `line` counts from 1, `section` is the nearest `#` heading above it and `sections` every heading it sits under, outermost first. Items inside code fences are skipped. `size` and `hash` (SHA-256 of the file, hex) identify the file as it was read: the `toggleTodo` action refuses a file that no longer matches them.

A directory with `parse` `json` reads every `*.json` file in it (at most 500, by file name; hidden files and anything else are skipped) into a list of their contents. An object gets `_file` (the name without `.json`) and `_modified` (seconds since 1970) added, unless it has them; a file that is not valid JSON, such as one being written, is skipped. One small file per job or per transfer, each written by its own script, is the pattern (`backups`, `transfers`: `vestal docs presets`). Write to a name that does not end in `.json` and `mv` it into place so a half-written file is never read. With `watch`, macOS notices only files that are moved into the directory, created or deleted at once; one written in place waits for `refresh`.

### `calendar`

Events of the next `days` days, today being the first (read again at local midnight, whatever `refresh` is):

```jsonc
[ { "title": "Standup", "start": 1790000000, "end": 1790001800, "allDay": false, "calendar": "Work", "location": null,
    "url": "https://example.zoom.us/j/1", "notes": "Agenda: ..." } ]
```

`location`, `url` and `notes` are `null` when the event has none. `url` is the event's own URL (a call link, usually: EventKit's URL, `.ics` `URL`, `CONFERENCE` or `X-GOOGLE-CONFERENCE`) and `notes` its description, cut to 4000 characters. `meeting_link` finds the call link among `url`, `location` and `notes` (`vestal docs functions`).

- `includePast`: the `dayTimeline` preset shows the events that already ended dimmed; the agenda, next-meeting and other widgets that look ahead filter on the end time and don't change.
- `remind` uses `notify-send` (libnotify) on Linux and the system's own notifications on macOS, which asks for permission the first time. It notifies once per event and start time, also after a restart; a moved event reminds again, and all-day events never do. It writes the time with the system's 12 or 24 hours, whatever `hour12` says. An event first seen later than that is announced at once, unless it has started. The events are those of the last refresh, after `transform`, so an event that a `transform` drops has no reminder; right after a start or a change of the config they may be the last saved ones. Only events within `days` are known: a time that reaches past midnight needs `"days": 2` or more.
- `ics` takes files, directories of them (such as vdirsyncer's) and `http(s)` URLs, on both OSes. A URL may carry `user:password@`; vestal strips it and sends it as a Basic `Authorization` header, and shows the password as `***` in messages. For Radicale, whose collection URL returns the whole calendar: `"ics": ["https://me:{{ $secrets.dav }}@dav.example.com/me/calendar-uuid/"]` (percent-encode `@`, `/`, `:` in the password). The source's `headers` are sent too.
- `caldav` finds the event calendars of a server or principal URL (`current-user-principal`, then `calendar-home-set`; `/.well-known/caldav` is tried when the URL names no principal). `user:password@` works as for `ics` and is sent only to the entry's own host (for iCloud, also its `pNN-caldav.icloud.com` partitions). The discovered list is cached in memory for a day. Radicale: `"caldav": ["http://me:{{ $secrets.dav }}@127.0.0.1:5232/"]`. Nextcloud: `"https://me:{{ $secrets.dav }}@cloud.example.com/remote.php/dav/"`. Fastmail (app password): `"https://me%40fastmail.com:{{ $secrets.dav }}@caldav.fastmail.com/dav/calendars/user/me@fastmail.com/"`. iCloud (app-specific password): `"https://me%40icloud.com:{{ $secrets.dav }}@caldav.icloud.com/"`. Google's CalDAV needs OAuth and is not supported: use Google's "Secret address in iCal format" with `ics`.
- `thunderbird` needs no extra sync. The default profile comes from `profiles.ini`, in `~/.thunderbird` on Linux or `~/Library/Thunderbird` on macOS. vestal reads the profile's calendar databases (`calendar-data/cache.sqlite`, the offline cache of network calendars, and `local.sqlite`) from a private copy, never writing to Thunderbird's files, and skips disabled calendars. Only calendars with **Offline support** enabled (Thunderbird, Calendar properties) are cached, and the cache is as fresh as Thunderbird's last sync, so Thunderbird must have run recently. Recurrence and time zones work as for `ics`.

Without `ics`, `caldav` or `thunderbird`, macOS reads EventKit (the app asks for calendar access), and again within seconds of a change to your calendars, also while the dashboard is hidden; with any of them, only they are read, and they combine. A calendar that can't be read is left out until the next refresh, and `vestal sources` says why; the source fails only when none can. Linux yields `[]` with an info note: the default agenda then stays hidden. Recurring events are expanded for `FREQ` `DAILY`, `WEEKLY`, `MONTHLY` and `YEARLY` with `COUNT`, `UNTIL`, `INTERVAL`, `BYDAY`, `BYMONTHDAY`, `BYMONTH`, `BYSETPOS`, `WKST`, `EXDATE`, `RDATE`, overridden instances and `VTIMEZONE`/`TZID` zones. An event using another rule (`BYWEEKNO`, `BYYEARDAY`, …) is left out rather than guessed, and counted in the source's note. A `TZID` that names no known zone and has no `VTIMEZONE` is read as local time, which the note says. The calendar name comes from `X-WR-CALNAME`, else from the file's name, or its directory's for a file in one.

### `timer`

A pomodoro timer whose state lives in the running vestal. The data (the same on macOS and Linux) is:

```jsonc
{ "state": "running", "phase": "focus", "round": 2, "rounds": 4, "length": 1500,
  "remaining": null, "endsAt": 1790001104, "completed": 1, "task": "Writing", "autoStart": false }
```

`state` is `running`, `paused` or `idle` (waiting to be started). `phase` is `focus`, `break` or `longBreak`; `round` counts focus rounds from 1 up to `rounds`, after which the long break comes and the cycle starts again. `length` is the phase's seconds. `endsAt` is when a running phase ends, in seconds since 1970; `remaining` the seconds left of a paused or idle phase (`null` while running, so the data does not change as time passes: a widget computes `endsAt - now`). `completed` counts the focus phases that ran to their end since the timer was started.

`refresh` is `1s` and `when` is `visible`, so the source is read only while the dashboard is shown and something on screen uses it (and the moment it is shown). While it is hidden vestal only waits for the end of the running phase. The running vestal saves the timer (`state/timer.json` in its cache folder) and goes on with it after a restart, unless its last change, or the end of its phase, is a day old. A phase that ended more than 5 minutes ago, while the machine slept or vestal was not running, is not announced. There is one timer per vestal process: every `timer` source shows the same state, with its own lengths, and the one last shown or acted on says what happens at the end of a phase. It is changed by the `timer` action (`vestal docs actions`): `start`, `pause`, `toggle`, `reset` and `skip`; the `focusTimer` preset binds them to space, `R` and `N`.

### `system`

This machine, with the same shape on macOS and Linux. Units: bytes, bytes per second, seconds, epoch seconds, °C, percent 0–100. A field the machine can't read is `null`, never `0`.

```jsonc
{
  "host": "swift",
  "os": "macos",
  "uptime": 273600,
  "cpu": { "percent": 12.5, "cores": 10, "load": [1.21, 1.43, 1.52], "perCore": [ { "percent": 64, "kind": "performance" }, { "percent": 9, "kind": "efficiency" } ] },
  "memory": {
    "percent": 61, "pressure": 12, "compressed": 12, "psi": null, "used": 20957347840, "total": 34359738368,
    "parts": { "app": 10522669875, "wired": 3328599654, "compressed": 1503238553, "cached": 5583457484, "free": 13421772800 },
    "swap": { "used": 536870912, "total": 4294967296 },
    "state": "normal"
  },
  "temperature": { "cpu": 54 },
  "battery": { "percent": 81, "charging": false, "ac": false, "remaining": 14700, "power": 9.4, "health": 91, "cycles": 212, "temperature": 31.2 },
  "disks": [ { "mount": "/", "name": "Macintosh HD", "total": 994662584320, "free": 263066746880, "used": 731595837440, "percent": 73.6 } ],
  "network": { "rx": 12345, "tx": 678, "interfaces": [ { "name": "en0", "rx": 12345, "tx": 678 } ], "today": { "rx": 19543900000, "tx": 1502000000 } },
  "processes": [ { "pid": 4021, "name": "Xcode", "cpu": 84.0, "memory": 3435973836 } ],
  "audio": { "volume": 42, "muted": false },
  "gpu": null,
  "services": {}
}
```

- `cpu.percent` and the network rates are measured between two reads; the first read after vestal starts uses the average since boot and rates of 0. `vestal fetch system --local` takes two reads half a second apart.
- `memory.pressure` is "how hard memory is squeezed": compressed memory on macOS, `/proc/pressure/memory` on Linux. It is not comparable across OSes; the OS-specific fields are `memory.compressed` (macOS) and `memory.psi` (Linux), `null` on the other.
- `temperature.cpu`: the SMC on macOS; `coretemp`, `k10temp` or `zenpower`, else the first thermal zone, on Linux. `null` when unknown.
- `battery` is `null` without a battery; `remaining` (seconds) is `null` while charging.
- `audio` is always an object; its fields are `null` with no output device, and `volume` for one without a volume control, as many HDMI outputs are (Linux asks `wpctl`, at most every 5 s: a change made outside vestal shows a little later).
- `cpu.perCore` lists every logical core's load since the previous read, performance cores first. `kind` is `"performance"` or `"efficiency"` where the OS says (Apple silicon; Intel hybrid CPUs; Arm big.LITTLE through `cpu_capacity`) and `null` where all cores are alike. (`cpu.cores` stays the count.)
- `memory.parts` splits the RAM into five parts that add up to `memory.total`, on both systems. macOS, as Activity Monitor does: `app` (anonymous memory less purgeable pages), `wired`, `compressed` (the compressor's pages), `cached` (file cache and purgeable pages) and `free`. Linux, mapped onto the same names: `wired` is the kernel's unreclaimable memory (slab, stacks, page tables), `compressed` is zswap and zram, `cached` is the page cache with buffers and reclaimable slab, `free` is `MemFree`, and `app` is what is left. `memory.swap` is `{used, total}` in bytes. `memory.state` is `"normal"`, `"warning"` or `"critical"`: the kernel's memory pressure level on macOS; on Linux PSI `some avg10` below 10, below 50, and above (`null` without PSI).
- `battery.power` is the watts flowing out of the battery (or into it while charging), always positive; `health` is the full-charge capacity as a percentage of the design capacity; `cycles` the charge cycle count; `temperature` is in °C. Each is `null` when the machine doesn't report it (macOS reads them from the battery's registry entry or the SMC; Linux from `/sys/class/power_supply`).
- `network.today` is `{rx, tx}`, the bytes since local midnight over the same interfaces as `network.rx`. vestal adds up the counters' growth at every read (hidden periods included, a reboot or an unplugged interface handled) and keeps the total in `state/network-today.json` in the cache directory (`network-today-<names>.json` for a source with `interfaces`), so a restart continues it. Traffic while vestal was not running counts if vestal ran earlier the same day; what falls across midnight, between one read and the next, does not. Rates over time need no field: `history` records them (`networkRates` does).
- `processes[]` (only with `processes: N`) is `{pid, name, cpu, memory}`: `cpu` is percent of one core since the previous read (above 100 for a multi-threaded process; `null` on the first read, which ranks by memory), `memory` the resident bytes. macOS reads `libproc`, which only shows the current user's processes (not system daemons such as `WindowServer`); Linux reads `/proc/<pid>/stat` for every process but kernel threads.
- `disks[].name` is the volume's name on macOS (`Macintosh HD`), `null` on Linux.
- Each `system` source keeps its own previous reading, so a second one does not cut the first one's CPU and rate windows short.
- A remote host's health, mapped to this shape (`foyer`, below), fills `services` and `gpu`.

### `media`

One music player. On Linux a name in `player` is matched case-insensitively with the MPRIS bus name or identity, and `auto` is the first playing one, else the first found.

```jsonc
{ "player": "Spotify", "state": "playing", "title": "Windowlicker", "artist": "Aphex Twin", "album": "Windowlicker", "artwork": "https://i.scdn.co/image/ab67616d0000b273", "position": 83.2, "duration": 367.0, "players": ["Spotify", "Music"] }
```

`state` is `playing`, `paused`, `stopped` or `off` (not running, or nothing loaded; the other fields are then empty or `null`). `artwork` is the cover for an `image` widget, a file path or an http(s) URL, or `null`: Spotify gives its image URL; Music has no URL, so vestal writes the picture once per track to `artwork/` in its cache directory (`~/Library/Caches/Vestal`, the 40 most recent kept) and gives that path; on Linux it is MPRIS's `mpris:artUrl` from `playerctl metadata`, a `file://` URL turned into a path or an http(s) URL as it is (the `nowPlaying` preset draws it). The cover comes from the player, so `image` checks it like any address filled in from data: an http(s) URL on a private or loopback host and a file outside the cache and temp directories (`/tmp`, `~/.cache`, `$XDG_CACHE_HOME`, `$XDG_RUNTIME_DIR`) are not shown (`vestal docs widgets`). `players` lists the names this machine can see right now, which is how you find working `player` values: `vestal fetch media`. A name that exists on one OS only belongs in a `platform` block. The volume is in `system`'s `audio`.

On macOS the dashboard follows Spotify's and Music's own notifications, so a change of track or a pause shows at once. Between them the player is asked over AppleScript only for what a notification doesn't carry: a new track's cover (and, for Music, its position), and while it plays its position every 30 seconds, which runs on in between; a paused or stopped player isn't asked at all. `vestal fetch media` always asks the player.

### `claude`

The Claude plan's usage (Pro and Max), from Anthropic's usage endpoint or from `claude -p /usage`: `session` is the 5-hour window (`null` on a plan without one), `weekly` the week's (all models), `extra` the per-model weekly limits Claude Code lists (`label` is the name in parentheses). The old `path`, `fiveHourLimit` and `weeklyLimit` are accepted and ignored, with an info finding.

```jsonc
{ "session": { "percent": 25, "resetsAt": 1790547000, "resetsText": "Sep 27 at 7:10pm (America/Buenos_Aires)" },
  "weekly": { "percent": 59, "resetsAt": 1791064800, "resetsText": "Oct 3 at 7pm (America/Buenos_Aires)" },
  "extra": [{ "label": "Fable", "percent": 0, "resetsAt": 1791064800, "resetsText": "Oct 3 at 7pm (America/Buenos_Aires)" }],
  "updatedAt": 1790528602, "source": "cli", "plan": null }   // "source": "api" or "cli"
```

`percent` is a whole number 0-100, `resetsAt` and `updatedAt` epoch seconds, `resetsText` the reset as printed (a reset vestal can't read has `resetsAt: null`). A window may be `null`; one whose reset has passed reads `{"percent": 0, "resetsAt": null}` until the next fetch. With `backend: "auto"` (the default) vestal asks the usage endpoint with the access token of Claude Code's login (read from `$CLAUDE_CONFIG_DIR/.credentials.json`, `~/.claude` by default, on macOS also the keychain; never refreshed, written or logged), and runs `claude -p --no-session-persistence /usage` in its cache directory (no model call, no transcript) when there is no valid token or the endpoint fails; after a 429 it runs the command once, then asks neither until the wait is over (`Retry-After`, else 15 minutes). `source` says which answered. It refreshes every `5m` while shown, and on a show when its data is over a minute old. See `vestal docs ai-usage`.

### `codex`

The Codex plan's usage, in the same shape as `claude`, with `source: "codex"`, `plan` the plan's name, `resetsText` `null` and `extra` empty. vestal runs `codex app-server`, asks `account/rateLimits/read` over JSON-RPC and stops it; Codex's own login is used, and nothing of it is read. Windows are placed by length: up to a day is `session`, longer is `weekly`; a plan without a 5-hour window has `session: null`. It refreshes every `5m` while shown, and on a show when its data is over a minute old.

```jsonc
{ "session": { "percent": 12, "resetsAt": 1790547000, "resetsText": null }, "weekly": { "percent": 31, "resetsAt": 1791064800, "resetsText": null },
  "extra": [], "updatedAt": 1790528602, "source": "codex", "plan": "pro" }
```

### `astro`

The sun and moon for a place, computed offline (no network, no key) from `latitude` and `longitude`, for the local calendar day. The sun follows NOAA's solar calculator (sunrise and sunset for a 90.833 degree zenith, good to about a minute away from the poles); the moon counts the mean synodic month from a known new moon, so its phases are within about half a day of the real ones.

```jsonc
{ "latitude": 38.72, "longitude": -9.14, "date": "2026-09-27",
  "sunrise": 1790490535, "sunset": 1790533572, "solarNoon": 1790512053,   // epoch seconds; null in polar day or night
  "dayLength": 43036, "dayLengthChange": -150,                            // seconds; the change from yesterday
  "polar": null,                                                          // "day": the sun stays up, "night": it stays down
  "arc": [0, 1.4, 3.5, "..."], "peak": 49.52,                              // the sun's altitude in degrees, 49 samples from sunrise to sunset (null when polar); the highest of them
  "moon": { "phase": 0.542, "age": 16.0, "illumination": 98.2, "name": "Full moon",
            "nextFull": 1792971954, "nextNew": 1791696232, "daysToFull": 28.3, "daysToNew": 13.5 } }
```

`phase` is 0 (new) to 1, 0.5 full; `illumination` percent; the sun's position now is not stored, a widget works it out from `now` and `sunrise`/`sunset`.

`refresh` defaults to `10m` and `when` to `visible`; a dashboard shown with data older than a minute recomputes at once, and an open one also at local midnight. `sunMoon` draws it.

### `flake`

The inputs a Nix flake has locked, from `nix flake metadata --json <path>`, and optionally how far behind each GitHub input is. It runs `nix` (the flake's own lock is read; nothing is fetched or built), so `nix` must be on the daemon's `PATH` (`programs.vestal.extraPackages` under Nix); `vestal check-config --commands` lists it. A draft config runs it only with `--allow-commands`.

`behind` asks GitHub with one GraphQL request (`https://api.github.com/graphql`) for all inputs, authorized by `headers`: `{"Authorization": "Bearer {{ $secrets.github }}"}`. The branch is the one the flake follows (`original.ref`), else the repository's default branch. Inputs that are not on github.com, or are pinned to a revision, are not asked about. If GitHub fails, or there is no token, `behind` is `null` everywhere, the lock data is still delivered, and the source's note says why (`vestal sources`).

```jsonc
{ "path": "~/config",
  "inputs": [ { "name": "nixpkgs", "type": "github", "owner": "NixOS", "repo": "nixpkgs", "ref": "nixpkgs-unstable",
                "rev": "d233902339c02a9c334e7e593de68855ad26c4cb", "lastModified": 1778869304,
                "url": "https://github.com/NixOS/nixpkgs", "behind": 412 } ] }
```

`inputs` are the flake's direct inputs, sorted by name; one that follows another input's lock (`inputs.x.follows`) has no lock of its own and is left out. `type` is the locked type (`github`, `gitlab`, `git`, `tarball`, `path`, ...), `owner` and `repo` are `null` where the type has none, `ref` is the branch or tag the flake names (`null`: the default branch), `lastModified` is epoch seconds (when the locked revision was committed or published), and `behind` is a number of commits, `0` when level, `null` when not asked for or not answered. `vestal docs preset/flakeInputs` draws it.

### `foyer`

`{"type": "foyer", "url": "https://box.example.com"}` runs `foyer-api --host <url> /api/health` every 5 seconds while shown, and maps the payload with `foyer_health`. The data is the `system` shape. Any source whose `transform` produces the `system` shape works the same way: write a source template for another health agent (`vestal docs templates`) and name it in `systemHealth`'s `provider`.

### `diskUsage`

The size of each listed path, for the categories of `diskBreakdown`. It runs `sh` once with `du -sk` over the paths, at most once a day (`refresh: "24h"`, only while the dashboard is shown; the first read after a start can take minutes on a big tree, and `diskBreakdown` draws its plain bar until it lands), and gives:

```jsonc
[ { "label": "Developer", "bytes": 287762808832 } ]
```

A path that doesn't exist, or that `du` can't read at all, is left out; unreadable files inside a path are skipped.

```json
{ "sources": { "diskUsage": { "type": "diskUsage", "paths": [
  { "label": "Developer", "path": "~/Developer" },
  { "label": "Documents", "path": "~/Documents" },
  { "label": "Nix store", "path": "/nix" }
] } } }
```

Programs: `sh` and `du` (`vestal check-config --commands` lists them). Pass the source's name as `diskBreakdown`'s `usage`.

### `openMeteo`

[Open-Meteo](https://open-meteo.com/) (free, no key): `{"type": "openMeteo", "latitude": 38.72, "longitude": -9.14, "units": "metric"}` fetches the forecast every 30 minutes while shown, with 144 hours and six days. The `forecast` preset draws it.

```jsonc
{ "tz": "Europe/Lisbon", "temp": 21.4, "code": 3,                             // the place's time zone; now, in the units asked for; a WMO weather code
  "hours": [ { "time": 1790000000, "temp": 20.9, "rain": 15 } ],              // epoch seconds; the chance of rain in percent, null for an hour without one
  "days": [ { "time": 1789945200, "code": 61, "min": 16.2, "max": 23.8, "rain": 60 } ] }
```

### `github`

GitHub's GraphQL API: `POST https://api.github.com/graphql` with the token of the `github` secret as a Bearer header (`gh auth token` unless the config defines that secret, see Secrets), refreshed every 5 minutes while the dashboard is shown. The GitHub presets use it, and it is meant for your own queries too.

`body` replaces `query` and `variables`: `ciStatus` builds one with a repository field per repository.

The data is GitHub's answer, `{"data": …, "errors": …}`. GraphQL reports many failures as a 200 with `errors`, so a `transform` that needs `data` should fail when it is missing (`if .data == null then error(.errors[0].message) else … end`), which keeps the last good data on screen. The instance takes the common source keys (`refresh`, `when`, `timeout`, `transform`, ...).

```json
{
  "version": 1,
  "sources": {
    "me": { "type": "github", "query": "{ viewer { login repositories { totalCount } } }" }
  },
  "widgets": {
    "repos": { "type": "text", "source": "me", "text": "{{ .data.viewer.login }}: {{ .data.viewer.repositories.totalCount }} repositories" }
  },
  "views": { "main": { "children": ["clock", "repos"] } }
}
```

GitHub's GraphQL allows 5,000 points an hour; a query like the presets' costs one point, and a `visible` source asks only while the dashboard is shown.

## Data packs

These are built-in source templates too (`vestal docs templates`): one line in `sources` names an API or a program, and the data comes out in the shape a preset reads, so a widget does not depend on a tool's field names. They are `when: visible`, so one that nothing on screen reads is never fetched. The feed and market presets, `containers`, `tailnet` and `homeAssistant` use theirs by themselves when they have no `source`: `{ "type": "headlines" }` works with no `sources` entry. The programs they run are listed by `vestal check-config --commands` and `vestal capabilities`.

### `hackerNews`

The front page, from Algolia's Hacker News API (`https://hn.algolia.com/api/v1/search?tags=front_page`): one request, no key, and the points and comment counts in the answer. A story without a link points at its discussion. Firebase needs one request per story, and `hnrss.org` carries points and comments only as text inside each item's description.

`hackerNews`, `lobsters` and `rssFeed` give the same list, which the `headlines` preset shows in any mix; it also takes a `parse: "feed"` source as it is:

```jsonc
[ { "title": "Show HN: …", "link": "https://example.com/", "published": 1790000000,   // epoch seconds
    "source": "HN",                      // the badge: HN, Lobsters, or the feed's `name`
    "points": 412, "comments": 138 } ]   // null where the site has none (an RSS feed)
```

```json
{
  "version": 1,
  "sources": {
    "hn": { "type": "hackerNews" },
    "lobsters": { "type": "lobsters" },
    "blog": { "type": "rssFeed", "url": "https://example.com/feed.xml", "name": "Blog" }
  },
  "widgets": { "news": { "type": "headlines", "source": "hn", "also": ["lobsters", "blog"] } },
  "views": { "main": { "children": ["news"] } }
}
```

### `lobsters`

`https://lobste.rs/hottest.json`: `points` is the score, and a text post links to its page.

```jsonc
[ { "title": "…", "link": "https://example.com/", "published": 1790000000, "source": "Lobsters", "points": 41, "comments": 12 } ]
```

### `rssFeed`

Any RSS 2.0, Atom or JSON Feed URL, read with `parse: "feed"`.

```jsonc
[ { "title": "…", "link": "https://example.com/post", "published": 1790000000, "source": "Feed", "points": null, "comments": null } ]
```

### `coingecko`

Prices for some coins from CoinGecko's `/coins/markets` (no key; one request for all coins, so the free tier's rate limit is no concern at the 5-minute refresh), with the last 24 hourly prices of the 7-day sparkline as one day of history. `cryptoTicker` draws it.

```jsonc
[ { "id": "bitcoin", "symbol": "BTC", "name": "Bitcoin", "price": 84726, "currency": "usd",   // the code asked for
    "change24h": 0.58, "history": [84210, 84395, "..."] } ]                                   // percent; oldest first
```

### `yahooQuotes`

Today's quotes from Yahoo Finance's chart endpoint, `https://query1.finance.yahoo.com/v8/finance/spark`, for all symbols in one request. A symbol Yahoo doesn't know is left out. `watchlist` draws it.

```jsonc
[ { "symbol": "AAPL", "last": 254.3, "previousClose": 251.1, "change": 1.27,   // percent against the previous close
    "history": [251.4, 252.0, "..."], "time": 1790000000 } ]                    // the session's prices so far; when the last one was
```

The endpoint is not an official API (it needs no key or sign-up, and has worked unchanged for years, but Yahoo may change or block it) and quotes can be delayed by up to 15 minutes. Daily-only sources (Stooq) draw no intraday line, and the keyed ones (Finnhub, Alpha Vantage, Twelve Data) need a sign-up and have free tiers of a few calls a minute or a day, one call per symbol: to use one, write a source of your own (`http` with `{{ $secrets.x }}` in the URL, and a `transform` to this shape) and give it to `watchlist` as its `source`.

### `haStates`

Home Assistant's `GET <url>/api/states` with a long-lived access token, sent as `Authorization: Bearer <token>` from the secret named `homeAssistant` (the name is fixed; for another, write an `http` source of your own). Create the token in Home Assistant under your profile (Security, Long-lived access tokens) and keep it in a file: `"secrets": { "homeAssistant": { "file": "~/.config/vestal/secrets/home-assistant.token" } }`. The data is an object by entity id, such as `.["lock.front_door"].state`; `homeAssistant` draws it.

```jsonc
{ "lock.front_door": { "state": "locked", "attributes": { "friendly_name": "Front door" }, "lastChanged": 1790000000 } }
```

### `dockerPs`

`{"type": "dockerPs"}` runs `docker ps -a --format json` every 15 seconds while shown. Docker's one object per line and Podman's array both read. The data is a list of containers:

```jsonc
[ { "name": "jellyfin", "image": "jellyfin/jellyfin:10.10", "state": "running",
    "kind": "up",                // up, starting, unhealthy, restarting, paused, exited, failed, created
    "code": null,                // the exit code of an exited container
    "text": "up 12d" } ]         // the status, shortened: "up ~1h", "up 45s (unhealthy)", "exited (1) 2h ago"
```

`exited` is an exit code of 0, 130 (Ctrl-C) or 143 (a program that ended on the stop signal), `failed` any other. That includes 137, killed: `docker stop` ends a program that ignores the signal that way, but so does running out of memory, and `docker ps` doesn't say which. Podman's `stopped` state reads as `exited`.

### `dockerStats`

`docker stats --no-stream --format json`, every 15 seconds while shown, for running containers (Podman's `cpu_percent` and `mem_usage` read too). `containers` reads it once per row.

```jsonc
[ { "name": "jellyfin", "cpu": 14.02, "mem": 1288490188 } ]   // percent and bytes
```

### `tailscaleStatus`

`tailscale status --json` every 10 seconds while shown.

```jsonc
{ "state": "Running", "tailnet": "user@example.com",
  "devices": [ { "name": "nas", "ip": "100.64.0.2", "os": "linux",      // the first label of its MagicDNS name, or its host name; IPv4
                 "online": true, "self": false, "active": true,
                 "exitNode": false, "usingExit": false, "subnet": false, // offers to be one, is in use, advertises routes
                 "expired": false, "tags": [], "since": 1790000000, "lastSeen": null } ] }   // the last traffic, epoch seconds
```

This device is first, then the online ones, each group by name. Mullvad's exit nodes are left out unless one is in use, and so are the devices of people you shared one of yours with. `devices` is empty unless `state` is `Running`.

### `uptimeKuma`

`{"type": "uptimeKuma", "url": "https://status.example.com", "slug": "main"}` reads a public status page of an Uptime Kuma server: `/api/status-page/<slug>` for the monitors' names and the newest pinned incident (`notice`), and `/api/status-page/heartbeat/<slug>` for their beats, fetched together (the `also` key of `http`, `vestal docs sources`) every minute while shown. No login is needed, and only the monitors on that page are visible. Limits of the API: it returns the last 100 heartbeats of each monitor (50 in Uptime Kuma 1) and the uptime of the last 24 hours, nothing longer. So the 45 bars are the last 45 heartbeats (a check each, a few hours with a one-minute interval; `window` says `last 45 checks`), and `uptime` is the 24-hour figure. A monitor without heartbeats has no `uptime`. Pending and maintenance beats are yellow. The incident is the latest run of failed beats in what the API returns. The data has the shape that [`uptimeMonitors`](presets.md#uptimemonitors) draws:

```jsonc
{ "notice": null, "window": "last 45 checks",
  "services": [ { "name": "Website", "state": "up", "days": ["good", "bad", "..."], "uptime": 99.98, "incident": null } ] }
```

### `healthchecks`

`{"type": "healthchecks", "key": "{{ $secrets.healthchecks }}"}` lists the checks of a Healthchecks.io project (`/api/v3/checks/`, with the project's API key in `X-Api-Key`; a read-only key is enough); `url` points at a self-hosted server. The list endpoint has no history: there are no bars and no uptime percentage, and a row shows when the check last pinged (`pinged 3h ago`) instead. A check that is late (`grace`) is yellow and one that is down is red, each with an incident line. A late check's counts from when it was due. The API gives no such time for a check that is down, so its line counts from the last ping, whether that reported success or failure. Per-day history needs one request per check (`/api/v3/checks/<uuid>/flips/`), which a single source cannot make.

```jsonc
{ "notice": null, "window": null,
  "services": [ { "name": "Backup", "state": "up", "days": null, "uptime": null, "lastPing": 1790000000, "nextPing": 1790003600, "incident": null } ] }
```

### `aria2`

`{"type": "aria2"}` asks aria2's JSON-RPC (`http://localhost:6800/jsonrpc`, set `url` for another) for `aria2.tellActive` and `aria2.tellWaiting` in one batch request every 3 seconds while shown. With an `rpc-secret`, `auth` is `"token:{{ $secrets.aria2 }}"`. The data is the progress shape of [`transfers`](presets.md#transfers), with aria2's `gid` as `id`: active downloads first (speed, time left; `seeding` once a torrent is complete), then queued and paused ones. The name is the torrent's name or the file name. An RPC error (a wrong secret) fails the fetch and `vestal sources` shows its message. Finished and failed downloads are not listed. Enable the RPC server with `aria2c --enable-rpc`.

```jsonc
[ { "id": "2089b05ecca3d829", "name": "debian.iso", "percent": 42, "detail": "8.1 MB/s", "right": "3m 12s left", "icon": "download", "color": "accent" } ]
```
