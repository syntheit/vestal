# Changelog

## Unreleased

- `~` and the default config, cache, secret and login paths follow `$HOME` when it is an absolute path, as commands already did. A service started with an unusual `$HOME` now looks for its config there.
