## What this changes

<!-- What the change does and why. Link the issue it fixes, e.g. "Fixes #123". -->

## Checklist

- [ ] **It runs:** `pixi run demo` (every demo, not only the one you touched) and `pixi run format` pass (see [CONTRIBUTING.md](CONTRIBUTING.md)).
- [ ] **README output:** the demo's README shows the output of a real run after your change.
- [ ] **Twins:** the demo still tells its Rust and .NET twins' story ([`strata-demos-rust`](https://github.com/datalium/strata-demos-rust), [`strata-demos-dotnet`](https://github.com/datalium/strata-demos-dotnet)), and its README says where it differs.
- [ ] **Engine:** it builds against the tag `pixi.toml` pins, not an unreleased engine.
- [ ] **Signed off:** every commit has a `Signed-off-by` line (`git commit -s`, see the DCO in CONTRIBUTING.md).
