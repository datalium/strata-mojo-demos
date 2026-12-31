# CLAUDE.md

Guidance for Claude Code when working in this repository.

## What this repo is

Mojo demos for [Datalium Strata](https://github.com/datalium/strata), on the experimental Mojo engine `strata-mojo` (checked out beside this repo as `../strata-mojo`). Each demo is the Mojo twin of the Rust and .NET demo with the same number (`../strata-demos-rust`, `../strata-demos-dotnet`): same story, same scenarios, the same checks where the engines agree. A number is added only once the Mojo engine can tell its story. See [README.md](README.md) for the wiring and [demos/README.md](demos/README.md) for the list.

It is experimental, like the engine (never "preview": strata-management ADR-0007): not covered by Strata's 1.x promise.

## Running things

Mojo runs only on Linux and Apple-silicon macOS; on Windows it runs in WSL. Each machine's own setup goes in `CLAUDE.local.md`, which git ignores.

- `pixi run demo`: every demo; `pixi run demo 04` for one; `pixi run demo 09 -- resume <path>` to pass a demo arguments. A demo that takes arguments has a `runs` file: the argument lines `pixi run demo` runs it with. The first run fetches the engine.
- `pixi run format`: `mojo format demos`. Run it before finishing a change.
- The engine is the tag `STRATA_MOJO_VERSION` in `pixi.toml` names, cloned by `scripts/engine.sh` into `.strata-mojo/<tag>/`. `STRATA_MOJO_PATH=<checkout>` uses an engine checkout instead, for one session; never commit a demo that needs an unreleased engine change.

## Conventions to follow

- **Start from the twin.** Read the Rust demo (`../strata-demos-rust/demos/NN-*/src/main.rs` and its README) before writing the Mojo one, and keep its story, names, sample data, output and checks. Where the engines differ, say so in the README's "Where it differs from the twins", rather than quietly changing the story.
- **Verify the engine's API before writing demo code.** Read the source of the pinned tag (`.strata-mojo/<tag>/strata/`), not the engine's `main`: the demos build against the release.
- **A demo needs a purpose beyond "it compiles."** If the Mojo engine can tell only part of a twin's story, say what's left out; if it can't tell enough of it to be worth a demo, leave the number out.
- **Commits are signed off** (`git commit -s`): pull requests need a passing DCO check, and are squash-merged. CI runs `pixi run format` and `pixi run demo` on Linux and on macOS.
- **Every demo checks its claims and must run before it's done.** `check(ok, claim)` prints `check failed: <claim>` to stderr and exits with code 1. Run `pixi run demo` (every demo, not only the new one) and paste the real output into the demo's README.
- **A check on the clock bounds a time from below**, since a wait never ends early, **and from above only by what its claim needs** (less than the sum of the waits, or before another event), never "about N ms". CI's macOS runners can take 180 ms for a 100 ms wait. Better still, compare the demo's own events (demos 10 and 17 do).
- **No live LLM calls.** Node logic is deterministic, so the demos run offline with no API keys.
- **One file per demo**, `demos/NN-name/main.mojo`, with its own `check` and `fail`: a reader should see the whole demo in one place. Each gets a `README.md` in the shape of `demos/01-hello-agent/README.md`, and a row in `demos/README.md`.
- **Import the engine from `strata`** (`from strata import StateGraph, RecoveryPolicy`): the package re-exports every public name, whichever module defines it. A name that starts with `_` is the engine's own; a demo doesn't use it.
- **Handlers can't capture** (Mojo 1.3): handlers, conditions, branches and reducers are named `def`s, and what they need comes in the state. The engine's [`docs/mojo-notes.md`](https://github.com/datalium/strata-mojo/blob/main/docs/mojo-notes.md) has the other Mojo 1.3 notes.
- **Moving to a new engine version** is its own change: edit `STRATA_MOJO_VERSION`, run every demo, and update each README's output where it changed.
