# Datalium Strata Demos - Mojo

Runnable Mojo examples for [Datalium Strata](https://github.com/datalium/strata), the type-safe agentic AI orchestration framework, built on the experimental Mojo engine [`strata-mojo`](https://github.com/datalium/strata-mojo) (`v0.6.0`). They are the Mojo twins of the [Rust](https://github.com/datalium/strata-demos-rust) and [.NET](https://github.com/datalium/strata-demos-dotnet) demos, as far as the Mojo engine goes. A demo here has the same number and the same story as its twins, and the same checks where the engines agree. Its README says where they differ.

> **Experimental preview, not supported.** The Mojo engine isn't covered by Strata's 1.x stability promise, and its API may change in any version. These demos move with it, one engine release at a time.

## Prerequisites

- Linux (x86-64 or ARM64) or macOS on Apple silicon. On Windows, use WSL. Mojo doesn't run natively on Windows or on Intel Macs.
- [pixi](https://pixi.sh): `curl -fsSL https://pixi.sh/install.sh | sh`. It installs Mojo 1.3 and SQLite's C library.
- Git, to fetch the engine.
- For demo 14 only, the `strata` CLI: the binary for your platform from Strata's [`v1.0.0` release](https://github.com/datalium/strata/releases/tag/v1.0.0), on the `PATH` as `strata` or named by `STRATA_BIN`. Without it, demo 14 stops and says where to get it.

## Getting started

```bash
git clone https://github.com/datalium/strata-mojo-demos.git
cd strata-mojo-demos
pixi install
pixi run demo          # every demo, in order
pixi run demo 04       # one demo, by its number or folder name
pixi run demo 09 -- freeze   # one demo, with arguments for it
pixi run format        # mojo format
```

The first `pixi run demo` fetches the engine (below). Each demo is one program, `demos/NN-name/main.mojo`. It checks its own claims at run time and exits non-zero when one is false, and its README holds the output of a real run.

In VS Code on Windows, open the folder from WSL (`code .` in the Ubuntu terminal) and install the Mojo extension in the WSL window.

VS Code's Mojo extension doesn't know where the demos get the engine, so until it is told, every `from strata ...` is an error in the editor (the demos still run). Run `pixi run demo` once to fetch the engine, then add its folder to `.vscode/settings.json`, which git ignores, as an absolute path: the extension doesn't expand `${workspaceFolder}`.

```jsonc
{
  "mojo.lsp.includeDirs": ["/absolute/path/to/strata-mojo-demos/.strata-mojo/v0.6.0"]
}
```

Then run **Developer: Restart the Mojo LSP Server** from the command palette (or reload the window). Update the path when the engine's tag changes.

## The engine

Mojo has no package registry the demos can pin to, the way the Rust demos pin `datalium-strata = "=1.0.0"`. So `pixi.toml` pins a tag of `strata-mojo`:

```toml
[activation.env]
STRATA_MOJO_VERSION = "v0.6.0"
```

`scripts/engine.sh` clones that tag once into `.strata-mojo/<tag>/`, which git ignores, and `pixi run demo` builds each demo with it on the import path (`mojo build -I .strata-mojo/v0.6.0 ...`), then runs it. It clones from:

1. `STRATA_MOJO_REPO`, if it is set;
2. otherwise `../strata-mojo`, if that checkout is beside this repo (run `git fetch --tags` in it first);
3. otherwise GitHub.

Moving to a new engine version is a deliberate edit to `pixi.toml`, with every demo run again. To try the demos against an unreleased change, point `STRATA_MOJO_PATH` at an engine checkout for one session (`STRATA_MOJO_PATH=../strata-mojo pixi run demo`), and don't commit anything that needs it.

## Structure

```
strata-mojo-demos/
├── pixi.toml        # Mojo 1.3, and the engine's tag
├── scripts/         # engine.sh (fetches the engine), demo.sh (runs demos)
└── demos/
    ├── 01-hello-agent/
    ├── 04-multi-node-graph/
    └── ...
```

[demos/README.md](demos/README.md) lists the demos. The numbers have gaps: a demo is here only once the Mojo engine can tell its story. The rest need what the engine doesn't have yet, such as tools and model calls (the engine's [CHANGELOG](https://github.com/datalium/strata-mojo/blob/main/CHANGELOG.md) lists what 0.6.0 leaves out).

**Note on LLMs:** Strata is orchestration infrastructure: the graph engine, checkpoints, human-in-the-loop. The "intelligence" is bring-your-own. Every demo's node logic is deterministic, so the demos run offline with no API keys.

**Note on handlers:** Mojo 1.3 keeps a function in a list only when it captures nothing (its capturing closures are each a type of their own, which a graph can't hold), so a node's handler, an edge's condition, a branch and a reducer are plain functions, and what they need comes in the state. Where a Rust demo uses a closure, the Mojo twin uses a named function.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md): the rules every demo follows, and how to sign your commits. Report a security issue privately, as [SECURITY.md](SECURITY.md) says.

## License

Apache License 2.0. See [LICENSE](LICENSE).
