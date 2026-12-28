# Styling

## `theme`

| Key | Default | |
|---|---|---|
| `palette` | `tokyo-night` | A [built-in palette](#colors) (`tokyo-night`, `catppuccin`, `gruvbox`, `nord`) or a key of `palettes`. An unknown name falls back to `tokyo-night`. |
| `background` | `aurora` | `aurora` (animated, over the blurred desktop), `blur` (the blurred desktop), `none` (the palette's `bg`), or a background of the library ([below](#backgrounds)) as a name or an object `{ "type": ..., ... }`. A UI that can't draw the aurora draws `blur`. |
| `backgroundFPS` | `30` | Frames a second of the aurora or a library background, 1 to 60. |
| `backgroundResolution` | per background | The share of the screen's pixels the aurora or a library background renders at, 0.1 to 1, scaled up to fit. The default is in the table below; the aurora's is `0.35` on Linux and `1` on macOS. |
| `dim` | Linux `0.5`, macOS none | 0 to 1: the opacity of the palette's `bg` over the blurred desktop, for `aurora` and `blur`. About `0.75` to `0.85` hides busy windows behind the dashboard. macOS by default keeps the material's own tint; set, it adds `bg` over it. On Linux it lies over vestal's own blur (`backdrop` `self`), or over the compositor's (`compositor`), where it is the knob for how much shows through: Hyprland can't set blur strength per layer, and below its `ignore_alpha` (0.3 by default, `programs.vestal.hyprland.ignoreAlpha`) it blurs only behind the aurora's ribbons, not the tint (check-config warns). Over a bright desktop that is not enough to read by, so without `dim` vestal also darkens its own blur (`backdrop` `self`) to at most 30% brightness, unless the palette is light. Clamped to 0 to 1. |
| `backdrop` | Linux `self` | Linux only (macOS always blurs with the window's material): what is behind the dashboard, `self`, `compositor` or `none` ([below](#what-is-behind-it-on-linux)). |
| `blur` | `48` | Linux, `backdrop` `self`: the blur radius in points, 0 to 200, about twice a Gaussian's standard deviation. A change counts from the next show. |
| `palettes` | none | Name → `{ "extends": "<palette>", "colors": { name: color } }`. |
| `colors` | none | Colors added to, or replacing, the chosen palette's. |
| `typeface` | `system` | A named set of fonts that fills the four roles at once: `system`, `geist`, `inter`, `plex`, `instrument` or `fira` ([Fonts](#fonts)). |
| `fonts` | the typeface's | `{ "display": family, "sans": family, "mono": family, "rounded": family }`; each entry overrides the typeface's family for that role. `null` or absent means the typeface's, else the platform default. |
| `font` | none | Shorthand for `fonts.sans`. |
| `scale` | `1` | Multiplies every text, icon and fixed size (numeric widths and heights, min/max sizes, column widths, the view's `maxWidth`, popup widths, corner radii, the thickness of rings and lines; not gaps, padding, borders, dividers or the `ticks` around a ring): for large screens or reading from afar. |
| `density` | `comfortable` | How much room the built-in presets take. `"comfortable"`: the full-size look. `"compact"`: about half the height: a clock (every `face`) about two thirds the size with the date and world clocks on one line under it, no section titles or rules where the rows explain themselves (hosts, currencies, weather; the agenda keeps a small title), shorter and thinner bars, currencies and weather on one line each, plan-usage resets beside the bars, and about half the space between blocks. Same parameters at both; a template you override stays yours. The `title` of `systemHealth`, `keyValueList` and `weatherCard` is accepted and not drawn; a `section` (yours too) gets a small title and no rule. `vestal docs preset/<name>` shows both bodies. Views without a `gap` use `12` instead of `24`. `vestal print-config --expanded` shows the bodies in use. |
| `icons` | platform | `native`: the macOS UI draws the presets' icons as SF Symbols (the default on macOS). `phosphor`: the bundled Phosphor font everywhere (`vestal docs icons`). |

### What is behind it on Linux

`theme.backdrop` says what `aurora`, `blur` and the library backgrounds are drawn over:

- `self` (the default): right before it shows, vestal captures the output it is about to cover (the focused one), blurs the picture itself and draws it in an opaque window, under `bg` at `dim`. The picture is taken once per show, so windows that change behind the dashboard don't show through. It needs a compositor with `ext-image-copy-capture-v1` or `wlr-screencopy-unstable-v1`: Hyprland, sway, river, niri and most wlroots ones.
- `compositor`: a translucent window over whatever blur the compositor adds. For Hyprland that is the `blur` layer rule, which the Home Manager module adds only when the config says `compositor`.
- `none`: a translucent window, no blur asked for.

When `self` can't capture the screen (no such protocol, several outputs and no way to learn the focused one, a rotated output, a failed or slow capture), that show falls back to `compositor`, and the log says so once. With the Home Manager module that is a translucent window without blur.

## Fonts

Text draws in one of four roles, each a font family:

| Role | Used for | macOS default | Linux default |
|---|---|---|---|
| `display` | clocks and big numbers | the clock face's own family (below), else `sans` | the same |
| `sans` | labels, titles, rows | the system font (SF Pro) | Geist with the Nix package, else fontconfig `sans-serif` |
| `mono` | times, values, hosts | the system monospaced font (SF Mono) | Geist Mono with the Nix package, else fontconfig `monospace` |
| `rounded` | the clock's date line | SF Pro Rounded | same as `sans` |

`style.font` on any widget takes a role name or a family name (`"font": "mono"`, `"font": "Instrument Serif"`). It may also be a comma-separated list, of which the first usable entry counts: `display` is usable when the theme sets that role (a typeface or `theme.fonts.display`), a family name always is. The clock faces use `"display, Inter Tight"`: the theme's display font, else the face's own. A family that is neither bundled nor installed draws as `sans`; `vestal check-config` says so with an `unknown-font` note.

On Linux text is drawn a little heavier than its weight says, to look as it does on macOS: FreeType's stem darkening is on, and below bold the weight goes up one step (400 as 500, 600 as 700). `VESTAL_FONT_WEIGHT_OFFSET=0` in vestal's environment draws the weights as given, and a `FREETYPE_PROPERTIES` of your own replaces the darkening.

### Typefaces

`theme.typeface` fills the roles from a named set; `theme.fonts` entries override single roles.

| `typeface` | `display` | `sans` | `mono` |
|---|---|---|---|
| `system` (default) | the face's own | SF Pro / Geist | SF Mono / Geist Mono |
| `geist` | Geist Mono | Geist | Geist Mono |
| `inter` | Inter Tight | Inter | JetBrains Mono |
| `plex` | IBM Plex Sans | IBM Plex Sans | IBM Plex Mono |
| `instrument` | Instrument Serif | Instrument Sans | JetBrains Mono |
| `fira` | Fira Code | Fira Code | Fira Code |

`rounded` follows `sans` in every set but `system`. `fira` changes no colors: the palette stays as it is. The 14 families ship with vestal (about 4.8 MB, `Resources/fonts/`, each with its license) and are loaded for vestal's own process only (CoreText on macOS, fontconfig on Linux, `@font-face` in the web renderer); nothing is installed on the system. Any other installed family can be named in `theme.fonts` or `style.font`.

| Family | License | Used by |
|---|---|---|
| Geist, Geist Mono | SIL OFL 1.1 | `geist` |
| Inter, Inter Tight | SIL OFL 1.1 | `inter`; Inter Tight is the `thin` clock face |
| JetBrains Mono | SIL OFL 1.1 | `inter`, `instrument` |
| IBM Plex Sans, IBM Plex Mono | SIL OFL 1.1 | `plex` |
| Instrument Serif, Instrument Sans | SIL OFL 1.1 | `instrument`; Instrument Serif is the `serif` clock face |
| Fira Code | SIL OFL 1.1 | `fira` |
| Big Shoulders Display | SIL OFL 1.1 | the `condensed` clock face |
| Space Grotesk | SIL OFL 1.1 | the `stacked` clock face |
| Manrope | SIL OFL 1.1 | the `breathe` clock face |
| Nunito | SIL OFL 1.1 | the `rounded` clock face |

```json
{ "theme": { "typeface": "instrument", "fonts": { "mono": "Fira Code" } } }
```

Fonts are also the usual reason for a `platform` block:

```json
{
  "version": 1,
  "theme": { "background": "blur", "scale": 1.1 },
  "platform": { "linux": { "theme": { "dim": 0.8, "fonts": { "sans": "Inter", "mono": "JetBrains Mono" } } } }
}
```

## Backgrounds

`theme.background` takes `aurora`, `blur`, `none` and these, drawn over the blurred desktop (`theme.dim` tints it as for the aurora). Each is a fragment shader (`Resources/shaders`, the same on macOS and Linux) rendered at a reduced resolution and scaled up. None draws while the dashboard is hidden: the frame loop stops, so the cost is zero. With reduced motion on (macOS "Reduce motion", GTK animations off) the background is one still frame.

| Name | Feel | Cost | Resolution | Parameters |
|---|---|---|---|---|
| `mesh` | Four soft color fields drifting over minutes; fills the screen. | low | 0.25 | `colors`: up to four colors (hex or palette names; fewer repeat). Default `#1e2a62 #4a2a72 #164f5c #5a2448`. |
| `topo` | Contour lines of slowly shifting terrain, every fifth brighter. | medium | 0.6 | none |
| `stars` | Three depths of stars drifting sideways. Near-black stays near-black. | low | 0.8 | none |
| `flow` | Short comet trails carried along an invisible current. The busiest. | medium | 0.6 | none |
| `rain` | Drops sliding down a pane over out-of-focus city lights. Dense near the text. | high | 0.45 | none |
| `plasma` | Very low-contrast interference bands in blue and violet. | low | 0.25 | none |
| `grain` | Film grain and darker corners; almost no motion. | low | 0.9 | none |
| `sky` | Sky color, sun or moon and stars follow the local clock: navy at night, amber at dusk. | low | 0.5 | none |
| `weather` | Rain, snow, a storm with lightning, or a clear-day haze. | medium | 0.7 | `source`, `condition` |
| `load` | The aurora, thicker, warmer and faster as the load rises. | low | 0.35 | `source`, `value` |
| `artmesh` | The mesh colored from the playing track's artwork. | low | 0.25 | `source`, `artwork`, `colors` |

```json
{ "theme": { "background": "sky" } }
```

```json
{ "theme": { "background": { "type": "mesh", "colors": ["#1e2a62", "purple", "teal", "#5a2448"] }, "backgroundFPS": 20 } }
```

```json
{ "theme": { "background": { "type": "load", "source": "system", "value": ".cpu.percent" } } }
```

```json
{ "theme": { "background": { "type": "weather", "source": "weather", "condition": ".current_condition[0].weatherCode" } } }
```

```json
{ "theme": { "background": { "type": "artmesh", "source": "media" } } }
```

The data-driven ones read a source through the render engine: `value`, `condition` and `artwork` are expressions over the source's data (as in a widget with that `source`), evaluated again whenever the source updates; the background never polls. Without data yet they draw their idle look (load 0, clear weather, the default mesh colors).

- `load`: `value` gives 0 to 100 (shown as 0 to 1). Default source `system`, value `.cpu.percent`. Time runs at 0.5 + 3.2 times the load.
- `weather`: `condition` is `clear`, `rain`, `snow` or `storm` written as is, or an expression giving one of those, a description in words (thunder or storm, then snow, sleet, ice, hail or blizzard, then rain, drizzle or shower; anything else is clear: "Light rain shower", "Partly cloudy"), or a weather code. Codes below 100 are WMO (Open-Meteo): 0 to 48 clear (cloud, fog), 51 to 67 and 80 to 82 rain, 71 to 77 and 85, 86 snow, 95 to 99 storm. Codes from 100 are World Weather Online's (wttr.in's `weatherCode`): 113 to 122, 143, 248, 260 clear; 176, 182, 185, 263 to 314, 353 to 359 rain; 179, 227, 230, 317 to 338, 350, 362 to 377 snow; 200, 386 to 395 storm. Default source `weather` (the built-in wttr.in one), condition `.current_condition[0].weatherCode`.
- `artmesh`: `artwork` gives a picture's file path or an http(s) URL (fetched once and cached, as for `image` widgets; always checked as an address filled in from data, so a private host or a file outside the cache and temp directories is not used); the mesh takes four colors from its quadrants, darkened to keep white text readable. Default source `media`, artwork `.artwork`. When the media source has no `artwork` field, or the picture isn't there yet, the mesh keeps its default colors (`#2a1e4f #6a2f63 #a0504a #b07a4a`, or `colors`).
- `sky` follows the local clock (a table of colors by hour, darkened for text); it reads no source.

## Colors

Four palettes are built in, all dark: `tokyo-night`, the default, `catppuccin` (its Mocha flavor), `gruvbox` and `nord`:

```json
{ "theme": { "palette": "nord" } }
```

The `aurora` background keeps its blue and violet. `"background": "none"` is the palette's `bg` alone.

Prefer the semantic names; they follow the palette. `tokyo-night`:

| Name | Kind | Value |
|---|---|---|
| `text` | semantic | `#ffffff` |
| `subtle` | semantic | `#ffffffa6` (white 65%) |
| `dim` | semantic | `#ffffff76` (white 46%) |
| `accent` | semantic | `#7aa1f7` |
| `good` | semantic | `#73cf8f` (as `green`) |
| `warn` | semantic | `#e3c975` (as `yellow`) |
| `bad` | semantic | `#f06b6b` (as `red`) |
| `bg` | semantic | `#1a1c26` |
| `track` | semantic | `#ffffff0f` (white 6%, bar tracks) |
| `scrim` | semantic | `#000000a6` (black 65%, behind popups) |
| `blue`, `green`, `yellow`, `red` | hue | `#7aa1f7`, `#73cf8f`, `#e3c975`, `#f06b6b` |
| `cyan`, `purple`, `teal`, `orange` | hue | `#7dcfff`, `#ba99f7`, `#73d6c2`, `#ff9e64` |

The other three have the same `track` and `scrim`, and:

| Name | `catppuccin` | `gruvbox` | `nord` |
|---|---|---|---|
| `text` | `#cdd6f4` | `#fbf1c7` | `#eceff4` |
| `subtle` | `#bac2de` | `#d5c4a1` | `#b8c0ce` |
| `dim` | `#9399b2` | `#a89984` | `#9aa3b2` |
| `accent` | `#89b4fa` | `#83a598` | `#88c0d0` |
| `good` | `#a6e3a1` | `#b8bb26` | `#a3be8c` |
| `warn` | `#f9e2af` | `#fabd2f` | `#ebcb8b` |
| `bad` | `#f38ba8` | `#fb4934` | `#d57d87` |
| `bg` | `#1e1e2e` | `#282828` | `#2e3440` |
| `blue` | `#89b4fa` | `#83a598` | `#81a1c1` |
| `green` | `#a6e3a1` | `#b8bb26` | `#a3be8c` |
| `yellow` | `#f9e2af` | `#fabd2f` | `#ebcb8b` |
| `red` | `#f38ba8` | `#fb4934` | `#bf616a` |
| `cyan` | `#89dceb` | `#8ec07c` | `#88c0d0` |
| `purple` | `#cba6f7` | `#d3869b` | `#b48ead` |
| `teal` | `#94e2d5` | `#689d6a` | `#8fbcbb` |
| `orange` | `#fab387` | `#fe8019` | `#d08770` |

Wherever a color goes (`color`, `background`, `trackColor`, `iconColor`, `fill`, style `color`, palette entries):

| Form | Example | |
|---|---|---|
| name | `"good"`, `"brand"` | A palette name. An unknown one is a check-config error and draws as `text`. |
| hex | `"#7aa1f7"`, `"#7aa1f780"`, `"#fff"`, `"#fff8"` | sRGB, optional alpha. |
| with alpha | `"accent@0.15"`, `"#ffffff@0.2"` | Multiplies the alpha. |
| steps | `{ "steps": [[0, "good"], [70, "warn"], [90, "bad"]], "of": ".cpu.percent" }` | The last stop whose threshold ≤ the number. `of` defaults to `$value`, the widget's own value. |
| expr | `{ "expr": "if .ok then \"good\" else \"bad\" end" }` | Must give one of the forms above. |

A palette entry may name another entry. A palette of your own:

```json
{
  "version": 1,
  "theme": {
    "palette": "ember",
    "palettes": {
      "ember": { "extends": "tokyo-night", "colors": { "accent": "#ff9e64", "good": "teal", "brand": "#e01e5a" } }
    }
  },
  "widgets": {
    "hello": { "type": "text", "text": "Hello", "style": { "color": "brand", "size": "xl" } }
  },
  "views": { "main": { "children": ["clock", "hello"] } }
}
```

`extends` names a built-in palette (default `tokyo-night`) or another of yours. A palette of yours named `catppuccin`, `gruvbox` or `nord` wins over the built-in one, and may extend it: `"nord": {"extends": "nord", "colors": {…}}`. `vestal check-config` reports an `extends` that names no palette or goes in a circle; `tokyo-night` is used then.

`color_mix(a; b; t)` and `alpha(a)` compute colors in expressions (`vestal docs functions`).

## Text style

`style` is set on any widget and inherited by everything under it; a field set closer wins. `size`, `weight` and `color` may also be written directly on `text`, `icon` and templates.

| Field | Values | Default |
|---|---|---|
| `size` | points, or `xs` 10, `sm` 11, `md` 12, `base` 13, `lg` 14, `xl` 18, `2xl` 24, `3xl` 36, `display` 56 | `base` (13) |
| `weight` | `ultralight` 100, `thin` 200, `light` 300, `regular` 400, `medium` 500, `semibold` 600, `bold` 700, `heavy` 800, `black` 900, or the number | `regular` |
| `font` | a role (`display`, `sans`, `mono`, `rounded`) or a family name; a comma-separated list takes the first usable entry (`"display, Inter Tight"`: the theme's display font, else Inter Tight) | `sans` |
| `color` | a color | `text` |
| `tracking` | points of letter spacing | `0` |
| `case` | `upper`, `lower`, `none` | `none` |
| `emphasis` | `strong` (weight +200, color `text`), `muted` (color `subtle`), `faint` (color `dim`) | none |
| `scale` | multiplies sizes in this subtree | `1` |

Every style field may be `{"expr": …}`:

```json
{ "type": "text", "source": "system", "text": "{{ .cpu.percent | round }}%", "style": { "font": "mono", "weight": { "expr": "if .cpu.percent > 90 then \"bold\" else \"regular\" end" }, "color": { "steps": [[0, "subtle"], [90, "bad"]], "of": ".cpu.percent" } } }
```

Keep changing values (rates, times) at the end of a row, so the stable items don't shift.
