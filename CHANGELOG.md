# Changelog

## Unreleased

- Fetched data in a popup stays data. A feed's text put into a popup with `{"expr": …}` or a template's parameter could contain expressions that vestal ran, open a local file on a click, or show a local picture. It is now drawn as it is and held to the same checks as outside a popup. So a popup can no longer take a whole widget, action or command, or the program a `run` starts, from `{"expr": …}`; `check-config` warns about computed `children`. A picture whose whole address is a popup's parameter may not be on your own network or outside the cache folders: put the fixed part of the address in the template's `src` and pass only the rest. A number now works as the `value` of a `stat` in a popup.
- A color that an expression reads from fetched data can't bring its own expression: `"color": {"expr": ".c"}` ran one that a feed put in `.c`. Colors written in the config, `{"expr"}` and `{"steps", "of"}` in a template's parameter included, work as before.
- An automatic key (a host's in `systemHealth`, a `"key": "auto"`) no longer takes a letter that the config's own `keys` or a view's `key` binds, as the docs said. On a machine named `apollo`, a top-level `a` opened that host instead of doing its own action.
- `~` and the default config, cache, secret and login paths follow `$HOME` when it is an absolute path, as commands already did. A service started with an unusual `$HOME` now looks for its config there.
- Linux: the library backgrounds (`theme.background`: `mesh`, `topo`, `stars`, `flow`, `rain`, `plasma`, `grain`, `sky`, `weather`, `load`, `artmesh`) draw again. They showed only the blurred desktop, or black.
- Linux: an output resized while its picture is taken for the blurred backdrop no longer ends vestal.
- A feed whose elements nest deeper than 256 levels now shows an error instead of ending vestal at every start.
- A calendar file with components nested deeper than 32 levels no longer ends vestal: they are skipped. A `DURATION` over a century is read as none.
- Linux: `vestal screenshot` without a running vestal no longer opens a window, takes the keyboard or shows the desktop in the picture, and never saves a blank or half-faded one. It waits up to 8 s for a slow start (3 s before).
- Linux: a screenshot of a shown dashboard no longer has the blurred desktop behind it, as the docs said.
- Linux: `vestal screenshot` takes `--background-time <seconds>` (default 14), as on macOS, and draws clock faces and `sky` at the time of `--at`, so the same data gives the same picture.
- The Nix flake no longer lists `x86_64-darwin` and `aarch64-linux`, which already failed to evaluate. Intel Macs keep the DMG and Homebrew.
- An expression's 50 ms limit counts CPU time, so widgets no longer fail at random while the machine is busy. The limit now also stops a very large array subtraction, `contains` or `indices`, which used to run for seconds.
- Linux: `render`, `gallery`, `screenshot` and the other one-shot commands use a quarter to half of the CPU they did.
- The promise about older configs is now: within `version: 1` every shipped name keeps working and keeps its meaning. How the presets look may change, with a note here. The docs used to say the original presets keep their look too.
- `vestal show`, `hide` and `toggle` on a `--headless` instance say `no window (running headless)`, not that the platform has no UI.
- Docs: the `enabled` example for views works (`$sources.calendar | length > 0`), `vestal docs functions` names the jq functions that are really missing, and `vestal docs config` has no broken table rows. They now warn against secrets in a command's arguments, which other local users can read, and about configs from strangers.
- `vestal claude-statusline` is retired. It no longer shows usage, only a notice; `--then <command>` still runs that command and prints its line. The Claude widgets don't use it and stay as they are. If `statusLine` in `~/.claude/settings.json` runs it, delete that entry or put your own command there.
- Home Manager: `programs.vestal.claudeStatusLine` is gone, and a configuration that still sets it, even to `false`, stops with a message: delete the setting. Activation takes vestal out of `~/.claude/settings.json` and keeps the command it chained.
- Linux: less work while the dashboard is shown: the mount table is read only when a path other than `/` is asked for, and with no player running `playerctl` is asked once a minute instead of every 3 seconds. A player that starts still shows up at once.
- Linux: started hidden (`vestal daemon`), vestal loads the graphics driver at the start, so the first opening is faster. The hidden process uses the memory for it from the start, not from the first opening.
- A source's `transform` may take 1,000,000 steps and 250 ms of CPU time instead of 100,000 and 50 ms. One that fails is reported in the diagnostics with its own code (`expr-limit`, for example).
- `commitActivity` works for busy repositories: the command counts the commits per day, so the transform no longer reads a line per commit. It now also needs `sort` and `uniq` on the daemon's `PATH`.
- `tailnet`: a device without a MagicDNS name no longer empties the widget, long addresses stay on one line, unused Mullvad exit nodes are left out, and a logged-out Tailscale reads `Tailscale is logged out`, not `needslogin`.
- `uptimeMonitors`: the line under the rows shows an incident that is still going on before a later one that is over, and a down service before a late one. A down Healthchecks check gets that line, Uptime Kuma 2.1's pinned notices show again, and a monitor without heartbeats no longer reads 0.00%.
- `backups`: an ISO 8601 `next` shows as `next 02:00`, as the docs said, and an `expectEvery` that can't be read falls back to the widget's (or a day) instead of turning the late warning off.
- `containers`: a container that ended on a stop signal (exit code 130 or 143) is no longer red, and Podman's `stopped` state counts as exited.
- `transfers`: two downloads with the same file name are two rows of their own. The progress shape takes an optional `id`.
- `watchlist`: the last quote's time is never in the future (a coin or a currency showed the end of its day), a list with both open and closed markets says `some markets open`, and a market counts as open for 30 minutes after its last quote (20 before), as quotes may be 15 minutes late.
- `cryptoTicker`: a coin under $0.01 shows three significant digits instead of `$0.0000`, one without a price shows `–`, and the sign follows the `currency` of the `coingecko` source (`€`, `£`, `CHF`) unless the widget's own `currency` is set.
- `yahooQuotes` and `coingecko` escape symbols in the URL, so `M&M.NS` works.
- `headlines`: the `also` sources show when the first source fails, and a story that several sources have is listed once.
- `homeAssistant`: an unavailable or unknown sensor reads `Unavailable`, not `Unavailable°C`.
- `homeAssistant`: binary sensors read `Open` or `Closed`, `Connected` or `Disconnected` and so on by their device class instead of `On` or `Off`, and take the color of that word: a closed door is `good`, a connected router too. `colors` and `stateColors` written for `on` and `off` keep working. Timestamp sensors read `in 3h`, and `since` names the day, or after six days the date.
- macOS: `vestal screenshot` fails with a message when the background can't be drawn (no Metal, for example), instead of leaving it out of the picture. `--background transparent` leaves it out.
