# Recipes

Complete configs for common requests: those below, and those of section 5 of `vestal docs agents`. Each one merges over the built-in defaults, passes `vestal check-config` with no errors or warnings, and renders with `diagnostics: 0`: vestal's tests check every one against fixture data.

Print one with `vestal docs recipe/<name>`. To use it, merge the parts you need into the user's config and keep their other widgets in `views.main.children`.

## Complete recipes

### Recipe `crypto`: a price with its 24 h change and sparklines

User: *"Show BTC and ETH with the 24h change and a small chart."*

```json
{
  "version": 1,
  "sources": {
    "prices": {
      "type": "http",
      "url": "https://api.coingecko.com/api/v3/simple/price?ids=bitcoin,ethereum&vs_currencies=usd&include_24hr_change=true",
      "refresh": "5m"
    },
    "btcDay": {
      "type": "http",
      "url": "https://api.coingecko.com/api/v3/coins/bitcoin/market_chart?vs_currency=usd&days=1",
      "refresh": "30m",
      "transform": ".prices | map(.[1])"
    }
  },
  "widgets": {
    "crypto": {
      "type": "section",
      "title": "Crypto",
      "children": [
        {
          "type": "grid",
          "columns": [ { "width": 170 }, { "width": "fill" } ],
          "gap": 16,
          "rowGap": 12,
          "children": [
            { "type": "stat", "source": "prices", "label": "BTC", "value": ".bitcoin.usd", "format": "thousands", "prefix": "$", "delta": ".bitcoin.usd_24h_change" },
            { "type": "sparkline", "source": "btcDay", "values": ".", "height": 36, "fill": "accent@0.15", "dot": true, "color": { "expr": "if ($data | last) >= ($data | first) then \"good\" else \"bad\" end" } },
            { "type": "stat", "source": "prices", "label": "ETH", "value": ".ethereum.usd", "format": "thousands", "prefix": "$", "delta": ".ethereum.usd_24h_change" },
            { "type": "sparkline", "source": "prices", "value": ".ethereum.usd", "history": { "size": 288 }, "height": 36, "color": "purple" }
          ]
        }
      ]
    }
  },
  "views": { "main": { "children": ["clock", "systemBar", "crypto", "agenda"] } }
}
```

- The `cryptoTicker` preset does this in one line (`vestal docs preset/cryptoTicker`); build it by hand for another layout.
- `stat` shows the value and a colored `▲`/`▼` delta. The BTC chart comes from the API's own series (`btcDay`, reshaped by `transform`), so it is full at once; the ETH chart is recorded by vestal (`value` + `history`) and fills in over the next fetches, kept across restarts.
- Check: `vestal fetch prices --config /tmp/vestal-draft.json --shape` shows `.bitcoin.usd number  84726` and `.bitcoin.usd_24h_change number  0.576…`. The render has `text "$84,726" size=24` and `text "▲0.58%" size=11 color=good`.
- Tell the user the ETH sparkline needs a few fetches (5 minutes apart) before it draws.

### Recipe `home-assistant`: Home Assistant sensors, with the token kept out of the config

User: *"Show living-room temperature, the front door, and all humidity sensors from Home Assistant."*

```json
{
  "version": 1,
  "secrets": { "homeAssistant": { "file": "~/.config/vestal/secrets/home-assistant.token" } },
  "functions": { "num": ".state | tonumber? // null" },
  "sources": {
    "ha": {
      "type": "http",
      "url": "http://homeassistant.local:8123/api/states",
      "headers": { "Authorization": "Bearer {{ $secrets.homeAssistant }}" },
      "refresh": "1m",
      "transform": "map({ key: .entity_id, value: { state: .state, name: .attributes.friendly_name, unit: (.attributes.unit_of_measurement // \"\") } }) | from_entries"
    }
  },
  "widgets": {
    "home": {
      "type": "section",
      "title": "Home",
      "source": "ha",
      "children": [
        {
          "type": "grid",
          "columns": 3,
          "gap": 16,
          "rowGap": 14,
          "children": [
            { "type": "stat", "size": "sm", "label": "Living room", "input": ".[\"sensor.living_room_temperature\"]", "value": "num", "format": "fixed:1", "suffix": "°C", "color": { "steps": [[0, "cyan"], [18, "text"], [26, "warn"]] } },
            { "type": "stat", "size": "sm", "label": "Bedroom", "input": ".[\"sensor.bedroom_temperature\"]", "value": "num", "format": "fixed:1", "suffix": "°C", "color": { "steps": [[0, "cyan"], [18, "text"], [26, "warn"]] } },
            { "type": "stat", "size": "sm", "label": "Front door", "input": ".[\"binary_sensor.front_door\"]", "value": "if .state == \"on\" then \"Open\" else \"Closed\" end", "color": { "expr": "if .state == \"on\" then \"warn\" else \"good\" end" } },
            { "type": "stat", "size": "sm", "label": "Solar", "input": ".[\"sensor.solar_power\"]", "value": "num", "format": "compact", "suffix": " W" },
            { "type": "stat", "size": "sm", "label": "Grid", "input": ".[\"sensor.grid_power\"]", "value": "num", "format": "compact", "suffix": " W", "color": { "steps": [[-100000, "good"], [0, "text"], [3000, "bad"]] } },
            { "type": "stat", "size": "sm", "label": "Washer", "input": ".[\"sensor.washer_status\"]", "value": ".state", "when": ".state != \"off\"" }
          ]
        },
        {
          "type": "list",
          "direction": "grid",
          "columns": 3,
          "gap": 12,
          "spaceBefore": 14,
          "items": "to_entries | map(select(.key | startswith(\"sensor.\") and endswith(\"_humidity\"))) | map(.value)",
          "sortBy": ".name",
          "row": { "type": "stat", "size": "sm", "label": "{{ .name }}", "value": "num", "format": "percent" }
        }
      ]
    }
  },
  "views": { "main": { "children": ["clock", "systemBar", "home", "agenda", "weather"] } }
}
```

- For tiles with the states in words and a click that toggles, use the `homeAssistant` preset.
- First ask the user to create a long-lived token in Home Assistant (Profile → Security) and save it to `~/.config/vestal/secrets/home-assistant.token` (mode 600). Never paste it into the config.
- The `transform` turns Home Assistant's array into a map by entity id, so widgets say `.["sensor.x"]`. Find the ids with `vestal eval 'keys | map(select(test("temperature|door|humidity")))' --source ha --config /tmp/vestal-draft.json`.
- `functions.num` is a helper every widget can call. The second grid is data-driven: every `*_humidity` sensor, sorted by name.
- `vestal fetch ha` fails with an HTTP error if the token is wrong; the error never contains the token.

### Recipe `headlines`: headlines from RSS and a JSON API

User: *"Top Hacker News and Lobsters stories, click to open."*

```json
{
  "version": 1,
  "sources": {
    "hn": { "type": "http", "url": "https://hnrss.org/frontpage?points=100", "parse": "feed", "refresh": "15m" },
    "lobsters": {
      "type": "http",
      "url": "https://lobste.rs/hottest.json",
      "refresh": "15m",
      "transform": "map({ id: .short_id, title, url: (if .url == \"\" then .comments_url else .url end), date: (.created_at | to_epoch), tags })"
    }
  },
  "widgets": {
    "news": {
      "type": "section",
      "title": "Headlines",
      "children": [
        {
          "type": "list",
          "source": "hn",
          "items": ".items",
          "limit": 6,
          "rowId": ".id",
          "gap": 6,
          "row": {
            "type": "row",
            "gap": 10,
            "width": "fill",
            "action": { "open": "{{ .url }}" },
            "children": [
              { "type": "badge", "text": "HN", "color": "orange" },
              { "type": "text", "text": "{{ .title }}", "width": "fill", "lines": 1 },
              { "type": "text", "text": "{{ .date | fmt_relative }}", "style": { "size": 11, "color": "dim" } }
            ]
          }
        },
        {
          "type": "list",
          "source": "lobsters",
          "items": ".",
          "filter": ".tags | any(. == \"meta\") | not",
          "limit": 4,
          "rowId": ".id",
          "gap": 6,
          "spaceBefore": 10,
          "row": {
            "type": "row",
            "gap": 10,
            "width": "fill",
            "action": [ { "open": "{{ .url }}" } ],
            "children": [
              { "type": "badge", "text": "L", "color": "red" },
              { "type": "text", "text": "{{ .title }}", "width": "fill", "lines": 1 },
              { "type": "text", "text": "{{ .tags | join(\", \") }}", "lines": 1, "style": { "size": 11, "color": "dim" } }
            ]
          }
        }
      ]
    }
  },
  "views": { "main": { "children": ["clock", "systemBar", "news", "agenda", "weather"] } }
}
```

- The `headlines` preset does this in one line, with points, comments and keys (`vestal docs preset/headlines`).
- `parse: "feed"` reads RSS, Atom or JSON Feed as one shape (`.items[]` with `title`, `url`, `date`, `id`). The Lobsters JSON API is reshaped into the same fields by `transform`.
- Check: `vestal fetch hn --config /tmp/vestal-draft.json --shape` shows `.items[].title string` and `.items[].date number`.

### Recipe `docker`: containers from a command, restarted by a click

User: *"List my Docker containers; clicking one restarts it, but ask first."*

```json
{
  "version": 1,
  "sources": {
    "containers": {
      "type": "command",
      "argv": ["docker", "ps", "--all", "--format", "json"],
      "parse": "lines",
      "transform": "map(fromjson)",
      "refresh": "1m",
      "when": "visible"
    }
  },
  "widgets": {
    "docker": {
      "type": "section",
      "title": "Containers ({{ map(select(.State == \"running\")) | length }} running)",
      "source": "containers",
      "children": [
        {
          "type": "list",
          "items": ".",
          "sortBy": ".Names",
          "limit": 8,
          "rowId": ".ID",
          "gap": 6,
          "empty": "No containers",
          "row": {
            "type": "row",
            "gap": 10,
            "width": "fill",
            "action": {
              "run": ["docker", "restart", "{{ .Names }}"],
              "confirm": "Restart {{ .Names }}?",
              "timeout": "60s",
              "optimistic": "$data | map(if .ID == $item.ID then . + {State: \"restarting\", Status: \"Restarting\"} else . end)"
            },
            "children": [
              { "type": "icon", "name": "circle", "weight": "fill", "size": 7, "color": { "expr": "{running: \"good\", restarting: \"warn\"}[.State] // \"bad\"" } },
              { "type": "text", "text": "{{ .Names }}", "width": 160, "lines": 1, "style": { "font": "mono", "size": 12 } },
              { "type": "text", "text": "{{ .Image }}", "width": "fill", "lines": 1, "style": { "size": 12, "color": "subtle" } },
              { "type": "text", "text": "{{ .Status }}", "style": { "size": 11, "color": "dim" } }
            ]
          }
        }
      ]
    }
  },
  "views": { "main": { "children": ["clock", "systemBar", "docker", "agenda"] } }
}
```

- `docker ps --format json` prints one JSON object per line: `parse: "lines"` then `transform: "map(fromjson)"`. The source is `visible`: docker is only asked while the dashboard is shown.
- The row's `run` action restarts the container without a shell. `optimistic` shows it as restarting at once (it replaces the source's data until the next fetch), and the source is fetched again when `docker restart` exits.
- `confirm` asks first, with the command under the question; `enter` or a click on Yes runs it, `escape` drops it.
- Tell the user: a click on a container asks whether to restart it; `docker` must be on the daemon's PATH.
- To only watch them, with state, CPU and memory, use the `containers` preset: `{"type": "containers"}`.

### Recipe `quick-capture`: a key that adds a task to a to-do file

User: *"Let me press a key, type a task, and have it land in my to-do list."*

```json
{
  "version": 1,
  "sources": {
    "todo": { "type": "file", "path": "~/notes/todo.md", "parse": "checklist", "watch": true, "refresh": "10s", "when": "visible" }
  },
  "widgets": {
    "todo": { "type": "todoFile", "source": "todo", "title": "To do" },
    "capture": {
      "type": "text",
      "icon": "plus",
      "text": "New task (ctrl+n)",
      "style": { "size": 12, "color": "subtle" },
      "key": "ctrl+n",
      "action": { "run": ["~/bin/capture-task", "~/notes/todo.md"], "hide": true, "timeout": "10m" }
    }
  },
  "views": { "main": { "children": ["clock", "systemBar", "todo", "capture", "agenda"] } }
}
```

vestal has no text field, so a program asks. Save this as `~/bin/capture-task` and make it executable (`chmod +x`):

```sh
#!/bin/sh
# capture-task <file>: asks for one line and adds it to a markdown checklist
file=$1
if [ "$(uname)" = Darwin ]; then
  task=$(osascript -e 'tell me to activate' -e 'text returned of (display dialog "New task" default answer "")') || exit 0
else
  task=$(zenity --entry --title "New task" --text "New task") || exit 0
fi
[ -n "$task" ] || exit 0
mkdir -p "$(dirname "$file")"
[ -z "$(tail -c 1 "$file" 2>/dev/null)" ] || echo >> "$file"   # the last line had no line break
printf -- '- [ ] %s\n' "$task" >> "$file"
```

- `hide: true` hides the dashboard first: the prompt would be behind it. `timeout` leaves time to type; the default is 30 seconds.
- The task goes to the end of the file, so in a file with headings it lands under the last one. The next time the dashboard is shown, the file is read again.
- Another prompt program works the same, if it prints the line it got: `fuzzel --dmenu --lines 0 --prompt "Task: " </dev/null`, for example.
- Tell the user: `ctrl+n` or a click runs `~/bin/capture-task`, which appends to `~/notes/todo.md`. On Linux it needs `zenity` on the daemon's PATH (Nix: `programs.vestal.extraPackages = [ pkgs.zenity ];`).

### Recipe `tasks`: tasks from a phone or a CalDAV server

User: *"Show the tasks I keep on my phone, and let me tick them off."*

```json
{
  "version": 1,
  "sources": {
    "tasks": {
      "type": "command",
      "argv": ["todo", "--porcelain", "list"],
      "transform": "map({ id, title: .summary, due, list })",
      "refresh": "1m",
      "when": "visible"
    }
  },
  "widgets": {
    "tasks": { "type": "section", "title": "Tasks ({{ $sources.tasks | length }})", "children": ["taskList"] },
    "taskList": {
      "type": "list",
      "source": "tasks",
      "items": ".",
      "sortBy": "[.due == null, .due, .title]",
      "limit": 8,
      "rowId": ".id",
      "gap": 6,
      "empty": "Nothing to do",
      "row": {
        "type": "row",
        "gap": 10,
        "width": "fill",
        "action": {
          "run": ["todo", "done", "{{ .id }}"],
          "confirm": "Done: {{ .title }}?",
          "optimistic": "$data | map(select(.id != $item.id))"
        },
        "children": [
          { "type": "icon", "name": "circle", "size": 9, "color": "accent" },
          { "type": "text", "text": "{{ .title }}", "width": "fill", "lines": 1 },
          { "type": "text", "text": "{{ .list }}", "style": { "size": 11, "color": "dim" } },
          {
            "type": "text",
            "when": ".due != null",
            "text": "{{ .due | fmt_time(\"d MMM\") }}",
            "style": { "size": 12, "color": { "expr": "if .due < now then \"bad\" elif .due < now + 86400 then \"warn\" else \"subtle\" end" } }
          }
        ]
      }
    }
  },
  "platform": {
    "macos": {
      "sources": {
        "tasks": {
          "argv": ["reminders", "show-all", "--format", "json"],
          "transform": "map({ id: .externalId, title, due: (.dueDate | to_epoch), list })"
        }
      },
      "widgets": {
        "taskList": { "row": { "action": { "run": ["reminders", "complete", "{{ .list }}", "{{ .id }}"] } } }
      }
    }
  },
  "views": { "main": { "children": ["clock", "systemBar", "tasks", "agenda"] } }
}
```

- vestal reads events over CalDAV, not tasks, so a to-do program does the reading. On Linux that is [todoman](https://todoman.readthedocs.io/) (`todo`) over the files that vdirsyncer keeps in step with Nextcloud, Radicale or Fastmail. On macOS it is [reminders-cli](https://github.com/keith/reminders-cli) (`reminders`), which reads Apple Reminders.
- The user sets up the program first: `todo list` or `reminders show-all` must print the tasks in a terminal. macOS also has to let vestal read Reminders (System Settings, Privacy & Security): `vestal fetch tasks --allow-commands` on the draft shows whether it does.
- Both answers are mapped to `{id, title, due, list}`, so the widget is the same on both. Another program needs only its own `argv`, `transform` and `run`.
- Tell the user: a click on a task asks whether it is done, and `enter` marks it so (todoman has no undo). With vdirsyncer the phone sees it at the next `vdirsyncer sync`.
