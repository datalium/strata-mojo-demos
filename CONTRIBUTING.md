# Contributing to the Mojo demos

Thanks for helping. These are runnable examples for [Datalium Strata](https://github.com/datalium/strata), on its experimental Mojo engine, [strata-mojo](https://github.com/datalium/strata-mojo). Bugs in the engine go to [datalium/strata-mojo](https://github.com/datalium/strata-mojo/issues), and bugs and feature requests for Strata's Rust and .NET engines to [datalium/strata](https://github.com/datalium/strata/issues). For a new demo, open an issue first so we can agree on what it shows.

## What you need

- **Linux** (x86-64 or ARM64) or **macOS** on Apple silicon. On Windows, use WSL.
- **[pixi](https://pixi.sh)**, which installs Mojo 1.3 and SQLite as `pixi.toml` pins them, and **Git**, which fetches the engine.
- The **`strata` CLI**, only for demo 14 (see the [README](README.md#prerequisites)).

## Run

These are the commands CI runs, on Linux and on macOS:

```bash
pixi run format    # mojo format
pixi run demo      # every demo; or: pixi run demo 04
```

## Rules every demo follows

- **It has twins.** Each demo is the Mojo twin of the Rust and .NET demo with the same number ([`strata-demos-rust`](https://github.com/datalium/strata-demos-rust), [`strata-demos-dotnet`](https://github.com/datalium/strata-demos-dotnet)): the same story, scenarios and sample data, and the same checks where the engines agree. Where the Mojo engine differs, its README says so in "Where it differs from the twins". A number is added only once the engine can tell its story. Demo 09 hands threads to and from the twins, so don't change what crosses the wire (thread ids, state field names, default paths, mode names) on one side only.
- **It checks its own claims.** A demo exits non-zero when a check fails, and its README shows the output of a real run. A check on the clock bounds a time from below, and from above only by what its claim needs: CI's machines can be much slower than yours.
- **It runs offline.** No live model calls: node logic is deterministic, with no API keys and no network.
- **It is one file**, `demos/NN-name/main.mojo`, importing the engine from `strata` (`from strata import StateGraph`).
- **It builds against a released engine:** the tag `pixi.toml` pins. Moving to a new engine version is its own change, with every demo run again.
- **A new demo** needs its own README, in the shape of [01-hello-agent's](demos/01-hello-agent/README.md), and a row in [demos/README.md](demos/README.md). A demo that takes arguments lists the runs `pixi run demo` makes of it in a `runs` file.

## Pull requests

- One change per pull request, with a clear title. PRs are squash-merged, so the title becomes the commit message.
- The `Demos on Linux` and `Demos on macOS` checks must pass.

### Sign your commits (DCO)

Every commit needs a `Signed-off-by` line. It certifies that you wrote the change, or otherwise have the right to submit it under the project's license, as the [Developer Certificate of Origin](https://developercertificate.org/) describes. Add it with `git commit -s`.

## License

By contributing, you agree that your contributions are licensed under the [Apache License 2.0](LICENSE).
