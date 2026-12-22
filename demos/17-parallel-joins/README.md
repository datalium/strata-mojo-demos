# 17 — parallel-joins

Parallel group controls and join policies (`design/26-Parallel-Group-Controls-And-Joins.md` in [`datalium/strata`](https://github.com/datalium/strata)). Demo [10](../10-parallel-fan-out) runs every branch of a group to the end and merges them all. This one is about the options that change *when a group is done* and *what its reducer sees*, on a shipping desk that asks three carriers (swiftship, parcelpro, budgetpost) to quote for a parcel: a race for the first quote, the first quote that passes a test, two quotes then the cheaper, a failover chain, and a tracking board that keeps whatever answered in time.

The twins are [`strata-demos-rust/demos/17-parallel-joins`](https://github.com/datalium/strata-demos-rust/tree/main/demos/17-parallel-joins) and [`strata-demos-dotnet/demos/17-parallel-joins`](https://github.com/datalium/strata-demos-dotnet/tree/main/demos/17-parallel-joins): the same carriers, quotes and scenarios, and the same joins, messages, statuses and call counts. The twins read who won, and why the others stopped, from the run's events, which the Mojo engine doesn't have yet. Here the outcomes reducer and the carriers themselves say it (see below).

## What it demonstrates

- **`ParallelGroupOptions[S]`** on `add_parallel_group_with(name, branches, reducer, options)` and **`add_parallel_group_with_outcomes(...)`**, whose reducer gets a `BranchOutcomes[S]`: every branch's `BranchOutcome` (`name`, `status` = `succeeded` / `failed` / `timed_out` / `cancelled`, `state`, `error`) in declaration order, plus `join_met`, `deciding` (in the order the branches met the join) and `succeeded()`. The options are a builder: `ParallelGroupOptions[S]().with_join(..).with_max_concurrency(..).with_branch_timeout(..).keep_succeeded()`.
- **`JoinPolicy.first_success()`** (scenario 1): the first quote wins and the group reduces at once. The branches still running lost the race: the reducer sees them `cancelled`. Nothing tells them, though (a branch has no context here): they run on, and the demo checks that they were let go after the run had returned.
- **A failure doesn't end a race that can still be won** (scenario 2): a carrier's 503 is reported as `failed`, and the race goes on. parcelpro answers after it and wins.
- **`with_max_concurrency`** (scenarios 3 and 7): branches beyond the limit start in declaration order as slots free. With `with_max_concurrency(1)` and `first_success`, a group is a **failover chain**: the backup carrier is only asked once the preferred one failed, and a branch that never started is never called and is reported to the reducer as `cancelled`.
- **`JoinPolicy.first_matching(predicate).described("...")`** (scenario 4): the first *matching* result wins, not the first result. budgetpost answers first and `succeeded`, but only `deciding` shows it wasn't the winner. With no match, **`keep_succeeded()`** (`PartialResults.KEEP_SUCCEEDED`) reduces over every answer with `join_met` false (the "first good answer, else the best of all" pattern), and the default `PartialResults.FAIL_GROUP` fails the group with `no branch matched the join (3 succeeded)`, transiently. The description is only exported (the definition's `condition`); the engine never reads it.
- **`JoinPolicy.quorum(n)`** (scenario 5): the plain reducer is handed the deciding states in **declaration order**, though budgetpost answered before parcelpro.
- **Transient or fatal: can a retry still meet the join?** (scenario 6). A group that can't meet its join fails transiently only if `branches - fatal failures >= needed`. Two fatal refusals under `quorum(2)` of 3 make it fatal, so `RecoveryPolicy.retry(2)` never runs (`NodeFailed` after 1 attempt, `error_kind` `fatal` on the `failed` checkpoint). One fatal refusal plus one rate limit makes it transient, and the retry meets the quorum. The message names every failure in declaration order, and the retry re-runs **every** branch, the one that had succeeded included: there is no per-branch retry.
- **`all` + `keep_succeeded` + `with_branch_timeout` + `with_max_concurrency`** (scenario 7): five tracking calls, two at a time, 450 ms each. A hung carrier is `timed_out` (a transient `NodeError`, `branch 'swiftship' timed out after 450 ms`), another fails fatally, and the reducer still gets the three that answered. A queued branch's timeout starts when *it* starts: budgetpost is asked at 300 ms and answers at 600 ms, and isn't timed out. Each slot is taken as soon as the branch in it settles: when it answers, fails or times out.
- **What `compile()` refuses** (step 8): `JoinPolicy.quorum(4)` on three branches is `STRATA_ERR_INVALID_QUORUM` (here from `validate(graph.to_definition())`, which is what `compile()` checks, so the error comes back as a value), and `with_max_concurrency(0)` is refused with Rust's message.

## Where it differs from the twins

- **No run events.** The Mojo engine has no observer and no run events yet, so there is no `BranchStarted`, `BranchCompleted` (with its `LostRace` or `TimedOut` reason), `JoinDecided` or `RetryScheduled` to read. What the twins print as the run's events is told instead by:
  - **the outcomes reducer**, which writes down what it was handed: each branch's status (and error) in declaration order, `join_met`, and `deciding`, in the order the branches met the join. A reducer can't capture, so it writes them into the state, where the twins' closure keeps them beside it.
  - **the carriers' own files**: when each was asked, and when it answered, failed or was let go. These replace the twins' event order in scenarios 1 to 5, the "carriers asked" of scenario 3, and the start times of scenario 7. Scenario 7 prints when each carrier was asked, where the twins replay the peak in flight from the events: a timed-out branch runs on in its thread, so the group's view of what is in flight can't be read from the carriers alone.
  - **a streaming run** in scenario 6b: before each retry the engine sends its reader a `retry` chunk with the failed attempt's message, which stands in for `RetryScheduled`.
- **A loser isn't told.** A Mojo branch has no context, so no cancellation token: a branch the group gives up on runs on in its thread, and its answer is dropped. The twins' "never" carriers wait for their token; here they wait until the demo lets them go, after the run, and scenario 1 checks that this was after the run had returned (where the twins check that the token fired).
- **The carriers are files.** Handlers can't capture in Mojo 1.3, so each carrier is a branch function that reads its script for the scenario (when to answer, and what) from a file, and writes what happens to it to a file of its own, all in `strata-demo-17-joins/` under the temp dir (`$TMPDIR`, else `/tmp`). A branch gets no name either, so there is one function per carrier. The folder is emptied for each scenario and deleted at the end.
- **The real clock.** Rust runs on tokio's paused clock and .NET on a fake one, so their figures are exact. Here a carrier that answers after a sibling waits for the sibling's file to say it settled, then 20 ms more, and scenario 7 runs at a hundredth of the twins' times (450 ms for 45 s, 300 ms for 30 s), with times printed to the nearest 10 ms. That usually prints the output below, but a figure can come out 10 ms later, and much more on a busy machine (CI's macOS runner has asked northline at 520 ms). So scenario 7's checks don't compare times: they compare the carriers' own events (budgetpost is asked once parcelpro answered and before swiftship's slot frees, and so on), and that budgetpost ran its 300 ms.
- **How it prints.** Statuses are the engine's strings (`timed_out`, `cancelled`), where Rust prints its enum (`TimedOut`, `Cancelled`), and names are the Mojo engine's (`PartialResults.FAIL_GROUP`, `RecoveryPolicy.retry`). A quote is a struct whose empty `carrier` means none, where the twins have an `Option`.

## What it does *not* cover

- **The plain fan-out** (every branch, merged in declaration order, group-level retry and fallback): demo [10](../10-parallel-fan-out).
- **`with_cancel_siblings_on_failure(False)`** (under `FAIL_GROUP`, let every branch finish before the group fails, naming every failure), and the group's own `set_timeout(...)`, which covers the whole group and discards every result.
- **A map**, a fan-out over a list read from the state at run time: see [`18-map-fan-out`](../18-map-fan-out).
- **The exported `join` object** (`schema_version` `1.2.0`) and `strata graph validate`: see [`14-graph-ci-gate`](../14-graph-ci-gate) for the CI gate.
- **Streaming branches** (`streaming_branch(...)`).
- **No live carrier.** The carriers are canned answers, so the demo runs offline with no keys.

## Run it

```bash
pixi run demo 17
```

Takes about a second after it compiles. The demo checks each claim it prints (statuses, `deciding`, `join_met`, the chosen quote, messages, error kinds, call counts, who answered before whom, and scenario 7's times) and exits with code 1 if one fails.

Output of a real run:

```
=== Scenario 1: first_success -- three carriers race, the first quote wins ===
  Reducer saw (declaration order): swiftship cancelled, parcelpro succeeded, budgetpost cancelled; join_met: true, deciding [parcelpro]
  Chosen: parcelpro EUR 14.20, 3 day(s) (parcelpro decided the join)
  swiftship and budgetpost were still waiting when the run returned: nothing tells a branch it lost, so they ran on until the demo let them go, and their answers were dropped.

=== Scenario 2: swiftship errors first -- the race goes on ===
  Reducer saw (declaration order): swiftship failed (503 from the rating API), parcelpro succeeded, budgetpost cancelled; join_met: true, deciding [parcelpro]
  Chosen: parcelpro EUR 14.20, 3 day(s)
  parcelpro answered after swiftship had failed, and still won the race.

=== Scenario 3: max_concurrency(1) + first_success -- ask in order of preference, stop at the first answer ===
  Reducer saw (declaration order): swiftship failed (503 from the rating API), parcelpro succeeded, budgetpost cancelled; join_met: true, deciding [parcelpro]
  Carriers asked: swiftship, parcelpro -- parcelpro only once swiftship had failed. budgetpost was never called.

=== Scenario 4a: first_matching("delivered within 2 days") -- the first quote isn't good enough ===
  Reducer saw (declaration order): swiftship succeeded, parcelpro cancelled, budgetpost succeeded; join_met: true, deciding [swiftship]
  Chosen: swiftship EUR 24.50, 1 day(s). budgetpost answered first and succeeded, but only `deciding` says it didn't win.

=== Scenario 4b: no quote matches -- keep_succeeded reduces over every answer ===
  Reducer saw (declaration order): swiftship succeeded, parcelpro succeeded, budgetpost succeeded; join_met: false, deciding []
  Chosen: swiftship EUR 19.80, 3 day(s) (no quote met the join: the fastest that answered)

=== Scenario 4c: the same miss under the default PartialResults.FAIL_GROUP ===
  Failed: no branch matched the join (3 succeeded) -- transient (a retry asks again, and quotes change)

=== Scenario 5: quorum(2) -- wait for two quotes, take the cheaper ===
  budgetpost answered first, then parcelpro; swiftship never did.
  The plain reducer was handed: [parcelpro, budgetpost] -- declaration order, not completion order.
  Chosen: budgetpost EUR 6.90, 5 day(s)

=== Scenario 6a: quorum(2), two carriers refuse for good -- RecoveryPolicy.retry(2) can't help ===
  Failed after 1 attempt(s), fatal:
    quorum of 2 not reached: 1 of 3 branches succeeded; branch 'swiftship': parcels over 2 kg not accepted; branch 'budgetpost': no service to postcode 10115
  3 branches - 2 fatal failures = 1, fewer than the 2 needed, so no retry was made.

=== Scenario 6b: one refuses for good, one is rate limited once -- RecoveryPolicy.retry(2) meets the quorum ===
  Attempt 1 failed transiently (3 branches - 1 fatal = 2, enough for the quorum):
    quorum of 2 not reached: 1 of 3 branches succeeded; branch 'swiftship': parcels over 2 kg not accepted; branch 'budgetpost': rate limited
  Attempt 2 met the quorum, deciding [parcelpro, budgetpost].
  Calls -- swiftship: 2, parcelpro: 2, budgetpost: 2. The retry re-ran parcelpro too: there is no per-branch retry.

=== Scenario 7: tracking five parcels -- 2 at a time, 450 ms each, keep what answered ===
  Asked at: swiftship 0 ms, parcelpro 0 ms, budgetpost 300 ms, northline 450 ms, coastal 450 ms.
  Two at a time: budgetpost took parcelpro's slot when it answered, northline swiftship's when it timed out, and coastal northline's when it failed.
  Tracked (order 4471):
    - parcelpro: out for delivery
    - budgetpost: in transit, Leipzig hub
    - coastal: delivered
  Gaps:
    - swiftship: timed_out -- branch 'swiftship' timed out after 450 ms
    - northline: failed -- unknown tracking number NL-77Q
  join_met: false (an all join with failures).
  budgetpost was asked at 300 ms and answered at 600 ms: its 450 ms timeout starts when it starts, so it wasn't charged for the wait.

=== Step 8: a quorum the group can't reach is refused at compile() ===
  STRATA_ERR_INVALID_QUORUM at 'Quote': Parallel group 'Quote' has a quorum of 4, which isn't between 1 and its 3 branches.
  with_max_concurrency(0) is refused by compile() too: parallel group 'Quote' has a max_concurrency of 0; it must be at least 1

=== Done: every join decided as it should, and each reducer saw who won and how the rest ended. ===
```

## Files

- `main.mojo`: the whole demo, one file: the states, the carriers and their files, the reducers, the graphs and the scenarios
