# 04 — multi-node-graph

A "diamond" shaped graph computing an order receipt: a linear chain (`CalculateSubtotal` -> `ApplyDiscount`) feeds a conditional branch (`TagBulkShipping` or `TagStandardShipping`, chosen by order size) that converges back into a shared `FormatReceipt` node. It is the first demo to wire nodes together with edges, and the first to branch on run-time state.

The twins are [`strata-demos-rust/demos/04-multi-node-graph`](https://github.com/datalium/strata-demos-rust/tree/main/demos/04-multi-node-graph) and [`strata-demos-dotnet/demos/04-multi-node-graph`](https://github.com/datalium/strata-demos-dotnet/tree/main/demos/04-multi-node-graph), with the same graph, output and checks.

## What it demonstrates

- `add_edge(from_, to)` chaining more than one node into a path: the engine follows edges, not the order nodes were added in.
- `add_conditional_edge(from_, to, condition)`: a run-time predicate (`def(OrderState) -> Bool`) evaluated against the state the `from_` node just returned. When a node has more than one edge, they're tried in the order they were added, and the first that matches wins. This demo adds the conditional edge (the "if": 10+ units ships freight) before a plain `add_edge` to the other branch (the "else"). A plain edge always matches, so putting one last is how you write a default branch. Without one, a state no condition matches fails the run with `NoMatchingEdge` (`result.error.value().kind`), a gap `compile()` can't see because it depends on run-time state.
- The graph runs twice, once per sample order, and checks that each took the branch it should (`bulk-order-thread` takes `TagBulkShipping`, `standard-order-thread` takes `TagStandardShipping`). It exits with code 1 if not.
- Both branches reconverging on one `FormatReceipt` node: edges can rejoin.
- `add_node` order is bookkeeping, not run order: this demo adds `FormatReceipt` *first* to prove it, then uses `set_entry_point("CalculateSubtotal")` to override the "first node added is the entry point" default that `01-hello-agent` relies on.

## Where it differs from the twins

- Each handler and the condition are named functions, not closures: Mojo 1.3 keeps a function in a graph only when it captures nothing.
- Where Rust's handlers `expect` a field an earlier node set, these raise an `Error` (`needed`), which would fail the run at that node with the message. Given the edges, none does.
- Mojo has no `{:.2}` format, so `dollars` writes an amount to the cent. The output is the same.

## What it does *not* cover

- Loops, and what `compile()` says about them: [`07-graph-validation`](../07-graph-validation)
- Branches that run *concurrently* rather than one-or-the-other: [`10-parallel-fan-out`](../10-parallel-fan-out) (parallel groups), and a fan-out over a list read at run time, [`18-map-fan-out`](../18-map-fan-out).
- Pausing for a human: [`05-hitl-interruption`](../05-hitl-interruption).

## Run it

```bash
pixi run demo 04
```

Output of a real run:

```
12x widget @ $9.50 = $114.00 (- $11.40 discount) => $102.60 [bulk order, ships via freight]
3x widget @ $9.50 = $28.50 (- $0.00 discount) => $28.50 [standard shipping]
```

## Files

- `main.mojo`: the whole demo, one file
