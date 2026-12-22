# 07 — graph-validation

Builds the same four-node document review pipeline (`Draft` -> `LegalReview` (first pass only) -> `Review` -> `Archive`) twice, from the same nodes; only the edges differ. The **broken** version routes `Review` back to `Draft` on a plain `add_edge` with no condition, and its exit edge names `"Archve"`, a typo. `compile()` refuses it with six errors (a dangling edge, an orphan node, an unguarded cycle, and no path to an end for each of the loop's three nodes) before a single node runs. The **fixed** version guards the retry edge with a real predicate and fixes the typo. It compiles clean, even though the loop contains a branch that rejoins on plain edges, and it runs the loop to completion.

This is the first demo to show STRATA-SPEC-004's *reject* path (`design/Arch-Specs/STRATA-SPEC-004.md` in [`datalium/strata`](https://github.com/datalium/strata)). The Mojo engine's validator is a port of Rust's, so the errors, their order and their messages are the twins' own. The twins are [`strata-demos-rust/demos/07-graph-validation`](https://github.com/datalium/strata-demos-rust/tree/main/demos/07-graph-validation) and [`strata-demos-dotnet/demos/07-graph-validation`](https://github.com/datalium/strata-demos-dotnet/tree/main/demos/07-graph-validation), with the same graphs, output and checks.

## What it demonstrates

- `compile()` refusing a graph before it runs. It raises an `Error` whose text is the one .NET's `GraphCompilationException` carries: `Graph compilation failed:`, then one `[CODE] message` line per error.
- The same errors as values: `validate(graph.to_definition())` (`strata.validate`) returns every `ValidationError`, with its `code`, `node`, `related_node` and `message`. The demo checks that `compile()`'s text is exactly `compile_message` of those errors, then checks the six it expects.
- **Dangling edge** (`STRATA_ERR_DANGLING_EDGE`): `add_edge("Review", "Archve")` names a node that doesn't exist. `add_edge` doesn't check its arguments; `compile()` reports one error per such edge, with `node` the edge's `from` and `related_node` its `to`.
- **Orphan node** (`STRATA_ERR_ORPHAN`): the same typo leaves `Archive` unreachable from the entry point. A dangling edge is left out of the reachability walk, so one typo produces both errors, and the dangling-edge error says where the mistake is.
- **Unguarded cycle** (`STRATA_ERR_UNGUARDED_CYCLE`): a plain `add_edge` closing a loop (`Review` -> `Draft`) with nothing bounding how many times it can fire.
- **No path to an end** (`STRATA_ERR_NO_TERMINAL`): the typo also takes away the loop's only exit, so every path from `Draft`, `LegalReview` and `Review` loops back. A run ends at a node with no outgoing edge, and none of them can reach one, so each is reported. `Archive` would be that end, but it is already reported as an orphan.
- The rule for loops: a graph is refused only if its **plain** edges alone form a cycle. The fixed graph has two plain paths from `Draft` to `Review` (through `LegalReview`, and directly), so it holds two cycles back to `Draft`, and both go through the one guarded edge, `add_conditional_edge("Review", "Draft", needs_revision)`. The run-time predicate, not the static shape, is what bounds the loop.
- That the fixed graph doesn't just satisfy the validator: it runs, the `Draft`/`Review` loop fires three times before routing to `Archive`, and the recorded path shows both branches into `Review` were taken (`LegalReview` on the first pass, the direct edge on the next two). The program exits with code 1 if any of this differs.

## Where it differs from the twins

- Rust's `compile()` returns `StrataError::GraphInvalid` carrying the errors as values, and .NET's exception carries them too. The Mojo engine's `compile()` raises a plain `Error` with their text, so the demo gets the values from `validate()` on the graph's definition, which is what `compile()` checks.
- `nodes()` returns a `StateGraph` that each version then adds its edges to, since the Mojo builder changes in place rather than chaining.

## What it does *not* cover

- The `strata graph validate` CLI command (STRATA-SPEC-004's other entry point): [`14-graph-ci-gate`](../14-graph-ci-gate), which exports graphs with `to_definition()` and `definition_to_json` and checks them with the CLI.
- A loop whose guard never turns false: the validator accepts it as long as the loop has a way out, because it can't evaluate the predicate. `compile_with(CompileOptions().with_max_node_hops(n))` stops such a run; see [`16-loop-circuit-breaker`](../16-loop-circuit-breaker).
- The validator's checks for parallel groups: a duplicate branch in [`10-parallel-fan-out`](../10-parallel-fan-out)'s step 6, and a quorum the group can't reach in [`17-parallel-joins`](../17-parallel-joins)'s step 8.

## Run it

```bash
pixi run demo 07
```

Output of a real run:

```
Compilation rejected, as STRATA-SPEC-004 requires:
  [STRATA_ERR_DANGLING_EDGE] Edge 'Review' -> 'Archve' points at 'Archve', which is not a node in the graph.
  [STRATA_ERR_ORPHAN] Node 'Archive' is isolated and unreachable from the entry point 'Draft'.
  [STRATA_ERR_UNGUARDED_CYCLE] Unguarded cycle detected between 'Review' and 'Draft'. Add a guarded/conditional edge to protect this loop.
  [STRATA_ERR_NO_TERMINAL] Node 'Draft' has no path to an end: every path from it loops back without reaching a node with no outgoing edge.
  [STRATA_ERR_NO_TERMINAL] Node 'LegalReview' has no path to an end: every path from it loops back without reaching a node with no outgoing edge.
  [STRATA_ERR_NO_TERMINAL] Node 'Review' has no path to an end: every path from it loops back without reaching a node with no outgoing edge.

Same nodes, fixed: guarded the retry edge and fixed the typo -- compiles clean.
path: Draft -> LegalReview -> Review -> Draft -> Review -> Draft -> Review -> Archive
'Q3 roadmap' approved after 3 revision(s), archived: true
```

The order of the errors is fixed by the validator, not by declaration order: for each graph level it reports the entry point, then dangling edges, then orphans, then unguarded cycles, then nodes with no path to an end.

## Files

- `main.mojo`: the whole demo, one file
