# 18 — map-fan-out

Dynamic fan-out with a map (`design/27-Map-Fan-Out.md` in [`datalium/strata`](https://github.com/datalium/strata)). An accounts-payable check: an invoice arrives with however many lines it has, and `AuditLines` runs the same compiled child graph (`Classify` -> `CheckPrice` -> `Score`) once per line before `Decide` approves the invoice or holds it for review.

```
AuditLines (map: one LineAudit child per invoice line, keyed by line id) -> Decide
```

How it differs from its neighbours: demo [10](../10-parallel-fan-out)'s parallel group has branches fixed when the graph is built, and demo [13](../13-subgraph-composition)'s subgraph runs one child graph inside one node. A map reads a list from the state when the node starts, so how many children run is only known at run time. To the parent it is still one node and one hop.

The twins are [`strata-demos-rust/demos/18-map-fan-out`](https://github.com/datalium/strata-demos-rust/tree/main/demos/18-map-fan-out) and [`strata-demos-dotnet/demos/18-map-fan-out`](https://github.com/datalium/strata-demos-dotnet/tree/main/demos/18-map-fan-out): the same invoices, scenarios and messages, and the same checks except those that read the run's events, which the Mojo engine doesn't have yet (see below).

## What it demonstrates

- **`add_map_with(name, items, key, child, input, reducer, options)`** (and `add_map` without options): `items` reads the lines from the state (`def(S) -> List[I]`), `key` names each one (`def(I) -> String`), `child` is a `CompiledGraph[LineAudit]`, `input` builds each child's start state (`def(S, var I) -> T`), and the plain reducer gets the children's final states as a `List[T]` **in list order**.
- **The fan-out** (scenario 1): 12 lines, each item's nodes at **`AuditLines/<line id>/<node>`** (`ctx.node_path()`), and 36 child nodes run (12 x 3).
- **`max_concurrency` is 8 by default and never unbounded** (scenarios 1 and 1b): the price service sees exactly 8 lookups in flight with the default (`MapOptions.DEFAULT_MAX_CONCURRENCY`), and exactly 3 with `with_max_concurrency(3)`. The first wave is the first lines in list order: the limit takes items in list order. It is an `Int`, not an `Optional` as on `ParallelGroupOptions`, and `compile()` refuses `0` (step 5).
- **The required key, and what fails the map before anything starts** (scenario 2): a duplicate key, a key containing `/`, an empty key, or more items than `with_max_items(50)` fail the map **fatally**, with no item started and no lookup made. The list comes from the state, so a retry would see the same list: `RecoveryPolicy.retry(3)` on the map doesn't run.
- **A failing item, and how its kind propagates** (scenario 3). A child failure fails the item with the child's kind, and the map with the group runner's rule:
  - an unknown SKU is a fatal `NodeError` in the child's `CheckPrice`; neither the child's `retry(1)` nor the map's `retry(2)` runs, and the message names the item and the child node: `item 'L03': failed at 'CheckPrice' after 1 attempt(s): unknown SKU 'INK-X9'`
  - a busy price service is `NodeError.transient_after(.., 2000)`. The child's own `retry(1)` runs out first, then the item and the map fail transiently, and the map's `failed` checkpoint carries `error_kind = transient` and `strata.retry_after_ms = 2000`
  - with `retry(1)` on the map, the retry re-runs **every** line, the one that had succeeded included: there is no per-item retry
- **`add_map_with_outcomes(...)` with `MapOptions().keep_succeeded()`** (scenario 4): the reducer sees every line's `BranchOutcome` (`name` is the key) in list order, with `join_met` false and an empty `deciding`. The line that failed is flagged for review with its own error and kind, and no other line is cancelled because of it: every other line is `succeeded`.
- **`compile()` refuses a child with an interrupt boundary** (step 5): a map item can't freeze for a human, so `map 'AuditLines' runs a graph with an interrupt boundary at 'Score'; a map item can't freeze`. The check looks into subgraphs inside the child too (`'Review/Score'`).

The concurrency peaks are exact, not a matter of timing: the price service holds each lookup until the expected number are in flight together, then lets everything through.

## Where it differs from the twins

- **No run events.** The Mojo engine has no observer and no run events yet, so there is no `MapExpanded`, `BranchStarted` or `NodeCompleted` to read. Instead:
  - **the keys in list order** are what the reducer was handed, and **"items started in list order"** becomes the first wave at the price service: exactly the first 8 lines (3 with a limit of 3), since a later line can't start until one of them has finished. Which of those 8 starts first isn't fixed, so the demo prints them sorted.
  - **each item's node paths** are written by the child's nodes themselves, from `ctx.node_path()`, to a file per item, and counted from there.
  - **"no item started"** in scenario 2 is no node path written and no lookup made.
  - **the map's retry** in scenario 3b is counted from a streaming run, which sends its reader a `retry` chunk for `AuditLines` before re-running the map, where the twins see a second `MapExpanded` (attempt 2).
  - **"no line cancelled"** in scenario 4 is read from the statuses the reducer was handed.
- **The price service keeps its state in files.** Handlers can't capture in Mojo 1.3 and items run on threads, so each lookup is a file of its own in `strata-demo-18-map/` under the temp dir (`$TMPDIR`, else `/tmp`): `lookup-<time>-<line>-<sku>`, holding how many lookups were in flight when it arrived, beside an `inflight-...` file it removes when it answers. Making, listing and removing files is safe across threads, where appending to one shared file isn't. The gate is a file too. The folder is emptied before each run and deleted at the end.
- **A list of structs in a state.** `strata.state` writes a list of plain values only, so `Invoice`'s lines and audits are a `JsonList[T]` of the demo's own, a `JsonField` that writes and reads each item as the state writer writes a struct. A state is written to JSON when a run fails, so scenarios 2 and 3 need it.
- **The outcomes reducer writes down what it saw** (`seen`, `failures`, `join_met`, `deciding`) in the state, where the twins' closure keeps the `BranchOutcomes` beside it.
- **Names and kinds.** Statuses are the engine's strings (`succeeded`, `failed`), where Rust prints its enum (`Succeeded`), and names are the Mojo engine's (`PartialResults.KEEP_SUCCEEDED`, `MapOptions.DEFAULT_MAX_CONCURRENCY`). Every node is a plain or fallible node (Rust's inline and async nodes don't exist here). Money is integer cents, as in Rust.

## What it does *not* cover

- **Joins on a map** (`with_join(JoinPolicy.first_success())`, `first_matching(..)`, `quorum(n)`): a map takes the same joins as a group, and [`17-parallel-joins`](../17-parallel-joins) shows them on a group.
- **`with_item_timeout(..)`, `with_cancel_siblings_on_failure(False)`, and items winding down.** An item the map gives up on stops at its current child node, and the map waits for it.
- **Streaming from items** (chunks named `<map>/<key>/<node>`), a map inside a subgraph, the cancelled-run checkpoint, and the hop limit per item.
- **The exported definition** (`kind: "map"` with the child as a template, `schema_version` `1.3.0`).
- **No live service.** The price list is a table in the code.

## Run it

```bash
pixi run demo 18
```

Takes well under a second after it compiles: no retry here has a backoff, so the 2 s retry hint is recorded but never slept on. The demo checks each claim it prints (the first waves, peaks, paths, list order, messages, error kinds, retry hints, lookup sequences, the retry count, statuses) and exits with code 1 if one fails.

Output of a real run:

```
=== Scenario 1: a 12-line invoice -- one child graph per line, default options ===
  First wave at the price service, held until 8 were in flight: L01, L02, L03, L04, L05, L06, L07, L08 -- the limit takes lines in list order.
  Peak price lookups in flight: 8 (MapOptions.DEFAULT_MAX_CONCURRENCY = 8); the other 4 lines waited for a slot.
  One item's child nodes: AuditLines/L07/Classify -> AuditLines/L07/CheckPrice -> AuditLines/L07/Score
  Child nodes run: 36 (12 lines x 3 nodes)
  Reducer got the audits in list order:
    L01 PAP-A4   paper      score 100
    L02 PAP-A3   paper      score 100
    L03 INK-K    toner      score 100
    L04 INK-C    toner      score 100
    L05 PEN-BLU  stationery score 100
    L06 PEN-RED  stationery score 100
    L07 PAD-A5   paper      score 100
    L08 FLD-GRN  stationery score 100
    L09 INK-M    toner      score  52  billed 79.50, list 71.00 (+12%)
    L10 SVC-INST service    score 100
    L11 PAP-A4   paper      score 100
    L12 SVC-DLV  service    score 100
  Decision: hold: L09 billed 79.50, list 71.00 (+12%)

=== Scenario 1b: the same invoice with max_concurrency = 3 (the price API's own limit) ===
  Peak price lookups in flight: 3; the first wave was L01, L02, L03.

=== Scenario 2: bad lists fail before any line is looked at -- even with retry(3) on the map ===
  an exported row repeated   -> fatal, attempts 1, lookups 0: map 'AuditLines': items 1 and 2 have the same key 'L02'
  a split line               -> fatal, attempts 1, lookups 0: map 'AuditLines': item 1 has the key 'L02/1', which contains '/'
  a line with no id          -> fatal, attempts 1, lookups 0: map 'AuditLines': item 1 has an empty key
  60 lines, limit 50         -> fatal, attempts 1, lookups 0: map 'AuditLines' has 60 items, more than its limit of 50

=== Scenario 3a: an unknown SKU (fatal) -- retry(2) on the map, retry(1) on CheckPrice inside the child ===
  Failed at 'AuditLines' after 1 attempt(s), fatal:
    item 'L03': failed at 'CheckPrice' after 1 attempt(s): unknown SKU 'INK-X9'
  Fatal in the child, fatal for the item, fatal for the map: neither retry policy ran.

=== Scenario 3b: the price API is busy (transient, retry in 2 s) -- one request at a time ===
  No retry on the map: failed, transient, strata.retry_after_ms = 2000:
    item 'L02': failed at 'CheckPrice' after 2 attempt(s): price service busy (429)
  Lookups: L01, L02, L02 -- L03 never started.
  With retry(1) on the map: approve, after 1 retry of the whole map.
  Lookups: L01, L02, L02, L01, L02, L03 -- the retry re-ran L01, which had succeeded.

=== Scenario 4: PartialResults.KEEP_SUCCEEDED -- audit what can be audited, flag the rest ===
  Reducer saw (list order): L01 succeeded, L02 succeeded, L03 failed, L04 succeeded, L05 succeeded; join_met: false
  L03's error: fatal, "failed at 'CheckPrice' after 1 attempt(s): unknown SKU 'INK-X9'"
  Decision: hold: 2 line(s) need review
    - L03 not audited: failed at 'CheckPrice' after 1 attempt(s): unknown SKU 'INK-X9'
    - L05 billed 52.00, list 45.00 (+16%)

=== Step 5: a child graph that could pause for a human is refused at compile() ===
  Refused: map 'AuditLines' runs a graph with an interrupt boundary at 'Score'; a map item can't freeze
  Refused: map 'AuditLines' runs a graph with an interrupt boundary at 'Review/Score'; a map item can't freeze
  Refused: map 'AuditLines' has a max_concurrency of 0; it must be at least 1
  (max_concurrency is an Int, not an Optional: a map is never unbounded.)

=== Done: one child graph per line, bounded, keyed, and failing the way its children failed. ===
```

## Files

- `main.mojo`: the whole demo, one file: the states (and `JsonList`), the price service and its files, the child and parent graphs, the reducers and the scenarios
