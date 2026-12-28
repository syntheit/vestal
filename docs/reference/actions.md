# Actions

A widget's `action` runs when it is clicked, and when its `key` is pressed. Key bindings (`keys`) and table rows (`rowAction`) take actions too. An action is an object with exactly one action key, or a list of them, run in order. Text fields are evaluated when the action runs, in the widget's scope, so in a list row `.` is the row's item.

| Action | Fields | What happens | Hides the dashboard |
|---|---|---|---|
| `run` | The value **is** the argv, a list of text: `{"run": ["gh", "pr", "view", "--web", "{{ .url }}"]}`. Siblings: `timeout` (`"30s"`), `env` (object of text), `optimistic` (expr), `refreshAfter` | Runs the program without a shell, in the background, and kills it if it is still running after `timeout` (30 seconds by default). To start a program that stays open, let a shell put it in the background: `["sh", "-c", "kitty &"]`. A leading `~/` expands. When the program exits, the widget's source is fetched again (`refreshAfter`: `false`, a name, or a list of names instead). `optimistic` computes data that replaces the source's at once, until its next fetch: `. + {exists: (.exists \| not)}`. | no |
| `request` | text: an `http` or `https` address. Siblings: `method` (`POST` by default, or `PUT`, `PATCH`, `DELETE`, `GET`), `headers` (object of text), `body` (text, or JSON sent as `application/json`), `timeout`, `optimistic`, `refreshAfter` | Sends an HTTP request, the way to switch a light or call any web service (below). `headers` and `body` can hold `{{ $secrets.<name> }}`. `timeout`, `optimistic` and `refreshAfter` are those of `run`. An answer other than 2xx is a failure; what a good one says is ignored. | no |
| `open` | text: a URL or a path | `open` on macOS, `xdg-open` on Linux, with no time limit. When vestal runs as a systemd service, the program gets a scope of its own, so it stays open when vestal stops. A target written with a `{{ }}` hole may carry fetched data, so it opens only `http:`, `https:` and `mailto:` links (lowercase, no spaces); anything else is refused with an error. A literal target is not restricted. | yes |
| `copy` | text | Puts the text on the clipboard (the UI does it). | no |
| `refresh` | a source name, a list of names, `"*"` (all), or `true` (the widget's source) | Fetches now. | no |
| `view` | a view name | Switches to that view. | no |
| `popup` | a widget, plus `width` (default 520) | Opens a popup with that widget. `{"expr": …}` values in its fields are evaluated now, in the clicked widget's scope, and so are the `{{ }}` holes of a template's data parameters; its own expressions stay live. What they give is data: text is drawn as it is, `open` and `image` hold it to the rules for a target or `src` with a hole, and it can't be a widget, an action, a whole `run` or `env`, the first item of a `run` (the program), or a source definition. It can be a later item of a `run`. The popup's widgets may have inline sources of their own, templates' and presets' included (`{"popup": {"type": "containers"}}`): they are fetched while the dashboard is shown, unless their `when` says otherwise. A template parameter that its source reads needs a value written in the config: with a computed one the source is never fetched, and `vestal render --press` reports `unknown-source`. | no |
| `close` | `true` | Closes the popup. | no |
| `media` | `playPause`, `next` or `previous`; `source` (default: the widget's source) | Controls the player of a `media` source: AppleScript on macOS, `playerctl` on Linux. | no |
| `audio` | `toggleMute`, `volumeUp` or `volumeDown` | The default output, in steps of 5: CoreAudio on macOS, `wpctl` on Linux. | no |
| `timer` | `start`, `pause`, `toggle`, `reset` or `skip`; `source` (default: the widget's) | Controls the process's pomodoro timer (the `timer` source), then fetches that source. Without one, as in the global `keys`, the lengths and `notify` are those of the `timer` source last shown or acted on. `reset` puts the phase back to its full length, and when it already is, starts the whole cycle over; `skip` moves to the next phase, running if this one was. | no |
| `toggleTodo` | text: the markdown file. Siblings `line` (from 1), `match` (the task's text) and `hash` (the file's hash as it was read: `{{ $data.hash }}` of a `parse: "checklist"` file source) | Ticks the task on that line off, `[ ]` to `[x]`, or with `"done": "false"` unticks it, and fetches the source. It writes the file, narrowly (below). | no |
| `toggleHabit` | text: a habit's name. Siblings `date` (`YYYY-MM-DD`), `done` (text: `false` clears the day, anything else marks it), `source` (default: the widget's) | Adds that date to the habit's `days`, or takes it out, in the JSON file that the `file` source reads, and fetches the source (below). | no |
| `hide` | `true` | Hides the dashboard. | |

`toggleTodo` and `toggleHabit` write a file of yours, the only actions that do.

`toggleTodo` does it only in this one way: the byte between `[` and `]` of one line changes from a space to `x`, or back. Every other byte stays as it was. Which way comes from `done` (text), not from the file: `{{ .done | not }}` is the opposite of what the row showed, so a second press doesn't undo the first. Nothing is written unless the file still has the size and SHA-256 `hash` said it had when it was read, and the line is still the task named by `match` and not yet as `done` says; otherwise the action stops, writes nothing and says why (`todo.md changed since it was read`). The new content is written to a temporary file in the same directory with the original's permissions, the original is compared once more, and the temporary file is renamed over it: a reader sees the old file or the new one, never half of one. A symbolic link is followed, the file it points to is replaced. The `todoFile` preset uses it (`vestal docs preset/todoFile`):

```json
{
  "version": 1,
  "sources": { "todo": { "type": "file", "path": "~/notes/todo.md", "parse": "checklist", "refresh": "10s" } },
  "widgets": {
    "tasks": {
      "type": "list", "source": "todo", "items": ".items | map(select(.done | not)) | .[:5]", "rowId": ".line",
      "row": {
        "type": "text", "text": "{{ .text }}", "key": "auto",
        "action": { "toggleTodo": "{{ $data.path }}", "line": "{{ .line }}", "match": "{{ .text }}", "hash": "{{ $data.hash }}" }
      }
    }
  },
  "views": { "main": { "children": ["tasks"] } }
}
```

A `request` that finishes a task by its id, with a token from `secrets`:

```json
{
  "version": 1,
  "secrets": { "tasks": { "file": "~/.config/vestal/secrets/tasks.token" } },
  "sources": {
    "tasks": { "type": "http", "url": "https://tasks.example.com/api/open", "headers": { "Authorization": "Bearer {{ $secrets.tasks }}" } }
  },
  "widgets": {
    "tasks": {
      "type": "list", "source": "tasks", "items": ".", "rowId": ".id",
      "row": {
        "type": "text", "text": "{{ .title }}",
        "action": {
          "request": "https://tasks.example.com/api/tasks/{{ .id }}/close",
          "headers": { "Authorization": "Bearer {{ $secrets.tasks }}" },
          "body": { "closedFrom": "vestal" },
          "optimistic": "$data | map(select(.id != $item.id))"
        }
      }
    }
  },
  "views": { "main": { "children": ["tasks"] } }
}
```

- Where it goes is the config's own text, so that data can't send a token elsewhere. Write out the scheme, host and port. In a template they can come from a parameter: `"{{ $url }}/api"`, when `url` has a value written in the config. A parameter whose value has a `{{ }}` hole or an `{"expr"}`, `vars`, a function, a row or the values a popup gets at a click don't count: `check-config` reports `request-origin`, and nothing is sent. Neither may the address have a user name in it.
- A hole after that stays in its place: its value is escaped, `/` included, so `../x` is one segment of the path. A value that is empty or `..` there stops the request.
- A redirect is followed only on the same scheme, host and port.
- Each hole is evaluated once, when clicked: data that holds `{{ $secrets.x }}` is sent as that text. A hole with `$secrets` or `$env` can't read data too; put the data in a hole beside it. A hole that fails stops the request.
- A hole gives text: `"level": "{{ .n }}"` sends `"5"`. For a number write the body as text, `"body": "{\"level\": {{ .n | tojson }}}"`, with a `Content-Type` header. `tojson` keeps the value a single one: without it, data could add members of its own to the body. An `{"expr"}` in `headers` or `body` is not computed.
- No secret is shown: `check-config --commands` lists the host and the names of the secrets it gets, `press --dry-run` and a `confirm` show the holes as written.

`toggleHabit` changes the file as it is at that moment, so an edit made since it was read is kept. It adds or removes one date in the `days` of the one habit with that name, in the text, and every other byte stays as it was; a day that is already as `done` says writes nothing. The file is replaced in one step, as above. Its path is that of the source, never the action's; a source that isn't a `file` can't be written. The `habits` preset uses it (`vestal docs preset/habits`). A key that marks today:

```json
{
  "version": 1,
  "sources": { "habits": { "type": "file", "path": "~/.local/share/vestal/habits.json" } },
  "keys": { "r": { "toggleHabit": "Run", "date": "{{ now | fmt_time(\"yyyy-MM-dd\") }}", "source": "habits" } }
}
```

Every action also takes `hide` (a boolean) to override that default: `{"open": "…", "hide": false}`. Use a list for several effects:

```json
{
  "type": "text",
  "text": "{{ .title }}",
  "action": [ { "copy": "{{ .url }}" }, { "open": "{{ .url }}", "hide": false } ]
}
```

Give an action that is hard to undo a `confirm`, a text, and it asks first:

```json
{
  "type": "text",
  "text": "{{ .Names }}",
  "action": { "run": ["docker", "restart", "{{ .Names }}"], "confirm": "Restart {{ .Names }}?" }
}
```

The question opens as a popup, in place of an open one, with what will run under it: `run docker restart web`. (A command is cut after 12 lines, and its `env` is not listed.) `enter` or a click on Yes does exactly that, also when the row has changed or gone since; only `optimistic` works on the source's data as it is by then. `escape` drops it, and so does whatever closes a popup: another popup, a change of page, the dashboard hiding, a reload of the config. In a list of actions, those before the one with `confirm` run at once, and those after it wait for the answer too. A held key never answers. Use it for one action at a time: a second `confirm` further on in the list asks again. In a template, a `{"param": …}` that is `null` removes the `confirm`, as it does any key, and the action doesn't ask; a text around it (`"confirm": "Restart {{ $name }}?"`) always does.

A `run` that toggles something and shows it at once (the privacy toggle of the `systemBar` preset works this way):

```json
{
  "version": 1,
  "widgets": {
    "dnd": {
      "type": "text",
      "source": { "type": "file", "path": "~/.cache/dnd-on", "parse": "exists", "refresh": "5s" },
      "icon": { "expr": "if .exists then \"bell-slash\" else \"bell\" end" },
      "text": "{{ if .exists then \"Do not disturb\" else \"Notifications on\" end }}",
      "key": "d",
      "action": { "run": ["~/bin/toggle-dnd"], "optimistic": ". + {exists: (.exists | not)}" }
    }
  },
  "views": { "main": { "children": ["clock", "dnd"] } }
}
```

An action that fails says why in a line at the top of the view, in `diagnostics` and in the log. The line goes when the dashboard hides, or when an action of a later click or key succeeds. One that fails after the dashboard has hidden, such as a link that would not open, is there the next time it shows. Only `run`, `request`, `open`, `toggleTodo` and `toggleHabit` say whether they worked.

A key that is held down runs its action once. Only moving through the pages, `view` and the volume steps of `audio` go on. `"repeat": true` makes any action go on, and `"repeat": false` stops one that would:

```json
{
  "version": 1,
  "keys": {
    "up": { "run": ["brightnessctl", "set", "5%+"], "repeat": true },
    "down": { "run": ["brightnessctl", "set", "5%-"], "repeat": true }
  }
}
```

Nothing runs from `vestal render`, `vestal eval` or `vestal check-config`: `vestal render --press <key>` only opens popups and questions, and switches views. `vestal check-config --commands` lists the programs a config can run, `run` actions included, with what triggers each one, and the addresses that its links open and its `request` actions ask (`vestal docs cli`).
