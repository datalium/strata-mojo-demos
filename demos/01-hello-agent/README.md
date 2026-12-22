# 01 — hello-agent

The smallest possible Strata program: a one-node graph that reads `name` from its state and writes a `greeting`. No tools, no streaming, no human-in-the-loop: just enough to prove the engine and the wiring to it both work.

The twins are [`strata-demos-rust/demos/01-hello-agent`](https://github.com/datalium/strata-demos-rust/tree/main/demos/01-hello-agent) and [`strata-demos-dotnet/demos/01-hello-agent`](https://github.com/datalium/strata-demos-dotnet/tree/main/demos/01-hello-agent).

## What it demonstrates

- `StateGraph[S]()` and `add_node(name, handler)`. The builder's methods change it in place (`var builder`), where Rust's and .NET's builders are fluent.
- A handler is a plain function, `def(var S) -> S`: it takes the state and returns the new one. It can raise, which fails the run at its node.
- `compile()` running STRATA-SPEC-004's structural validation (entry point, dangling edges, orphans, unguarded cycles, a path to an end) before anything runs. It raises on a broken graph, as .NET's `Compile()` throws, where Rust returns a `Result`.
- `run(thread_id, initial_state, store)` running the graph and returning a `GraphExecutionResult[S]`: completed with its `state`, failed with an `error`, or interrupted. The demo checks which.
- Why a run of a thread takes a `CheckpointStore` even though this graph never stops early: a run writes a checkpoint only where it stops (an interrupt or a failure). The demo checks that the store holds nothing for the thread afterwards, which the twins only say in a comment.

## What it does *not* cover

- Edges, branching and `set_entry_point`: [`04-multi-node-graph`](../04-multi-node-graph)
- `compile()` refusing a graph: [`07-graph-validation`](../07-graph-validation)
- Tools and model calls (demos 02 and 03 in the twins): the Mojo engine doesn't have them yet
- Streaming a node's output: [`11-backpressure`](../11-backpressure), and from a parallel group's branches, [`10-parallel-fan-out`](../10-parallel-fan-out)
- Node timeouts and cancelling a run: [`15-async-and-cancellation`](../15-async-and-cancellation)

## Run it

```bash
pixi run demo 01
```

Output of a real run:

```
Hello, World!
```

## Files

- `main.mojo`: the whole demo, one file
