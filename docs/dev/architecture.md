# From config file to screen

Most of vestal is `Sources/VestalCore`, which builds and is tested on both systems. The three UIs (GTK, SwiftUI, the web renderer) only draw the model it makes. All paths below are in `Sources/VestalCore` unless they say otherwise.

## The way of a config

1. **Load.** `Config/ConfigLoader.swift` merges the defaults (`Config/DefaultConfig.swift`), the user's file and its `platform.<os>` block as JSON. `Config/ConfigValidator.swift` and `Config/WidgetValidator.swift` note what is wrong with the result, by the tables in `Config/SchemaRegistry.swift`.
2. **Expand.** `Config/ConfigExpansion.swift` replaces every template, the presets included, by the widgets it stands for, and gives sources written inside widgets a name. Afterwards the tree holds only the engine's own widget types. `vestal print-config --expanded` prints it.
3. **Decode.** `Config/Config.swift` reads the sources, secrets and theme into Swift values. Widgets and views stay JSON; `Render/RenderConfigModel.swift` prepares them for drawing.
4. **Fetch.** `Sources/Runtime.swift` (`AppRuntime`) has one job per source. It decides when each is due, asks `Sources/SourceFetcher.swift` (`LiveFetcher`) for its data, and keeps the last good result. `Config/TreeReaders.swift` tells it which sources the view on screen reads.
5. **Render.** `Render/RenderEngine.swift` follows the runtime while the dashboard is shown. On its own queue it has a `RenderSession` (the view, popups and keys) run a `RenderPass`, which evaluates the expressions (`Expr/`) and builds the nodes of `RenderModel/Nodes.swift`.
6. **Send.** The first model goes out whole as a snapshot, later ones as patches (`RenderModel/Messages.swift`, `RenderDiff` in `Render/RenderSession.swift`).
7. **Draw.** `Sources/VestalLinux/Dashboard.swift` and `NodeView.swift`, `Sources/VestalMac/Render/RenderStore.swift` and `RenderNodeView.swift`, or a browser over `vestal subscribe` (`web/renderer`).

A click or key comes back as a `RenderInput` to `RenderEngine.handle`. Actions that change more than the model go to `RenderActionRunner`.

`App/ResidentApp.swift` puts the parts together. `App/Resident.swift` shows, hides and reloads, and answers the commands that arrive over the socket (`App/IPCServer.swift`). A command such as `vestal render` takes the same steps in its own process, with `Render/RenderLoader.swift` in place of the runtime.

## The folders

Lowest first. A file should use its own folder and those above it in this list. Nothing checks that, and some files don't: the config's checks ask the sources and presets for their names and defaults, for example. Don't add more without a reason.

| Folder | What it holds |
| --- | --- |
| `Support` | JSON, text, dates, processes, logging: nothing that knows about dashboards |
| `Expr` | The jq interpreter (`JQ*`), vestal's functions, and what a config's expressions share ([expression-engine.md](expression-engine.md)) |
| `RenderModel` | The nodes and messages the UIs draw from, and the geometry, colors, fonts and backgrounds they share |
| `Config` | Loading, checking and expanding the config, its schema, templates and secrets |
| `Presets` | The built-in templates, as JSON in the public config language |
| `Sources` | Every source type and its parser, the scheduler, caches and histories; `Sources/Linux` reads `/proc`, `wpctl` and `playerctl` |
| `Render` | From config and data to a render model, and what clicks and keys do |
| `App` | The resident app without its UI, the socket and the subscribers |
| `CLI` | One file per command |
| `Generated` | Written by `nix/gen.py` |

`BuildInfo.swift` stays at the top because the Nix package and `scripts/release-macos.sh` read and replace it there.

## Adding things

Each list ends with the tests: `swift test --filter 'SchemaTests|DocsTests'` names what is still missing. After a change to a reference page run `python3 nix/gen.py`; after one to a registry or preset, `vestal schema --out docs/vestal.schema.json`.

**A source type**

1. `Config/SchemaRegistry.swift`: an entry in `sourceTypes`, with its keys, their defaults and descriptions. Validation, the schema and the tables of `vestal docs` come from it.
2. `Config/Config.swift`, `SourceConfig`: the type's `defaultRefresh` and `defaultWhen` if they are not the usual ones, and each new key as a property, a coding key and a line in both initializers.
3. A file in `Sources/` that makes the data, and in `Sources/SourceFetcher.swift` a case in `problem(with:)` (what it needs before it can run) and one in `fetchResult`.
4. If it runs a program, reads a file or contacts a host: `program` or `helper` in `SourceFetcher.swift` and the `switch` in `Config/ConfigReach.swift`, which `check-config --commands` prints.
5. `docs/reference/sources.md`: a section `` ### `name` `` with the data as a `jsonc` block. `vestal docs` adds the table of keys itself.
6. Tests: the type and its new keys in the lists of `SchemaTests` (each key, the ones the decoder reads, the defaults filled in later), and one for the parser.

**A widget as a preset** (try this first: no UI code)

1. An entry in the file of `Presets/` it belongs to: `description`, `params`, `widget`, with `{"density": [comfortable, compact]}` where the compact one differs.
2. Its name in `Config/NewerNames.swift`, so that a config's own template of that name keeps winning.
3. A sample in `Resources/samples` and a section in `docs/reference/presets.md`. `VESTAL_UPDATE_GOLDENS=1` writes the sample's golden file.

**A widget the UIs draw themselves**

1. The name in `WidgetTypes` (`Config/Templates.swift`) and its keys in `engineWidgetTypes` (`Config/SchemaRegistryWidgets.swift`).
2. The node: a case of `RenderNode.Content` in `RenderModel/Nodes.swift`. The compiler then names most of the other places in the core, `Render/RenderText.swift` among them.
3. `Render/RenderPass.swift`: the case that builds the node from the widget's fields.
4. `Sources/VestalLinux/NodeView.swift`, `Sources/VestalMac/Render/RenderNodeView.swift`, and `nodes.js`, `layout.js` and `draw.js` in `web/renderer`. Arithmetic that they share goes in `RenderModel`, as in `MoonGeometry.swift`.
5. `App/Subscriptions.swift`: the protocol minor that brought the node, for older subscribers.
6. `docs/reference/widgets.md` and `render-model.md`, and a line in `ConformanceTests`, which compares the web renderer with the core.

**A command**

1. A file in `CLI/`: an enum with a `CommandSyntax` and a `run` that returns a `CommandOutput`.
2. `CLI/CLI.swift`: a case of `Command`, a line in `commands`, one in `parse` and one in `usage`.
3. `Sources/vestal/main.swift`: what the case runs.
4. `docs/reference/cli.md`. If the running instance has to answer it, also a case of `IPCCommand` (`App/IPCProtocol.swift`) and of `Resident`.
