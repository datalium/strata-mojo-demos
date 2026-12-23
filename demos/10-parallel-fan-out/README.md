# 10 — parallel-fan-out

Parallel fan-out / fan-in (`design/14-Parallel-Execution.md` in [`datalium/strata`](https://github.com/datalium/strata)). A trip planner, `ParseRequest` -> `GatherInfo` -> `BuildItinerary`, where `GatherInfo` is a **parallel group**: it asks three simulated services at once (flights 300 ms, hotels 200 ms, weather 100 ms) and merges what they return with a reducer. To the rest of the graph the group is one ordinary node, with ordinary edges in and out.

The twins are [`strata-demos-rust/demos/10-parallel-fan-out`](https://github.com/datalium/strata-demos-rust/tree/main/demos/10-parallel-fan-out) and [`strata-demos-dotnet/demos/10-parallel-fan-out`](https://github.com/datalium/strata-demos-dotnet/tree/main/demos/10-parallel-fan-out). This demo tells their scenarios 1 to 5 and step 6, and keeps their numbers.

## What it demonstrates

- `add_parallel_group(name, branches, reducer)` with a `ParallelBranches[S]` builder, `.fallible_branch(name, handler)` for each branch. A branch handler is a `def(var S) raises NodeError -> S`: it gets its own copy of the state as it was when the group started and returns its own result state, so branches can't see (or race with) each other. It raises the `NodeError` its service answered with, transient or fatal (`.branch(...)` takes a handler that raises a plain `Error`, which always fails fatally).
- **Real concurrency.** Each branch runs on its own POSIX thread. Scenario 1 checks that the group took at least as long as its slowest branch (300 ms) and less than the 600 ms sum, and that the peak number of branches in flight was 3 of 3.
- **A deterministic merge.** The services *finish* in the order weather, hotels, flights, but the reducer receives their results in **declaration order** (flights, hotels, weather), so the merged log is identical on every run. The reducer also gets the entry state, so each branch's contribution can be a delta (here: the log lines added after the entry log).
- **Failure is handled at the group level.** A branch fails by raising. The first failure fails the group at once, as one node, and the group's `RecoveryPolicy` (`set_recovery_policy("GatherInfo", ...)`) decides what happens next. The group's failure is fatal if any failed branch's was, transient otherwise.
  - **Scenario 2: a transient blip retries the whole group.** Hotels times out once under `RecoveryPolicy.retry(2)`. The retry starts at 200 ms, when hotels fails, and runs *every* branch again: 6 service calls, not the 4 a hotels-only retry would make, so branches must be safe to repeat. The failed attempt's log lines are discarded, and the run completes at 500 ms.
  - **Scenario 3: a fatal error falls back.** Hotels rejects the request under `retry(3).with_fallback("UseCachedPlan")`. A fatal error skips all 3 retries (3 calls), and `UseCachedPlan` runs on the state from before the group: weather's answer is discarded with the failed group. `UseCachedPlan` has no ordinary edge into it, and `compile()` doesn't flag it as an orphan: the fallback route counts as a guarded edge.
  - **Scenario 4: with no fallback, the error names the branch.** Under `retry(3)`, the same fatal error fails the run at once: the run returns at 200 ms, when hotels fails, without waiting for flights. The error is the group's `NodeFailed`, after one attempt, and its message names the failing branch (`branch 'hotels': no rooms left on these dates`), not the others. The failed checkpoint holds the state the group started with.
- **Scenario 5, streaming branches.** The same branches added with `.streaming_branch(name, handler)` and run under `run_streaming` write tokens through the `StreamContext` each is handed, concurrently, on the run's one bounded channel. Each token's `node_name` is `GatherInfo/<branch>`, one branch's tokens stay in order, and only the group gets `node_start`/`node_end` chunks: branches aren't nodes.
- **Compile-time check** (step 6). A group with two branches of the same name (or none) is refused by `compile()`, with Rust's message.

## Where it differs from the twins

- **A streaming branch is handed its stream.** A Rust async branch finds it on `ctx.stream()`; a Mojo branch gets no context, so `.streaming_branch(...)` takes a handler of the state and a `StreamContext`. Chunk types are the engine's strings (`node_start`).
- **A branch can't be cancelled.** In the twins, a failure cancels the flights call still in flight (Rust drops its future, .NET's `Task.Delay` throws), and their timelines print `flights call 1: cancelled` at 200 ms. A Mojo branch runs on its own thread, which the group can't stop: flights runs to the end of its call at 300 ms and its answer is dropped. In scenario 2 it runs on beside the retry (flights call 2 starts at 200 ms, before call 1 ends), so the demo checks that the retry started when hotels failed rather than when flights finished. In scenarios 3 and 4 it runs on after the group has failed; the demo waits for it, and scenario 4 checks that the run returned first.
- **Wall-clock time.** Rust runs on tokio's paused clock, so its figures are exact. This demo, like the .NET twin, waits on the real clock: it prints times rounded to 10 ms, which usually gives the output below, though a busy machine runs later (CI's macOS runner has taken 650 ms for scenario 2's 500). So the checks bound a time from below, since a wait never ends early, and from above only by what the claim needs: scenario 1 under the 600 ms sum, scenario 2 by the order of its calls. Completion order is checked only where 200 ms separates two services: weather (100 ms) before flights (300 ms). Hotels (200 ms) is 100 ms from each, close enough for a busy machine to swap them.
- **The services write to files.** Handlers can't capture in Mojo 1.3, so each service appends what happens to it to its own file in `strata-demo-10-fanout/` under the temp dir (`$TMPDIR`, else `/tmp`), each line with its call's number (a call the group gave up on can still be running when the next one starts), and the demo reads the timeline back from them after the run, where the twins share a tracker and print as it happens. A service's fault (hotels' time-out, or its "no rooms") is a file too. The folder is emptied before each scenario and deleted at the end.

## What it does *not* cover

- **Group options**: a concurrency limit, a timeout per branch, letting siblings finish after a failure, keeping partial results, and joins other than "every branch". See [`17-parallel-joins`](../17-parallel-joins).
- **Fan-out over a list decided at runtime**: a group's branch set is fixed when the graph is built (`add_map` runs a child graph per item; see [`18-map-fan-out`](../18-map-fan-out)).
- **Branches are functions, not graph nodes.** They have no edges of their own, no interrupt boundaries, and a branch can't hold a group.
- **No live service.** The services are a `sleep` and a canned answer, so the demo runs offline.

## Run it

```bash
pixi run demo 10
```

Takes about two seconds after it compiles. The demo checks the parts that must hold: the group's time, peak in flight, that weather finished before flights, and the merged log; the retry's call count, start and time; the fallback's call count and state; the failure's message and attempts, that the run returned before flights finished, and the failed checkpoint's state; the streamed tokens' attribution and order, and the lifecycle chunks. If a check fails, it prints `check failed: ...` and exits with code 1.

Output of a real run:

```
=== Scenario 1: all three services healthy ===
    [   0 ms] flights call 1: started
    [   0 ms] hotels call 1: started
    [   0 ms] weather call 1: started
    [ 100 ms] weather call 1: answered
    [ 200 ms] hotels call 1: answered
    [ 300 ms] flights call 1: answered
  Completed in 300 ms (wall clock, to 10 ms).
  Sequentially the three calls would take 600 ms (300 + 200 + 100).
  Peak branches in flight: 3 of 3 -- they really overlapped.
  Completion order:  weather, hotels, flights
  Merged log (declaration order, identical on every run):
    - request: trip to Lisbon
    - flights: LH 401 for $612
    - hotels: Hotel Aurora at $148/night
    - weather: sunny, 24C
  Summary: Lisbon: LH 401, $612 | Hotel Aurora, $148/night | sunny, 24C

=== Scenario 2: hotels times out once -- retry(2) on the group ===
    [   0 ms] flights call 1: started
    [   0 ms] hotels call 1: started
    [   0 ms] weather call 1: started
    [ 100 ms] weather call 1: answered
    [ 200 ms] hotels call 1: transient error: hotels timed out
    [ 200 ms] flights call 2: started
    [ 200 ms] hotels call 2: started
    [ 200 ms] weather call 2: started
    [ 300 ms] flights call 1: answered
    [ 300 ms] weather call 2: answered
    [ 400 ms] hotels call 2: answered
    [ 500 ms] flights call 2: answered
  Completed in 500 ms. Service calls -- flights: 2, hotels: 2, weather: 2.
  The retry started when hotels failed, while flights' first call ran on (a branch can't be cancelled; its answer was dropped), and it re-ran *all three*: 6 calls in total, not the 4 a hotels-only retry would make. Branches must be safe to repeat.
  Summary: Porto: LH 401, $612 | Hotel Aurora, $148/night | sunny, 24C

=== Scenario 3: hotels has no rooms -- retry(3), fallback 'UseCachedPlan' ===
    [   0 ms] flights call 1: started
    [   0 ms] hotels call 1: started
    [   0 ms] weather call 1: started
    [ 100 ms] weather call 1: answered
    [ 200 ms] hotels call 1: fatal error: no rooms left on these dates
    [ 300 ms] flights call 1: answered
  Fell back after 3 service call(s) in total -- a fatal error skips all 3 retries.
  Weather had already answered, and flights ran on to the end of its call. What finished is discarded with the failed group:
    flight: null, hotel: null, forecast: null
  Log: ["request: trip to Madeira"]
  Summary: Madeira: cached plan (live lookup unavailable)

=== Scenario 4: same failure, no fallback -- the error names the branch ===
    [   0 ms] flights call 1: started
    [   0 ms] hotels call 1: started
    [   0 ms] weather call 1: started
    [ 100 ms] weather call 1: answered
    [ 200 ms] hotels call 1: fatal error: no rooms left on these dates
    [ 300 ms] flights call 1: answered
  Failed: group 'GatherInfo' gave up after 1 attempt(s) -- branch 'hotels': no rooms left on these dates
  The run returned at 200 ms, without waiting for flights. Flights ran on to the end of its call: a branch can't be cancelled, and its answer was dropped.
  The failed checkpoint holds the state before the group: forecast is null, the log has 1 line(s). Weather's answer is discarded with the group.

=== Scenario 5: streaming branches under run_streaming ===
    [   0 ms] flights call 1: started
    [   0 ms] hotels call 1: started
    [   0 ms] weather call 1: started
    [ 100 ms] weather call 1: answered
    [ 200 ms] hotels call 1: answered
    [ 300 ms] flights call 1: answered
  Tokens, grouped by the node name they arrived with (each branch's own stay in order):
    GatherInfo/flights asking... | flights: LH 401 for $612
    GatherInfo/hotels  asking... | hotels: Hotel Aurora at $148/night
    GatherInfo/weather asking... | weather: sunny, 24C
  node_start chunks: ParseRequest, GatherInfo, BuildItinerary -- branches are not nodes and get none.
  Summary: Faro: LH 401, $612 | Hotel Aurora, $148/night | sunny, 24C

=== Step 6: a malformed group is rejected at compile(), not at runtime ===
  Rejected: parallel group 'GatherInfo' has more than one branch named 'flights'

=== Done: three services ran at once, merged in a fixed order, a failing branch was handled at the group level, and branches streamed. ===
```

## Files

- `main.mojo`: the whole demo, one file: `TripPlan`, the services and their files, the reducer, the graph and the scenarios
