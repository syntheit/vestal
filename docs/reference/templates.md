# Templates

A template is a named, parameterized widget (or source) written in the config. Using one looks like using any widget type: `{"type": "<template>", "<param>": value, …}`. The built-in presets are templates too (`vestal docs presets`); `vestal print-config --templates` prints every template, built-ins included, and `vestal print-config --expanded` shows what each widget becomes.

## Defining one

```json
{
  "version": 1,
  "templates": {
    "metric": {
      "description": "A labeled percentage bar with a threshold color",
      "params": {
        "label": { "type": "text", "required": true },
        "value": { "type": "expr", "required": true, "description": "0-100" },
        "warn": { "type": "number", "default": 70 },
        "bad": { "type": "number", "default": 90 }
      },
      "widget": {
        "type": "progress",
        "label": { "param": "label" },
        "labelWidth": 40,
        "value": { "param": "value" },
        "color": { "expr": "$value | step([[0, \"good\"], [$warn, \"warn\"], [$bad, \"bad\"]])" }
      }
    }
  },
  "widgets": {
    "cpu": { "type": "metric", "source": "system", "label": "CPU", "value": ".cpu.percent" },
    "disk": { "type": "metric", "source": "system", "label": "Disk", "value": ".disks[0].percent", "warn": 80, "bad": 95 }
  },
  "views": { "main": { "children": ["clock", "cpu", "disk"] } }
}
```

A template has:

| Key | |
|---|---|
| `description` | Shown by `vestal docs` and in `vestal schema --config`. |
| `params` | Name → `{ "type", "default", "required", "description", "enum" }`. |
| `widget` or `source` | The body: exactly one of the two. |
| `override` | `true` to replace the built-in template of the same name (below). |

Parameter types: data types `string`, `number`, `integer`, `boolean`, `array`, `object`, `any`, `duration`, `color`, `icon`, `source`, and code types `expr`, `text`, `widget`, `widgets`.

## How a template expands

Templates are expanded once, when the config loads, before anything is checked or drawn.

1. An object that is exactly `{"param": "<name>"}` is replaced, anywhere in the body, by the parameter's value (or its `default`). `{"param": "privacy.command"}` reaches into an object parameter. A `default` may hold `{"param": …}` too: `"count": {"default": {"param": "limit"}}` takes the other parameter's value or its default, which must be a plain one, and a `source` can default to a definition made from the other parameters.
2. When that value is `null` or absent, the enclosing key (or array element) is removed, as if never written.
3. A `{"param": …}` array element whose value is an array is spliced in place: `"children": [header, {"param": "children"}]`.
4. Data parameters are also bound as `$<name>` (and all together as `$params`) in every expression and text field of the body, and in its source-definition text. Code parameters (`expr`, `text`, `widget`, `widgets`) are only substituted, never bound, so an `expr` parameter named `value` doesn't hide the node's `$value`. A computed value (`{"expr": …}`, or a color's `steps` with `of`) that the body reads as `$<name>` is evaluated on the data of the instance, after its `source` and `input`, so it can't use `$value` (check-config warns). One that is only put in place with `{"param": …}` is evaluated there, and may. An expression given to an instance sees that instance's own parameters first, defaults included, and then those of the template around it. Only a computed parameter's own name is the one around it: `"color": {"expr": "$color"}` passes the outer `color` on.
5. Common widget fields on the instance (`source`, `when`, `width`, `spaceBefore`, `action`, …; `vestal docs widgets`) apply to the expanded root and win over the body's, except that `vars` merge, and a parameter named like a common field takes it instead.
6. `title` on an instance of a widget template without a parameter of that name draws a header over it, as in a `section`, and hides with it; where the body is a preset that has a `title`, it is that one's. A `title` that isn't text is left out with a warning. Any other key that is neither a parameter nor a common field is a warning with a did-you-mean. A missing `required` parameter or a value of the wrong type is an error, and that widget isn't shown.
7. Templates may use templates, 16 deep at most. One that leads back to itself is an error; putting a `section` inside a `section` is not.
8. A template may not take a primitive's name (`text`, `list`, …). A template named like a built-in is an error unless it sets `"override": true`, which replaces the built-in whole. Yours also wins over a built-in that came after 0.5.0; `check-config` then has an info note. To build on a preset, give yours a new name and use the preset inside it.

Reserved variable names (`value`, `data`, `item`, …; `vestal docs expressions`) can't be data parameter names.

## Source templates

A template with a `source` body goes where a source goes: under `sources`, or inline. The instance's keys are the parameters plus the common source keys (`refresh`, `when`, `timeout`, `transform`, `history`, `maxAge`), which win over the body's. The built-in `foyer` is one:

```json
{
  "version": 1,
  "templates": {
    "glances": {
      "description": "Host health from a Glances REST API (v4), in the system shape",
      "params": { "url": { "type": "string", "required": true } },
      "source": {
        "type": "http",
        "url": "{{ $url }}/api/4/all",
        "refresh": "5s",
        "when": "visible",
        "transform": "{ host: .system.hostname, cpu: { percent: .cpu.total }, memory: { percent: .mem.percent }, uptime: null }"
      }
    }
  },
  "sources": {
    "nas": { "type": "glances", "url": "http://nas.local:61208" }
  },
  "widgets": {
    "nasCpu": { "type": "text", "source": "nas", "text": "NAS CPU {{ .cpu.percent | round }}%" }
  },
  "views": { "main": { "children": ["clock", "nasCpu"] } }
}
```

A source template that takes a `url` can also be `systemHealth`'s `provider`.

Data parameters are `$name` variables in the source body's `url`, `path`, `body`, `headers`, `argv` and `env` (evaluated before each fetch), and in its `transform`, which has them bound in front of it as `(value) as $name | …`, so a template can build a URL and its transform from the same list (`coingecko`, `yahooQuotes`).

## The legacy adapter

Two behaviors reach outside the widget they belong to. check-config reports each as an info note with code `legacy`:

1. The first `systemBar` of the default view whose privacy item shows gets the key `p`.
2. Each `systemHealth` host with a `url`, wherever the widget is, becomes the source `host:<name>` (`{"type": <provider>, "url": …, "refresh": <interval or 5s>}`).
