# The config file

One JSON file drives vestal on macOS and Linux. `vestal schema` prints its JSON Schema; `vestal check-config` checks a file against it and against the rules below. `vestal docs config` and [the website](https://vestal.matv.io/docs/configuration.html) add a table of every key after this text, generated from the same registry.

For completion and errors in an editor, run `vestal schema --out ~/.config/vestal/vestal.schema.json` (again after an update; with `--config <file>` it knows your templates too) and start the config with `"$schema": "./vestal.schema.json"`. vestal ignores that key.

The other topics go deeper: `sources`, `widgets`, `expressions`, `functions`, `templates`, `presets`, `styling`, `icons`, `views`, `keys`, `actions`. Under Home Manager, the same JSON is `programs.vestal.settings` (`vestal docs agents` shows the patterns).

## Where vestal looks

1. `$VESTAL_CONFIG`, if it is set and not empty. A leading `~/` expands to your home directory: `$HOME` when it is an absolute path, else the account's, here and for every other `~`. If that file is missing, the other places are not tried.
2. `$XDG_CONFIG_HOME/vestal/config.json` if `XDG_CONFIG_HOME` is an absolute path, otherwise `~/.config/vestal/config.json`, on macOS too, if the file exists.
3. Otherwise the built-in defaults alone.

A running vestal reads the file again when it is saved, replaced or first written; for that it creates the default `vestal` folder at the start when it is missing. A file that can't be read or parsed changes nothing; a line at the top of the dashboard and `vestal status` say why. That includes a link whose target is missing, while a dotfiles repository switches branches for example: the running config stays, and the target's return is noticed. Without a running config to keep, the built-in defaults run. After you point a link to the whole folder somewhere else, run `vestal reload`.

`vestal status` shows the file a running instance loaded (`config:`). If `~/.config/vestal/config.json` is a symlink into `/nix/store`, Home Manager writes it from `programs.vestal.settings`: edit that Nix source instead.

## Layers and merging

The effective config is three layers, each merged over the one before:

1. the built-in defaults (`echo '{}' | vestal print-config -` prints them),
2. your file, without its `platform` key,
3. your file's `platform.macos` or `platform.linux` block, on that OS only.

Merging works on the JSON:

- Objects merge key by key, recursively. `{"theme": {"background": "blur"}}` keeps the default palette.
- Lists and plain values replace the lower layer's. Lists are never concatenated: to add a widget to `views.main.children`, write the whole list (`vestal print-config` shows the current one).
- An explicit `null` deletes the key: `{"widgets": {"media": null}}` removes the default media widget, also from the views that list it. In an object that your file adds, `null` members are dropped; inside a list `null` stays.
- A value of another kind replaces the old one, such as an object over a string.
- A source or widget named like a default one merges into it, even with another `type`: a `weather` of type `command` keeps the default's `url`, and `check-config` warns about it. Use a new name to start clean, or delete what is left over with `"url": null`.

`vestal print-config --origins` prints every value with the layer it came from, as `pointer  value  layer`.

## Decoding

Decoding is permissive, and nothing in the config stops vestal from starting:

- Unknown keys are ignored.
- A value of the wrong JSON type counts as absent, and the key's default applies (not the built-in layer's value, which the merge already replaced). So `"children": "clock"` on `views.main` shows an empty dashboard.
- A count below 1 counts as absent.
- An entry that can't be used is dropped by itself: a source or widget without `type`, a host without `name` (only a local host may omit it), a world clock without `label` or `tz`, an item without `label`.
- A widget that can't be drawn (an unknown type, a template without a required parameter, an expression that doesn't compile) is left out, and the rest is drawn.
- A file that is not valid JSON, or whose top level is not an object, is ignored whole; the defaults apply. A trailing comma is invalid on every OS; a UTF-8 byte order mark is fine. When an object has the same key twice, the last one counts, as in jq, and `check-config` warns.

`vestal check-config` reports every one of these, with an RFC 6901 pointer into your file, the layer, a line and column, and a did-you-mean where one fits. `--json` gives the same as data.

## A config from someone else

A config is a program: it can run commands, read your files and send what it reads to any address, as you. Read one from a stranger before you use it. `vestal check-config --commands <file>` lists the programs it can run, the files it reads and the addresses it asks or links to, with the secrets and data that go to each, without running or asking anything. The list is what vestal can see, no proof that the config is safe (`vestal docs cli`), so also read the file: what its programs and scripts do, and every address that `can send data` or has no host. `vestal render --config <file>` doesn't run its commands, but does read its files and make its HTTP requests; add `--no-network` to stop those.

## Compatibility

`version` is `1`. For as long as it is, every key, value, widget and source type, preset, parameter and function that shipped keeps working and keeps its meaning, so an older config loads in a newer vestal. New names may be added; where one replaces another (`children` for `order`), the old one still works, and the new one wins when both are set.

Looks are not part of that promise: a release may change the spacing, sizes, colors and wording of the presets, and its changelog says so. The rare fix to wrong behavior that changes what a config does is listed there too.

## Older configs

Configs written for 0.3 and 0.4 keep working too. A few things keep their old behavior on purpose:

- `pick`, `picks` and `weatherCard`'s `fields` are dot paths, not jq (`vestal docs expressions`).
- The first `systemBar` whose privacy toggle shows still gets the key `p`, and a `systemHealth` host with a `url` still becomes a source. `check-config` reports both as `info` findings with code `legacy` (`vestal docs templates`).
- The system bar's uptime reads `0h 12m` within an hour of boot (`fmt_uptime_long`); `fmt_duration` says `12m`.

`vestal print-config --expanded` shows the current form of any older widget. In the repository, [examples/full.json](../../examples/full.json) uses most of them, and [examples/full-keyvalue.json](../../examples/full-keyvalue.json) is the same dashboard written with `keyValue` and jq.

## Durations

A whole number above zero and `s`, `m`, `h` or `d`: `"30s"`, `"5m"`, `"4h"`, `"1d"`. An invalid one is reported and the key's default applies.

## The platform block

```json
{
  "hotkey": "f3",
  "platform": { "linux": { "hotkey": "home" } }
}
```

`platform` holds a `macos` and a `linux` object. Each takes any top-level key and is merged over the rest of the file on that OS only. Blocks don't nest. Use it for what really differs, such as fonts, a program that exists on one OS or a player's name: the built-in sources have the same shape on both. `check-config` checks the other OS's block too and tags those findings (`[linux] ...`); `--platform linux` checks as Linux would load the file.
