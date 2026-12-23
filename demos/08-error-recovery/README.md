# 08 — error-recovery

Error recovery (`design/04-Error-Recovery.md` and `design/25-Retry-Backoff.md` in [`datalium/strata`](https://github.com/datalium/strata)): an order pipeline, `ValidateOrder` -> `ChargePayment` -> `SendConfirmation`, whose `ChargePayment` node talks to a flaky simulated payment gateway. The node is **fallible**: its handler raises a `NodeError`, and a `RecoveryPolicy` tells the engine what to do then. It can wait and retry a transient failure, go on at a fallback node once retries run out, or save a `failed` checkpoint when there is nowhere to fall back to. A `failed` checkpoint is not the end: once the cause is fixed, the thread is resumed and goes back into the node that failed.

Every attempt of `ChargePayment` first **reserves a receipt number** on the state it is building and only then calls the gateway. That reservation is the partial work the demo watches: a failed attempt must not leak it into the committed state, the fallback node, or the saved checkpoint.

The twins are [`strata-demos-rust/demos/08-error-recovery`](https://github.com/datalium/strata-demos-rust/tree/main/demos/08-error-recovery) and [`strata-demos-dotnet/demos/08-error-recovery`](https://github.com/datalium/strata-demos-dotnet/tree/main/demos/08-error-recovery): same story, same scenarios, same checks.

## What it demonstrates

- `add_fallible_node(name, handler)`, with a `def(var S) raises NodeError -> S` handler. Each attempt gets its own copy of the committed state, so a failed attempt can't change what the engine keeps. Rollback is built in: the engine has nothing to undo.
- `NodeError.transient(...)` vs `NodeError.fatal(...)`: a timeout or a 503 is worth retrying; a declined card isn't.
- **Backoff.** `RecoveryPolicy.retry(3).with_backoff(200, 2000, BackoffJitter.none())` waits `initial × 2^(n−1)` ms, capped at `max`, before the n-th retry. Scenario 1's two timeouts wait 200 ms, then 400 ms. The default jitter is `BackoffJitter.full()` (a random wait in `[0, d]`); the demo turns it off so the numbers are stable.
- **A retry hint.** `NodeError.transient_after("gateway unavailable (503)", 30_000)` carries a `Retry-After`, in milliseconds. With a backoff set, the hint replaces the computed delay, capped at `max` and not jittered: scenario 2 waits 2 s, twice.
- **The fallback knows why.** Once retries run out, the engine goes on at `QueueForManualReview`, which runs on the state from *before* `ChargePayment` (`receipt_id` is null, `SendConfirmation` never ran). It is a node added with a `def(var S, NodeContext) raises -> S` handler, and its `ctx.last_failure()` is a `NodeFailure` with the failed node, the error (kind, message, `retry_after_ms()`) and the attempts, which it writes into `review_note`. Only a fallback's context carries it.
- **A fatal error skips retries and waits.** Scenario 3 makes one gateway call and no retry, saves a `failed` checkpoint and returns a failed `GraphExecutionResult` whose error is `NodeFailed`, after one attempt, with the gateway's message.
- **A durable `failed` checkpoint.** `SqliteCheckpointStore` writes it to a real file, and a second, independent store instance reads it back. It holds the last committed state (after `ValidateOrder`), the failed node as both `suspended_node` and `next_node`, and `error` / `error_kind` / `attempts` in `metadata`. It is the shape Rust and .NET write too (`schema/fixtures/checkpoint-lifecycle/failed.json` in `datalium/strata`).
- **Resuming a `failed` checkpoint.** The customer updates their card, and `resume("order-1003", HumanSignal.approve("support@shop.example").with_override("card_token", ...), store)` goes back into `ChargePayment` with the committed state plus the new card. `ValidateOrder` doesn't run again; `SendConfirmation` does. A checkpoint is resumed once: a second resume is refused with `ExecutionAborted` and `... already resumed`.
- **Compile-time checks.** `QueueForManualReview` has no ordinary edge into it, yet `compile()` doesn't flag it as an orphan (STRATA-SPEC-004): the fallback route counts as a guarded edge. A policy naming a fallback that doesn't exist (a typo, in step 6) is refused by `compile()`, with Rust's message.

## Where it differs from the twins

- **The real clock.** The Rust twin runs on tokio's paused clock and reads the waits from the engine's `RetryScheduled` run events; the .NET twin uses a `FakeTimeProvider`. The Mojo engine has no run events and sleeps on the real clock, so this demo takes about five seconds, and the waits it prints are measured between the gateway's calls, rounded down to 100 ms (a call itself takes well under that). Scenario 1 checks that the run took at least the 600 ms of waits, where the Rust twin checks that its paused clock moved exactly that. A busy machine makes a wait longer (CI's macOS runner has measured 300 ms for 200), so each wait is checked from below, and from above only enough to tell its backoff apart: in scenario 1, 200 to 400 ms, then 400 to 800 ms; in scenario 2, 2 to 4 s each time.
- **The gateway is a set of files.** Handlers can't capture in Mojo 1.3, so the gateway's outage and its calls (one line each, with when it started), and the count of `ValidateOrder`'s runs, are files in `strata-demo-08-recovery/` under the temp dir (`$TMPDIR`, else `/tmp`), where the twins keep them in memory. The checkpoint file is there too, not in the demo's folder. The folder is deleted at the start and the end of a run.
- **The handler takes the state by value.** Rust's fallible handler borrows the committed state and returns a new one; a Mojo handler gets its own copy (`var s`), made by the engine for each attempt. Either way a failed attempt's changes are dropped.
- **Printing.** States are printed as the JSON the engine writes for them (`state_to_json`), in declaration order, where Rust prints them with `Debug`. The checkpoint's status is its wire value (`failed`), and an optional value is printed as itself (`ChargePayment`), not `Some("ChargePayment")`. The frozen state is the JSON as stored, in declaration order; Rust's comes back in alphabetical order.
- Scenario 3 says how many retries were made (from the gateway's calls), where Rust counts the retries the engine scheduled.

## What it does *not* cover

- **Node timeouts** (a slow attempt becoming a transient failure) and cancelling a run: see [`15-async-and-cancellation`](../15-async-and-cancellation). Cancelling a run while it waits out a backoff isn't shown.
- **A crash mid-run.** A wait between retries lives in memory; if the process dies during it, the wait is lost with the rest of the run.
- **Retries of a whole group or child graph**: a parallel group's policy runs every branch again ([`10-parallel-fan-out`](../10-parallel-fan-out)'s scenario 2), a subgraph node's runs the whole child again ([`13-subgraph-composition`](../13-subgraph-composition)'s scenario 4), and a map's runs every item again ([`18-map-fan-out`](../18-map-fan-out)'s scenario 3).
- **A handler that raises an ordinary `Error`** (a node added with `add_node`) fails at once, as a fatal failure, and is never retried. Report expected failures with a `NodeError`.
- **`last_failure()` is not saved.** If the fallback itself fails and is resumed, it runs again without `last_failure()`.
- **No live service.** The payment gateway is a deterministic stand-in, so the demo runs offline.

## Run it

```bash
pixi run demo 08
```

Takes about five seconds after it compiles, most of it the two 2-second waits of scenario 2. The demo checks every claim it prints: the gateway's calls, the waits, the committed receipt, the fallback's note, the single attempt of a fatal error, the failed checkpoint and its metadata, what the resume ran, the refused second resume and the compile error. If a check fails, it prints `check failed: ...` and exits with code 1.

Output of a real run:

```
=== Scenario 1: transient blip -- retry(3), backoff 200 ms doubling to 2 s, fallback 'QueueForManualReview' ===
    [gateway] call 1 for ord-1001 ($129.99, tok_visa_4242): transient error: gateway timed out
    [gateway] call 2 for ord-1001 ($129.99, tok_visa_4242): transient error: gateway timed out
    [gateway] call 3 for ord-1001 ($129.99, tok_visa_4242): approved
  Completed after 3 gateway call(s). Waits before each retry: 200 ms, 400 ms
  The run took at least those 600 ms: the engine slept on the real clock between attempts.
  State: {"order_id":"ord-1001","amount":129.99,"card_token":"tok_visa_4242","payment_status":"charged","receipt_id":"RCPT-ord-1001-3","confirmed":true,"review_note":null}
  Only the successful attempt's reservation was committed: RCPT-ord-1001-3
  Checkpoint for 'order-1001': none (a recovered failure leaves nothing behind)

=== Scenario 2: rate limited (Retry-After: 30s) -- retry(2), same backoff, fallback 'QueueForManualReview' ===
    [gateway] call 1 for ord-1002 ($54.00, tok_visa_4242): transient error: gateway unavailable (503)
    [gateway] call 2 for ord-1002 ($54.00, tok_visa_4242): transient error: gateway unavailable (503)
    [gateway] call 3 for ord-1002 ($54.00, tok_visa_4242): transient error: gateway unavailable (503)
  Retries exhausted after 3 gateway call(s). Waits: 2000 ms, 2000 ms
  The 30 s hint replaced the computed delay, capped at the policy's 2 s max.
  State: {"order_id":"ord-1002","amount":54.0,"card_token":"tok_visa_4242","payment_status":"manual_review","receipt_id":null,"confirmed":false,"review_note":"ChargePayment failed (Transient) after 3 attempt(s): gateway unavailable (503); gateway asked to wait 30s"}
  receipt_id is null and 'SendConfirmation' never ran (confirmed: false): the fallback ran on the state from before ChargePayment.

=== Scenario 3: card declined -- retry(3), same backoff, no fallback ===
    [gateway] call 1 for ord-1003 ($899.00, tok_expired_0119): fatal error: card declined: expired
  Failed: node 'ChargePayment' gave up after 1 attempt(s) -- 'card declined: expired'. Retries made: 0.
  A fatal error is never retried, so it never waits either.

=== Step 4: reading the failed checkpoint back (store instance #2) ===
  status:         failed
  failed node:    ChargePayment
  resume from:    ChargePayment
  frozen state:   {"order_id":"ord-1003","amount":899.0,"card_token":"tok_expired_0119","payment_status":"validated","receipt_id":null,"confirmed":false,"review_note":null}
  metadata.attempts: 1
  metadata.error: card declined: expired
  metadata.error_kind: fatal
  The frozen state is the last committed state (after ValidateOrder). receipt_id is null: the declined attempt's reservation never reached it.

=== Step 5: the customer updates their card; the failed checkpoint is resumed (store instance #2) ===
    [gateway] call 1 for ord-1003 ($899.00, tok_visa_4242): approved
  State: {"order_id":"ord-1003","amount":899.0,"card_token":"tok_visa_4242","payment_status":"charged","receipt_id":"RCPT-ord-1003-1","confirmed":true,"review_note":null}
  ChargePayment ran again (1 gateway call), ValidateOrder did not (0 runs), and SendConfirmation completed the order.
  Resuming the same checkpoint again is refused: checkpoint for thread 'order-1003' was already resumed

=== Step 6: a recovery policy is checked at compile(), not at runtime ===
  Rejected: recovery policy for 'ChargePayment' falls back to 'QueueForManualReveiw', which does not exist

=== Done: retries backed off, a rate limit's hint set the wait, the fallback knew why, and a fatal failure was resumed once its cause was fixed. ===
```

Step 5 uses a new gateway (its call count starts at 1) and a new graph, as a separate process would.

## Files

- `main.mojo`: the whole demo, one file: `OrderState`, the gateway and its files, the nodes, the graph and the scenarios
