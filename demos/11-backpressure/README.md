# 11 — backpressure

Backpressure (STRATA-SPEC-001): what happens when a node produces output faster than anyone reads it. The spec's claim is that the stream channel is bounded at 1024 chunks and that a full channel **pauses the node** instead of dropping tokens or buffering without limit.

This demo proves it **through the real engine**: a streaming node added with `add_streaming_node(...)` and run with `CompiledGraph.run_streaming(...)`, whose `StreamingRun` the demo reads with `recv()`, stops reading, drops, or cancels. The flood node emits 20 000 tokens as fast as it can (19 times the channel), read by three deliberately bad consumers. No network and no LLM: every token is just its own sequence number, so the consumer can prove none went missing or arrived out of order.

```
Flood (a streaming node: 20 000 tokens) -> Summarize
```

The twins are [`strata-demos-rust/demos/11-backpressure`](https://github.com/datalium/strata-demos-rust/tree/main/demos/11-backpressure) and [`strata-demos-dotnet/demos/11-backpressure`](https://github.com/datalium/strata-demos-dotnet/tree/main/demos/11-backpressure). Scenarios 1 and 2 are the same. Scenario 3 has the Rust twin's first two parts. Its third part, a sync handler that stays blocked after the run ends, doesn't happen here (see below).

## What it demonstrates

- **A streaming node.** `Flood` is added with `add_streaming_node(name, def(var S, StreamContext) raises -> S)` and emits with `stream.emit_token(...)`, which waits while the channel is full, and raises `ChannelClosed` once the stream is closed.
- **Scenario 1, a stalled consumer.** Nothing reads. The node freezes at **exactly 1023 tokens**: the channel holds 1024 chunks, and one slot is taken by the `node_start` chunk the engine sends before the node body runs. The demo checks the count, and that the handler is still running (paused, not dead) 300 ms later. Then the consumer starts reading and gets **all 20 000 tokens, in order**, with one `node_start`/`node_end` pair per node: pausing cost time, not data.
- **Scenario 2, a slow consumer.** The consumer reads 250 tokens, naps 1 ms, repeats. Every time it reads a token it samples how far ahead the producer is; the largest lead over the whole run is **≤ 1024** (and ≥ 512, so the scenario can't pass vacuously with a producer that never got ahead). The producer runs flat out and hits the wall over and over, yet nothing is dropped.
- **Scenario 3, an abandoned consumer**, two ways:
  - **a) It drops the run** without reading or asking for its result. Dropping a `StreamingRun` closes its stream and waits for the run to end. The pending `emit_token` **raises `ChannelClosed`** rather than hanging, the node stops, `Summarize` runs, and the run completes.
  - **b) It keeps the run but never reads again** (a stuck UI thread, say), so nothing will free a slot. The caller cancels the token it passed with `run_streaming_with(.., RunOptions().with_cancellation(token))`. The run ends **cancelled (`requested`) at `Flood`** with nobody reading, and its end closes the stream, which releases the handler blocked in `emit_token` (`ChannelClosed`), so it emits nothing more. The store holds a resumable **`cancelled` checkpoint** at `Flood`, and the 1023 tokens already queued can still be read: the stream ends with no `node_end` for the stopped node.
- The whole time, the run is watched from outside with an atomic counter of emits that have *returned* (a blocked emit hasn't), since node state is only visible once the run ends.

## Where it differs from the twins

- **A blocked producer is released when the run ends.** All of this engine's handlers are sync: an attempt the engine gives up on runs on until it returns. When a streaming run ends, the engine closes its stream, and that wakes a send waiting for room, which raises `ChannelClosed`. So scenario 3b's handler is released as soon as the run ends, as in the .NET twin. In Rust, an async handler's future is dropped where it waits. A sync handler blocked in `emit_token_blocking` stays blocked after the run ends, and is released only when the receiver is dropped: that is the Rust twin's 3c, which has no counterpart here.
- **Dropping the run, not a receiver.** A Rust consumer drops its `Receiver`. Here the consumer drops the `StreamingRun`, which closes the stream and then waits for the run to end, so the demo sees the run finished as soon as the drop returns. The demo drops it inside a function that takes it (`let_go(run^)`). An `_ = run^` in `main` didn't run the destructor there, but later.
- **The producer is watched through the heap.** A handler can't capture in Mojo 1.3, and the run goes on a thread of its own, so the counters (`Progress`: emits returned, how the handler ended, what `Summarize` saw) live on the heap, with their address in the state, as the engine's own tests keep theirs. Files, which the other Mojo demos use, would be too slow for 20 000 tokens.
- **No queue length.** `StreamingRun` doesn't say how many chunks are queued, so where Rust checks `receiver.len() == 1024`, this demo checks only the 1023 tokens emitted, and counts the chunks once it reads them.
- **Names.** Chunk types and statuses are the engine's strings (`node_start`, `cancelled`, `requested`).

## What it does *not* cover

- **Only one producer.** A parallel group's streaming branches write to the same channel concurrently, attributed to `<group>/<branch>` ([`10-parallel-fan-out`](../10-parallel-fan-out)); this demo floods from one node.
- **Only the default capacity.** `run_streaming` always creates the channel at 1024 (`DEFAULT_CHANNEL_CAPACITY`); there's no way to ask for another bound through the engine.
- **Resuming the cancelled thread.** The demo checks the checkpoint is there; resuming a cancelled checkpoint is shown in [`15-async-and-cancellation`](../15-async-and-cancellation).
- **A deadline or a node timeout.** `RunOptions.with_deadline` and `set_timeout` stop a run or an attempt the same way; see demo 15.
- **No throughput numbers.** The demo checks counts and orderings, never speed. The elapsed time it prints depends on the consumer's naps and the OS timer.
- **No lossy mode.** There is no drop-oldest / drop-newest policy; the channel either has room or the node waits.

## Run it

```bash
pixi run demo 11
```

It takes about a second after it compiles. The demo checks every claim it prints and exits with code 1 if one fails. Output of a real run (the `ms` figure in scenario 2 will differ, and the largest lead is 1023 or 1024 depending on timing):

```
=== Scenario 1: the consumer stalls (reads nothing) ===
  Consumer has read nothing. The flood node wants to emit 20000 tokens; after 300 ms it has emitted 1023.
  The channel is full: capacity 1024 = the engine's node_start + 1023 tokens.
  The node is still running -- paused in emit_token, not dropping.
  Now the consumer starts reading...
  Received 20000 tokens in order: true. Lifecycle chunks: 2 node_start, 2 node_end (one pair per node).
  Flood emitted 20000 of 20000 tokens
  Nothing lost: pausing the node cost time, not data (20000 tokens is 19x the channel).

=== Scenario 2: the consumer is slow (reads 250 tokens, then naps 1 ms) ===
  Received 20000 tokens in order: true, in 89 ms.
  Largest lead the producer ever had over the consumer: 1024 tokens (capacity 1024).
  Flood emitted 20000 of 20000 tokens
  The producer ran flat out and hit the wall over and over; it never got more than 1024 tokens ahead.

=== Scenario 3: the consumer walks away while the node is frozen ===
  a) It drops the run:
  The node is frozen at 1023 tokens. Dropping the run without reading or asking for its result...
  The pending emit_token raised ChannelClosed; the node stopped, and the graph ran to the end: Summarize saw Flood emitted 1023 of 20000 tokens.

  b) It keeps the run but never reads again:
  The node is frozen at 1023 tokens, and 300 ms later still waiting in emit_token. Nothing reads, so nothing will free a slot.
  The caller gives up and cancels the run's token.
  The run ended without anyone reading, and closed its stream: the blocked emit_token raised ChannelClosed and the handler emitted nothing more (1023 tokens).
  The run ended cancelled (requested) at 'Flood'.
  The 1023 tokens already queued are still readable; the stream ends with 1 node_start and 0 node_end (a cancelled node gets none).
  The store holds a 'cancelled' checkpoint at 'Flood': a resume would re-enter Flood with its starting state.
  So a producer blocked on an abandoned stream is released either way: by the consumer dropping the run, or by the run ending.

=== Done: the 1024-chunk channel paused the producer instead of dropping tokens, never let it run further ahead than its capacity, and an abandoned producer was released. ===
```

## Files

- `main.mojo`: the whole demo, one file: the graph (`Flood` -> `Summarize`), the `Progress` counters, the consumers (`drain`, `let_go`) and the three scenarios
