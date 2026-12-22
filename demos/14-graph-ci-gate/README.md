# 14 — graph-ci-gate

`strata graph validate` as a **CI gate** (STRATA-SPEC-004's other entry point). `compile()` already rejects a structurally broken graph, but only when the program *runs*. A pipeline wants the same verdict from a file, without running anything: `strata graph validate --path graphs/`. This demo builds seven graphs in code, exports them to JSON, and checks the folder with the real `strata` binary.

Four of the graphs are healthy: `order-pipeline` (its `ManualReview` node is reachable only through a recovery policy's fallback), `document-review` (a guarded retry loop), `support-desk` (a branch that rejoins) and `payout-approval` (an interrupt boundary whose reject route leads to a node nothing else enters). Three each break a different rule: `refund-flow` (unguarded cycle), `report-builder` (orphan node), `import-job` (entry point names a node that doesn't exist).

Nothing here ever *runs* a graph; only their shape matters, so every graph uses one trivial state type. The twins are [`strata-demos-rust/demos/14-graph-ci-gate`](https://github.com/datalium/strata-demos-rust/tree/main/demos/14-graph-ci-gate) and [`strata-demos-dotnet/demos/14-graph-ci-gate`](https://github.com/datalium/strata-demos-dotnet/tree/main/demos/14-graph-ci-gate): the same seven graphs, scenarios and checks (but one, below), and byte-identical exports.

## What it demonstrates

- **`StateGraph.to_definition()`: export without validating.** The way from code to the CLI's file is `to_definition()`, then `definition_to_json` (`strata.definition`). `compile()` can't be the export step: it raises for a broken graph, and a broken graph is what a gate exists to catch. The demo writes all seven to `graphs/*.json` *before* compiling any of them.
- **Scenario 1: a broken pull request.** One call, `strata graph validate --path graphs`, checks every `*.json` under the folder, reports each file (`OK` / `FAILED`) with its errors, and exits **1**. Then a table checking that for every graph the CLI (its `--json` report) and `compile()` return the *same* diagnostics.
- **Scenario 2: a trap the export avoids.** The edges the *executor* routes over don't include a recovery policy's fallback (`RecoveryPolicy.retry(2).with_fallback("ManualReview")` on `Charge`). With the routing edges alone there is no edge into `ManualReview`, so the CLI would call it an orphan of a graph `compile()` accepted. `to_definition()` (on the builder or the compiled graph) adds the fallback as a guarded `on_failure` edge, so both agree. The demo writes the routing edges as `to_definition()` without its `on_failure` edge.
- **Scenario 3: an interrupt boundary in the file** (`design/48-Boundaries-In-Definitions.md` in [`datalium/strata`](https://github.com/datalium/strata)). The export writes `"interrupt": { "timeout_ms": null }` on `Approve`, the reject route as a guarded `on_reject` edge, and the level as `schema_version` `1.6.0` (the other six stay `1.0.0`). `strata graph view` prints the boundary and where a rejection goes.
- **Scenario 4: the fix.** Three small changes (guard the retry edge, wire `Archive` in, fix the entry point), same seven files: exit **0**, and all seven really do compile.
- **Scenario 5: when the gate can't check.** A `.json` file that isn't a graph definition, a hand edit that drops `Approve`'s `interrupt` but keeps its `on_reject` edge (a shape no engine writes, which the CLI refuses before validating), an empty folder, a mistyped path: all exit **2**. A gate that couldn't look at something must not read as a pass.
- **Exit codes:** `0` every graph valid · `1` structural errors · `2` could not check.
- **Cross-language.** `--out <dir>` keeps the final export. All seven files are byte-identical with the Rust and .NET twins' (checked on 2026-12-22 by running all three with `--out` and `diff -r` of the folders: clean).

## Where it differs from the twins

- **No `check_shape()`.** Rust's `GraphDefinition::check_shape()` refuses the hand edit in scenario 5 with the CLI's own message, and the twin checks that. The Mojo engine doesn't check a definition's shape against its `schema_version` yet (its reader accepts the hand edit), so this demo checks only the CLI's refusal.
- **`compile()` raises a plain `Error`**, as in [`07-graph-validation`](../07-graph-validation): the error codes come from `validate(graph.to_definition())`, and the demo checks that `compile()`'s text is `compile_message` of them.
- **The JSON's layout.** `definition_to_json` writes compact JSON; the twins write it indented (`serde_json::to_string_pretty`, and .NET to match). The demo's `pretty()` re-indents it, which is what makes the files byte-identical.
- **Running the CLI.** Mojo's `std.subprocess.run` gives back stdout only, so the demo sends the CLI's stdout and stderr to files and has the shell print the exit code.
- The table's heading says `compile()`, not `.compile()`, and the output's paths use `/` and the mistyped path's error is Linux's (`No such file or directory`).

## What it does *not* cover

- **Composite nodes, joins, maps, waits, identity.** These graphs are flat. The Mojo engine writes parallel groups, subgraphs and maps into a definition too: [`13-subgraph-composition`](../13-subgraph-composition)'s step 7 prints one with its children. See the twins for the rest.
- **A boundary's timeout and timeout route.** The Mojo engine has no boundary timeouts, so `timeout_ms` is always `null`.
- **A conditional edge's predicate.** The export records that an edge is *guarded* (all the validator needs) but not what the condition is.
- **Dangling edges** (`STRATA_ERR_DANGLING_EDGE`, see [`07-graph-validation`](../07-graph-validation)) and the composite-node rules: the gate reports them the same way, but none of these graphs breaks them.
- **What isn't exported:** a hop limit (`CompileOptions().with_max_node_hops(n)`). The gate can't see it.
- **Running the graphs**, a real CI runner, or a real LLM. Everything is offline and deterministic.

## Wiring it into CI

Your repo needs one small program that builds its graphs and writes `definition_to_json(graph.to_definition())` for each, indented or not (the CLI reads either): this demo's `export_all` is that program. Then, with the `strata` binary for the runner's platform from the [`datalium/strata` release](https://github.com/datalium/strata/releases/tag/v1.0.0), checked against `SHA256SUMS.txt`:

```yaml
- run: pixi run mojo run -I <engine> export_graphs.mojo graphs/   # writes graphs/*.json
- run: strata graph validate --path graphs                        # non-zero exit fails the job
```

## Run it

```bash
pixi run demo 14
pixi run demo 14 -- --out ./graphs-mojo     # also keep the final export
```

The demo runs the `strata` binary on your `PATH`, or the one `STRATA_BIN=/path/to/strata` names. Download `strata-linux-x64`, `strata-linux-arm64` or `strata-macos-arm64` from the [`v1.0.0` release](https://github.com/datalium/strata/releases/tag/v1.0.0), rename it to `strata`, `chmod +x` it and put it on the `PATH` (in WSL, the Linux binary, not the Windows one). Without one, the demo stops and says where to get it.

To repeat the cross-language check, keep the export from each (the twins also take `--out` and honour `STRATA_BIN`), then compare the folders:

```bash
pixi run demo 14 -- --out /tmp/graphs-mojo
# in strata-demos-rust: cargo run -p graph-ci-gate -- --out /tmp/graphs-rust
diff -r /tmp/graphs-mojo /tmp/graphs-rust   # no output: all seven files are byte-identical
```

Output of a real run, in WSL (blank lines inside the indented CLI output are dropped, as in the twins):

```
Using the strata CLI: strata 1.0.0

== 1. A broken pull request: seven graphs exported, one CLI call ==

$ strata graph validate --path graphs
  OK      graphs/document-review.json
  FAILED  graphs/import-job.json  (1 structural error(s))
    [STRATA_ERR_MISSING_ENTRY] Load: Entry point node 'Load' does not exist in the graph definition.
  OK      graphs/order-pipeline.json
  OK      graphs/payout-approval.json
  FAILED  graphs/refund-flow.json  (1 structural error(s))
    [STRATA_ERR_UNGUARDED_CYCLE] Approve -> Request: Unguarded cycle detected between 'Approve' and 'Request'. Add a guarded/conditional edge to protect this loop.
  FAILED  graphs/report-builder.json  (1 structural error(s))
    [STRATA_ERR_ORPHAN] Archive: Node 'Archive' is isolated and unreachable from the entry point 'Collect'.
  OK      graphs/support-desk.json
  7 graph file(s) checked: 4 valid, 3 invalid, 0 unreadable.
  (exit code 1)

The CLI runs the same check as compile() -- same diagnostics, every graph:

  graph             compile()                     strata graph validate
  order-pipeline    ok                            ok
  document-review   ok                            ok
  support-desk      ok                            ok
  refund-flow       STRATA_ERR_UNGUARDED_CYCLE    STRATA_ERR_UNGUARDED_CYCLE
  report-builder    STRATA_ERR_ORPHAN             STRATA_ERR_ORPHAN
  import-job        STRATA_ERR_MISSING_ENTRY      STRATA_ERR_MISSING_ENTRY
  payout-approval   ok                            ok

== 2. Why export with to_definition(), not the routing edges alone ==

order-pipeline's ManualReview node is reachable only through Charge's
fallback. The edges the executor routes over don't include the fallback,
so they have no edge into ManualReview:

  FAILED  trap/routing-edges-only.json  (1 structural error(s))
    [STRATA_ERR_ORPHAN] ManualReview: Node 'ManualReview' is isolated and unreachable from the entry point 'Validate'.
  OK      trap/to-definition.json
  2 graph file(s) checked: 1 valid, 1 invalid, 0 unreadable.

  a false alarm on a graph compile() accepted; to_definition() adds the
  fallback as a guarded `on_failure` edge, so both agree.

== 3. An interrupt boundary is in the file, with its reject route ==

payout-approval.json is schema_version 1.6.0: a level with a boundary.
The Approve node, and the route a rejection takes, as exported:

  {"name":"Approve","metadata":null,"interrupt":{"timeout_ms":null}}
  {"from":"Approve","to":"Refuse","guarded":true,"condition":"on_reject"}

$ strata graph view --path graphs/payout-approval.json
  ┌─────────┐
  │ Prepare │
  └─────────┘
       │     
  ┌─────────┐
  │ Approve │
  └─────────┘
       │     
  ┌─────────┐
  │   Pay   │
  └─────────┘
  Additional edges:
    Approve -> Refuse  (guarded: on_reject)
  Composite nodes:
    Approve: interrupt boundary, rejects to Refuse

  Refuse has no ordinary edge in. Like ManualReview, it is reachable only through
  a route, and the exported on_reject edge is what keeps it from looking orphaned.

== 4. The fix: three small changes, same seven files ==

$ strata graph validate --path graphs
  OK      graphs/document-review.json
  OK      graphs/import-job.json
  OK      graphs/order-pipeline.json
  OK      graphs/payout-approval.json
  OK      graphs/refund-flow.json
  OK      graphs/report-builder.json
  OK      graphs/support-desk.json
  7 graph file(s) checked: 7 valid, 0 invalid, 0 unreadable.
  (exit code 0)

All seven also compile -- the gate said yes to graphs the runtime accepts.

== 5. When the gate can't check something, it doesn't pass ==

a file in graphs/ that isn't a graph definition:
  OK      graphs/document-review.json
  OK      graphs/import-job.json
  ERROR   failed to parse 'graphs/notes.json' as a graph definition: missing field `schema_version` at line 1 column 29
  OK      graphs/order-pipeline.json
  OK      graphs/payout-approval.json
  OK      graphs/refund-flow.json
  OK      graphs/report-builder.json
  OK      graphs/support-desk.json
  8 graph file(s) checked: 7 valid, 0 invalid, 1 unreadable.
  (exit code 2)

a hand edit that drops Approve's `interrupt` but keeps its on_reject edge:
  ERROR   'edited/payout-approval.json' is not a graph definition: node 'Approve' has an on_reject edge but is not an interrupt boundary
  1 graph file(s) checked: 0 valid, 0 invalid, 1 unreadable.
  (exit code 2)

an empty folder:
  strata: no graph definition files (*.json) found under 'empty'  (exit code 2)

a mistyped path:
  strata: failed to read 'graphz': No such file or directory (os error 2)  (exit code 2)

Exit codes: 0 every graph valid | 1 structural errors | 2 could not check.

```

The demo checks every exit code, the exact set of failing files and error codes, the CLI-versus-`compile()` agreement, the trap, the boundary in the export and in `graph view`, and the refused hand edit, and exits non-zero if any of them changes.

## Files

- `main.mojo`: the whole demo, one file
