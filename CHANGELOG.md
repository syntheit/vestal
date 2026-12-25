# Changelog

## Unreleased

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
- An expression's 50 ms limit counts CPU time, so widgets no longer fail at random while the machine is busy. The limit now also stops a very large array subtraction, `contains` or array `indices`, which used to run for seconds.
- Linux: `render`, `gallery`, `screenshot` and the other one-shot commands use a quarter to half of the CPU they did.
