# 22 — graph-identity

Graph identity in checkpoints (`design/31-Graph-Identity.md` in [`datalium/strata`](https://github.com/datalium/strata)): shipping a new version of a graph while threads the old version wrote are still suspended. A shop's returns process, `Inspect -> Approve (a manager's sign-off) -> Refund`, waits at `Approve` for days, so when version 2 ships some version 1 threads are still in the store. Version 2 renames a state field (`amount` -> `refund_amount`), adds two (`refund_method`, `restocked`), renames a node (`Refund` -> `IssueRefund`) and adds one after it (`Restock`).

Without an identity, nothing stops version 2 from reading a version 1 thread: its frozen state has no `refund_amount`, so it wouldn't even read back as a `ReturnV2`, and its next node, `Refund`, no longer exists. With one, version 2 refuses the thread before it writes anything, unless a migration adopts it.

The twins are [`strata-demos-rust/demos/22-graph-identity`](https://github.com/datalium/strata-demos-rust/tree/main/demos/22-graph-identity) and [`strata-demos-dotnet/demos/22-graph-identity`](https://github.com/datalium/strata-demos-dotnet/tree/main/demos/22-graph-identity): same story and steps, against one SQLite file.

## What it demonstrates

- **`CompileOptions().with_graph_id(...).with_graph_version(...)`**, passed to `compile_with`. Every checkpoint the graph writes carries `graph` = `{id, version}` (a `GraphIdentity`, which prints as `'returns' version 1`), at `schema_version` 1.6.0.
- **A version 1 thread refused by version 2, with nothing written** (3 rows before and after): a failed result whose error is `ExecutionAborted`, "thread 'R-1' was written by graph 'returns' version 1, not version 2, and this graph has no migration". The thread stays resumable by version 1.
- **A different graph refused**, even with the same builder, node names and state type (`'exchanges'`), and so is a graph with no identity. An `end` (closing the waiting thread without resuming it) is refused the same way.
- **`CompiledGraph.owns(checkpoint)`**, the cheap check a worker makes before resuming: version 2 owns its own threads, not version 1's, until it has a migration.
- **`ThreadQuery().with_graph(...).with_graph_version(...)`** (with `with_states([THREAD_INTERRUPTED])`): listing one version's waiting threads through the store's `list_threads`, to drain them with the old deployment (picked by the graph on the thread's `load_latest`) and to know when the old version can be retired.
- **`CompileOptions.with_migration(...)`** adopting a version 1 thread into version 2: it sees the level as stored, refuses anything but version 1 (None), reshapes the frozen state JSON and renames the next node. It runs once, before anything is written, and not for version 2's own threads. The resume stamp is the migrated checkpoint: `R-2`'s log entry #1 has `graph_version` 2, `next_node` `IssueRefund` and the reshaped state.

## Where it differs from the twins

- **The migration is a plain function.** A Mojo migration can't capture (`def(var Checkpoint) thin raises -> Optional[Checkpoint]`), so it records the threads it adopted in a file next to the database, where Rust pushes them onto an `Arc<Mutex<Vec>>`. It takes the whole `Checkpoint` (its `levels[0]` is the graph's own level) and rewrites the frozen state as text with the engine's JSON reader, where Rust edits a `serde_json` object.
- **The frozen state is printed as stored**, in declaration order, with the migration's two new fields last; Rust re-serializes it with `serde_json`, which sorts the keys.
- **Reading the file.** Like the Rust twin, it reads the file through the store's query API (`list_threads` and `get_log`), not with raw SQL as the .NET twin does. The database is `strata-demo-22-identity/returns.db` under the temp dir (`$TMPDIR`, else `/tmp`), deleted at the start of each run and left behind afterwards. Each step opens the file afresh, as the twins do.

## What it does *not* cover

- **Identity inside a subgraph**: this demo's graphs are flat (subgraphs are [`13-subgraph-composition`](../13-subgraph-composition)).
- **Waits and the wake driver** (`wake_due` listing only its own graph's threads): the Mojo engine has neither.
- **The exported definition's `identity`** (the engine writes it; `tests/test_identity.mojo` checks it), run events and the CLI's `thread list --graph`.
- **Automatic migration.** A migration is the application's code; the engine has no version order or schema diff.

## Run it

```bash
pixi run demo 22
```

Output of a real run:

```
=== Step 1: version 1 is deployed; two returns wait for approval ===
  R-1 ($120) waits at Approve, written by 'returns' version 1
  R-2 ($75) waits at Approve, written by 'returns' version 1

=== Step 2: version 2 is deployed, with no migration ===
  R-3 ($40) is new: version 2 runs it, and it waits at Approve, written by 'returns' version 2
    list_threads (each thread's head, with the graph that wrote it):
      R-1  interrupted  graph_id returns  graph_version 1  schema_version 1.6.0
      R-2  interrupted  graph_id returns  graph_version 1  schema_version 1.6.0
      R-3  interrupted  graph_id returns  graph_version 2  schema_version 1.6.0
  Version 2 resumes R-1: thread 'R-1' was written by graph 'returns' version 1, not version 2, and this graph has no migration
  Checkpoint rows before and after: 3 and 3. R-1 still waits, resumable by version 1.
  v2.owns(R-1): false, v2.owns(R-3): true

=== Step 3: a different graph can't take a returns thread ===
  'exchanges' resumes R-1:      thread 'R-1' was written by graph 'returns' version 1, not 'exchanges' version 1
  An unnamed graph resumes R-1: thread 'R-1' was written by graph 'returns' version 1, and this graph has no identity
  'exchanges' ends R-1:         thread 'R-1' was written by graph 'returns' version 1, not 'exchanges' version 1

=== Step 4: the query port lists each version's waiting threads ===
  returns version 1, interrupted: R-1, R-2
  returns version 2, interrupted: R-3
  R-1 was written by version 1, so it goes to version 1:
    completed: inspected / sent for approval / refunded $120

=== Step 5: version 2 is redeployed with a migration for version 1 threads ===
  v2.owns(R-2) without the migration: false; with it: true
  Version 2 resumes R-2: completed: inspected / sent for approval / refunded $75 to original-payment / restocked
  R-2's log (get_log): the resume stamp carries the migrated identity, state and next node:
    #0 graph_version 1  next_node Refund       frozen_state {"return_id":"R-2","amount":75,"inspected":true,"refunded":false,"log":["inspected","sent for approval"]}
    #1 graph_version 2  next_node IssueRefund  frozen_state {"return_id":"R-2","refund_amount":75,"inspected":true,"refunded":false,"log":["inspected","sent for approval"],"refund_method":"original-payment","restocked":false}
  returns version 1, interrupted: none: version 1 can be retired

=== Done: what the file holds now ===
    list_threads (each thread's head, with the graph that wrote it):
      R-1  resumed      graph_id returns  graph_version 1  schema_version 1.6.0
      R-2  resumed      graph_id returns  graph_version 2  schema_version 1.6.0
      R-3  resumed      graph_id returns  graph_version 2  schema_version 1.6.0
```

The demo checks each claim (the refusal messages, that an end is refused like a resume, that refusals write nothing, `owns`, the listings by version, that the migration ran once and the stamp is the migrated checkpoint) and exits with code 1 if one fails. A completed run writes nothing (the engine saves a checkpoint only at a boundary or a failure), so a finished return's head is its resume stamp, `resumed`.

## Files

- `main.mojo`: the whole demo, one file: both versions' states and graphs, the migration and the steps
