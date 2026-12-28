# Keys

While the dashboard is open, keys run actions. What opens it is [below](#opening-it).

A key is written like the `hotkey`: `"h"`, `"2"`, `"tab"`, `"shift+tab"`, `"space"`, `"enter"`, `"left"`, `"right"`, `"up"`, `"down"`, `"f5"`, with the modifiers `cmd` (alias `super`), `ctrl`, `alt` and `shift` joined by `+`. Letters are case-insensitive.

```json
{
  "version": 1,
  "keys": {
    "r": { "refresh": "*" },
    "g": { "open": "https://github.com/pulls/review-requested" },
    "m": { "media": "playPause", "source": "media" }
  },
  "widgets": {
    "news": { "type": "text", "text": "Hacker News", "key": "n", "action": { "open": "https://news.ycombinator.com" } }
  },
  "views": { "main": { "children": ["clock", "news"] } }
}
```

Where bindings come from, highest precedence first:

1. widget `key`s inside the open popup;
2. widget `key`s in the current view (the key runs that widget's `action`);
3. the view's `keys`;
4. the top-level `keys`, and the views' `key` shorthands;
5. `left` and `right`, which go to the previous and next page, and `tab` and `shift+tab`, which cycle the pages (`vestal docs views`);
6. `up`, `down` and `enter`, which select and open anything clickable, and `?`, which lists the keys.

`escape` (close the popup, else hide the dashboard) and `alt+i` (the info popup: version, config file and the sources that fail) are reserved: binding them is an error.

`?` opens a popup with every key bound at the moment and what it does: a widget's `keyHint` (or its first text), the title of the view it shows, or the action as written. Give a `keyHint` to a widget with a key whose first text says little. A second `?`, or `escape`, closes it. If there are more keys than fit on a small screen, the last line says how many are left out.

`up` and `down` select what a click would act on, in the order it is written (a table row with a `rowAction` counts as one), and `enter` does what that click would. The selected one has an accent background (or an accent border, if it has a background of its own). With a popup open, they move through the popup. The selection stays on its row when a refresh moves it, if the list or table has a `rowId` (without one it stays at its place in the list), and is gone when the row goes, the view changes or the dashboard hides.

To turn one of these keys off, bind it to an empty list: `"keys": { "up": [], "down": [] }`.

Holding a key runs its action once, except for moving through the pages or the selection, `view` actions and volume steps, which go on; `enter` held on a selected one does the same. For another action to go on, such as a brightness command, give it `"repeat": true` (`vestal docs actions`).

A widget's key is bound only while that widget is drawn on the current view, and widget keys beat the view's `keys` and the top-level ones, so a preset can bind plain keys without taking them from other pages: `focusTimer` binds space, `R` and `N`, and a top-level `r` still works on every view without it. In a view that does have the widget, the widget wins.

`"key": "auto"` gives a widget the first letter of its `keyHint` (letters only, in order) that no other binding took. Explicit keys are assigned first, then `auto` ones in tree order. `auto` never assigns `i` or `p` (the info and privacy keys). The `systemHealth` preset gives each host `auto` with its name as the hint, so `h` opens `harbor`.

Inside a widget with a `key`, `$boundKey` is the key it got, or `null` when it has none, so a row can show it: `"text": "{{ $boundKey }}"`. With `auto`, write a `keyHint` too. `headlines` draws its letters this way.

check-config reports keys that aren't keys (`invalid-key`) and bindings of the reserved ones, two views with the same key and a view's key that the top-level `keys` bind too (`key-conflict`). When two widgets bind the same key explicitly, the first in tree order wins: check with `vestal render --press <key>`.

Test a key without a screen: `vestal render --press h` renders the model after pressing `h` (it opens popups and switches views, but never runs a command).

## Opening it

The top-level `hotkey` is the key that shows and hides the dashboard on macOS, such as `"f3"` or `"cmd+shift+space"`. It is taken from every app, so a letter, a digit, `space` or `escape` needs `cmd`, `ctrl` or `alt` (`shift` alone is not enough); `f1` to `f20`, `home` and `end` may stand alone. Letters and digits are the key positions of a US layout. One that vestal can't read registers nothing, and `check-config` and `vestal status` warn. `null`, the default, registers nothing: bind `vestal toggle` in skhd or another program instead.

Wayland has no global hotkeys, so on Linux bind `vestal toggle` in the compositor, for example Hyprland's `bind = , Home, exec, vestal toggle`. With `programs.vestal.hyprland.enable` the Home Manager module makes that bind from `hotkey`.

`"gesture": "pinch"` opens the dashboard with the old Launchpad gesture (macOS only): pinching in with a thumb and three fingers opens it, spreading them closes it. It fades with the fingers; lifting past halfway, or a quick flick, completes it, and lifting earlier puts it back. It is read from the trackpad through a private framework and needs no permission, but the system's own use of the gesture has to be off: System Settings > Trackpad > More Gestures > Apps, or `defaults write com.apple.dock showLaunchpadGestureEnabled -bool false`.
