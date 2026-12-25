# Changelog

## Unreleased

- `~` and the default config, cache, secret and login paths follow `$HOME` when it is an absolute path, as commands already did. A service started with an unusual `$HOME` now looks for its config there.
- Linux: the library backgrounds (`theme.background`: `mesh`, `topo`, `stars`, `flow`, `rain`, `plasma`, `grain`, `sky`, `weather`, `load`, `artmesh`) draw again. They showed only the blurred desktop, or black.
- Linux: an output resized while its picture is taken for the blurred backdrop no longer ends vestal.
- A feed whose elements nest deeper than 256 levels now shows an error instead of ending vestal at every start.
- A calendar file with components nested deeper than 32 levels no longer ends vestal: they are skipped. A `DURATION` over a century is read as none.
