# What 0.5.0 made of its configs

`CompatibilityTests` keeps the promise in `vestal docs config` ("Compatibility"): a config written for 0.5.0 keeps its meaning.

- `configs/`: the starters, `examples/`, and the `json` blocks of `docs/CONFIG.md` (`config-md-<heading>`), as in commit 70cc196. Two are what users write: `settings.json` (a replaced `children`, partial widgets, nulls, old spellings, `order` in the file and in its platform block, and its own `nord` palette, `problems` template and `fmt_clock` function) and `twice.json` (keys written twice). The test also merges `settings.json` over every starter, as Home Manager does.
- `data/`: what the sources return, in `<config>/` or `shared/`.
- `expected/`: per config, the findings of `check-config` on both systems, every source with its definition and readers, and the render model of every view, one node per line. Rendered as on Linux, at 2026-09-27T17:03:22Z, in UTC.

Nobody edits `configs/` and `data/`. The one exception: a preset whose source changes gets data for the new source, under its new `inline:` name, next to the old.

A file in `expected/` changes only in the pull request that causes it, with a line in `CHANGELOG.md`: `VESTAL_UPDATE_GOLDENS=1 swift test --filter CompatibilityTests` (on Linux). The binary of 70cc196 wrote the first version. To write it again, and see in `git diff` everything that changed since:

```sh
old=$(nix build --no-link --print-out-paths "git+file://$PWD?rev=$(git rev-parse 70cc196)")
VESTAL_COMPAT_BINARY=$old/bin/vestal VESTAL_UPDATE_GOLDENS=1 nix develop -c swift test --filter CompatibilityTests
```

A finding that an evaluation "took longer than 0.05 seconds" is the time limit of 0.5.0 on a busy machine: write them again.

`scripts/compat-0.5.0.sh` runs the two binaries against each other.
