# 16 — loop-circuit-breaker

The loop circuit breaker: STRATA-SPEC-004's max node hops (`design/24-Loop-Circuit-Breaker.md` in [`datalium/strata`](https://github.com/datalium/strata)). A meeting-scheduling agent proposes a slot, checks the attendees' calendars, and loops back to propose another while someone is busy. The back edge is guarded, so `compile()` accepts the graph: validation is structural and can't know whether the guard ever turns false. With an attendee on leave all week it never does, and the agent re-plans forever. In a real agent every pass is an LLM call. `compile_with(CompileOptions().with_max_node_hops(12))` caps every thread at 12 node starts.

The twins are [`strata-demos-rust/demos/16-loop-circuit-breaker`](https://github.com/datalium/strata-demos-rust/tree/main/demos/16-loop-circuit-breaker) and [`strata-demos-dotnet/demos/16-loop-circuit-breaker`](https://github.com/datalium/strata-demos-dotnet/tree/main/demos/16-loop-circuit-breaker): same agent, calendars and meetings, the same hop counts and messages.

## What it demonstrates

- **A loop that converges never notices the limit** (scenario 1). Alice + Ravi is booked in 7 hops (three proposals, three checks, one invite). `graph.max_node_hops()` is 12.
- **A loop that doesn't converge is refused before hop 13** (scenario 2). Alice + Bob + Dana ends in a failed result whose `StrataError` is `HopLimitExceeded` at `ProposeSlot`, hops 12, limit 12. The refused node never runs. It is an error inside a failed result, so code that already handles failure catches it. The `failed` checkpoint sits at the refused node (`suspended_node` and `next_node` both `ProposeSlot`), with `error_kind = hop_limit`, the message in `error`, `strata.hops = 12`, no `attempts` (nothing was attempted), and the last committed state (six proposals).
- **A retry isn't a hop** (scenario 3). `CheckCalendars` is a fallible node (`add_fallible_node`) with `RecoveryPolicy.retry(1)`, and here the calendar API fails the first attempt of every check with a transient `calendar API returned 503`. Under a limit of exactly 7, the meeting still completes: 10 handler calls (`CheckCalendars` 6) in 7 node starts. With 6 it trips at `SendInvite`. With a limit of N the N-th node runs, and only the node that would be N+1 is refused.
- **The count survives interrupts and resumes** (scenario 4). With an interrupt boundary on `ProposeSlot` (the organizer reviews each proposal), the thread freezes six times. Each checkpoint carries `strata.hops` (1, 3, 5 … 11), and each `resume` is made by a **freshly built graph**, as another process would make it. The thread trips at the same node, after the same 12 node starts, as the run without interrupts.
- **`RunOptions.with_max_node_hops` replaces the limit for one run** (scenario 5):
  - resuming the tripped thread as it is trips again at once, and runs nothing
  - an operator drops Dana with a typed override (`HumanSignal.approve(..).with_json_override("attendees", '["Alice","Bob"]')`) and calls `resume_with(.., RunOptions().with_max_node_hops(20))`. The count goes on from the stored 12 (hops 13-15), and the meeting is booked
  - a test can `run_with` the production graph and a *lower* limit (5)
  - a graph compiled with no limit (`max_node_hops()` is `None`) gets one for a single run (4)
- **A limit below 1 is refused** (step 6): `compile_with` raises `max_node_hops must be at least 1`, and `run_with` a per-run 0 fails with `ExecutionAborted` (`a run's max_node_hops must be at least 1`) without writing anything.

## Where it differs from the twins

- **The node counts are a file.** Handlers can't capture in Mojo 1.3, so each handler call appends the node's name to `calls.txt` in `strata-demo-16-hops/` under the temp dir (`$TMPDIR`, else `/tmp`), marked when it is a retry (`ctx.attempt()` above 1), where the twins use a shared counter. Whether the calendar API is flaky is a file in the same folder, where the twins pass a flag to the closure. The folder is deleted at the start and the end of a run.
- **How it prints.** `max_node_hops()` prints as `12` (an `Optional[Int]`), not `Some(12)`; a status as stored (`failed`), not `Failed`; and the refused compile is a raised error, as in .NET, where Rust returns `Err(StrataError::CompilationFailed(..))`.

## What it does *not* cover

- **Limits inside subgraphs.** This demo's graph is flat (subgraphs are [`13-subgraph-composition`](../13-subgraph-composition)). In the twins, each compiled graph counts its own hops, and a subgraph node is one hop to its parent.
- **Fallbacks and parallel groups.** A fallback is a hop of its own, and a parallel group is one hop however many branches it runs, its retries included; this demo uses neither.
- **Telemetry.** The twins' engines also emit a run event and a counter for the trip. The Mojo engine has neither.
- **Per-node visit limits, and token or cost budgets.** The breaker counts all node starts at a level.
- **A live LLM.** The "agent" proposes slots in a fixed order, and the calendars are a lookup.

## Run it

```bash
pixi run demo 16
```

The demo checks every claim it prints and exits with code 1 if one fails.

Output of a real run (identical on every run):

```
Calendars: Ravi is busy Mon 09:00 and Mon 14:00; Dana is on leave all week.
The agent proposes, in order: Mon 09:00, Mon 14:00, Tue 10:00, Tue 15:00, Wed 11:00, then starts over.

=== Scenario 1: Alice + Ravi -- the loop converges, the limit is never reached ===
  Compiled with max_node_hops = 12.
  Tried: Mon 09:00 Ravi busy | Mon 14:00 Ravi busy | Tue 10:00 free
  Nodes started: 7 (ProposeSlot 3, CheckCalendars 3, SendInvite 1). Invite: 'Q4 planning' Tue 10:00 for Alice, Ravi

=== Scenario 2: Alice + Bob + Dana -- the agent re-plans until the breaker trips ===
  HopLimitExceeded: node 'ProposeSlot', hops 12, limit 12
  Message: hop limit of 12 reached: node 'ProposeSlot' would be hop 13
  It is a StrataError inside a failed result, so code that handles failure catches it: True
  Nodes started: 12 (ProposeSlot 6, CheckCalendars 6, SendInvite 0) -- the 13th never ran.
  Checkpoint: failed at ProposeSlot, 6 proposals in the frozen state
    metadata { error = hop limit of 12 reached: node 'ProposeSlot' would be hop 13, error_kind = hop_limit, strata.hops = 12 }

=== Scenario 3: the calendar API fails once per check -- retry(1) on CheckCalendars ===
  max_node_hops = 7: completed. Handler calls: 10 (ProposeSlot 3, CheckCalendars 6, SendInvite 1); nodes started: 7.
  max_node_hops = 6: hop limit of 6 reached: node 'SendInvite' would be hop 7
  With a limit of N the N-th node runs; only the node that would be N+1 is refused.

=== Scenario 4: the organizer reviews every proposal -- an interrupt boundary inside the loop ===
  run       -> Interrupted after ProposeSlot (proposal 1: Mon 09:00), strata.hops = 1
  resume 1  -> Interrupted after ProposeSlot (proposal 2: Mon 14:00), strata.hops = 3
  resume 2  -> Interrupted after ProposeSlot (proposal 3: Tue 10:00), strata.hops = 5
  resume 3  -> Interrupted after ProposeSlot (proposal 4: Tue 15:00), strata.hops = 7
  resume 4  -> Interrupted after ProposeSlot (proposal 5: Wed 11:00), strata.hops = 9
  resume 5  -> Interrupted after ProposeSlot (proposal 6: Mon 09:00), strata.hops = 11
  resume 6  -> hop limit of 12 reached: node 'ProposeSlot' would be hop 13
  Nodes started across 7 runs: 12 (ProposeSlot 6, CheckCalendars 6, SendInvite 0) -- the same trip as scenario 2.

=== Scenario 5: RunOptions.with_max_node_hops -- one run's limit, higher or lower ===
  Resuming scenario 2's thread as it is: hop limit of 12 reached: node 'ProposeSlot' would be hop 13 (nodes run: 0)
  Resumed with attendees = [Alice, Bob] and RunOptions().with_max_node_hops(20):
    nodes run: 3 (hops 13-15, counted on from the stored 12). Invite: 'Offsite' Mon 14:00 for Alice, Bob
  A test runs the bookable meeting with RunOptions().with_max_node_hops(5): hop limit of 5 reached: node 'CheckCalendars' would be hop 6
  A graph compiled with no limit (max_node_hops = None) gets one for a run: hop limit of 4 reached: node 'ProposeSlot' would be hop 5

=== Step 6: a limit below 1 is refused, by compile_with and by run_with ===
  compile_with raised: max_node_hops must be at least 1
  run_with failed, ExecutionAborted: a run's max_node_hops must be at least 1; nothing written

=== Done: the breaker stopped a loop that never converged, counted through retries and interrupts, and let one run go further. ===
```

## Files

- `main.mojo`: the whole demo, one file: `Meeting`, the calendars, the node counts, the graph and the scenarios
