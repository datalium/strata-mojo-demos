# 15 — async-and-cancellation

Node context, timeouts and cancellation (`design/17-Async-Execution.md` in [`datalium/strata`](https://github.com/datalium/strata)): a vendor-payment run (`LoadInvoice` -> `Screen` -> `ScoreFraud` -> `PostToLedger` -> `PayVendor`). Handlers that take a `NodeContext` learn about the run through it, and get the attempt's cancellation token there (`ctx.cancellation()`). The demo shows what the context tells a handler, how a per-node timeout becomes a retry, that the engine doesn't wait for a handler it has given up on, and that a cancelled run is a resumable outcome, not an error.

```
LoadInvoice -> Screen (parallel: Sanctions, Duplicates) -> ScoreFraud -> PostToLedger -> PayVendor
```

The twins are [`strata-demos-rust/demos/15-async-and-cancellation`](https://github.com/datalium/strata-demos-rust/tree/main/demos/15-async-and-cancellation) and [`strata-demos-dotnet/demos/15-async-and-cancellation`](https://github.com/datalium/strata-demos-dotnet/tree/main/demos/15-async-and-cancellation): the same invoices, scenarios 1 to 5 and their checks, apart from what the Mojo engine doesn't have (see below). Rust's sixth scenario, inline sync nodes, is Rust only, and the .NET twin leaves it out too.

## What it demonstrates

- **Handlers that take a `NodeContext`** (scenario 1). `add_node` and `add_fallible_node` each take a handler of the state alone, or of the state and a context: `LoadInvoice`, `ScoreFraud` and `PayVendor` take one. The context carries the thread id, the node's own name (`node()`) and its qualified path (`node_path()`), the attempt, the run id and the run metadata. `PostToLedger`'s handler (`def(var Invoice) raises NodeError -> Invoice`) takes none, so it gets no token.
- **Run-level inputs in `RunOptions`**, passed to `run_with` / `resume_with`: `with_metadata` (`tenant`), `with_run_id`, `with_cancellation` and `with_deadline`.
- **`set_timeout(node, ms)`** (scenario 2). The fraud API hangs on attempt 1. When its 200 ms timeout elapses, the engine stops waiting, cancels the attempt's token, and the attempt fails as **transient**. `RecoveryPolicy.retry(1)` runs attempt 2 with a fresh timeout, and it succeeds. Without the retry, the run fails (`NodeFailed`, `node 'ScoreFraud' timed out after 200 ms`) with a `failed` checkpoint whose `error_kind` is `transient`. The hung handler watches its token, sees it cancelled and stops, and the demo checks that it did.
- **The engine never waits for a handler it gave up on** (scenario 3). An attempt that a timeout can stop runs on a thread of its own. `PostToLedger`'s first call blocks on a gate the demo holds shut. The timeout fires, the retry posts, and the run **completes while call 1 is still blocked** on its thread. Then the demo opens the gate. The abandoned call's return value is discarded, but its side effect still happens: the invoice is posted twice. A thread can't be stopped, so a handler the engine gave up on runs on. A handler whose side effects must not overlap a retry should take its context and honour its token.
- **Cancellation by token** (scenario 4). An operator cancels during the bank call. `run_with` *returns* cancelled (node `PayVendor`, reason `requested`, `stopped_at [PayVendor]`), not a failure. The bank call's token is cancelled, and it stops. `PayVendor`'s `retry(2)` never runs, because a cancellation is not a failure. The `cancelled` checkpoint (schema `1.2.0`) holds the state `PayVendor` started with, plus `cancel_reason = requested` next to the run's `tenant`.
- **Resuming a cancelled thread**. `resume_with` re-enters `PayVendor` only, at attempt 1. The invoice isn't loaded, screened or posted again. The resume passes no metadata, and the handler still sees `tenant = acme-eu`, because a resume carries the stored run metadata forward. A second resume of the same checkpoint is refused (`ExecutionAborted`, `checkpoint for thread 'inv-1004' was already resumed`).
- **Cancellation by deadline** (scenario 5). `RunOptions.with_deadline` passes during the bank call: cancelled with reason `deadline` and `cancel_reason = deadline`. A resume with a fresh deadline completes the run.

## Where it differs from the twins

- **No async, and a real clock.** The Mojo engine has no async: a run blocks the thread that calls it. An attempt that a timeout, a token or a deadline can stop runs on a thread of its own, which the engine stops waiting for when one of them fires, so the Rust twin's split between async handlers (stopped by dropping their future) and sync ones (abandoned on tokio's blocking pool) becomes one rule: every handler the engine gives up on is abandoned, and only one that watches its token stops. The stand-ins that hang watch theirs. There is no paused clock either: timeouts and the deadline run on the wall clock, so they are a tenth of the twins' (200 ms, 500 ms, a 3 s deadline), and the demo takes a few seconds.
- **The operator is a thread.** Since a run blocks the thread that starts it, scenario 4's operator is a thread the demo starts (`pthread_create`, as the engine's own tests do), which cancels the run's token once the bank call is under way.
- **No services and no branch context.** `RunOptions` has no `with_service` yet, so `LoadInvoice` takes its FX rate from a table in the code. A parallel group's branches get no context in this engine, so scenario 1's table has no `Screen/Sanctions` and `Screen/Duplicates` rows, and the demo can't show a branch's qualified path. Demos [13](../13-subgraph-composition) and [18](../18-map-fan-out) show qualified paths inside a subgraph and a map.
- **The stand-ins keep their records in files.** Handlers can't capture in Mojo 1.3, and abandoned attempts run on threads, so every context a handler saw, every call and every ledger entry is a file of its own in `strata-demo-15-cancel/` under the temp dir (`$TMPDIR`, else `/tmp`). Making, listing and removing files is safe across threads. The folder is emptied before each scenario and deleted at the end.
- **No inline nodes.** Rust's scenario 6 (`add_inline_node`) is Rust only.
- **Names.** Statuses and reasons are the engine's strings (`cancelled`, `requested`), where Rust prints its enums (`Cancelled`, `Requested`).

## What it does *not* cover

- **Retry backoff and `NodeError.transient_after`**: [`08-error-recovery`](../08-error-recovery). The retries here are immediate.
- **Cancellation inside a subgraph or a parallel group.** A cancelled child nests its `cancelled` checkpoint in the parent's, and a subgraph node's timeout fails it transiently with the child's checkpoint nested.
- **Streaming.** A cancelled stream ends with no `node_end` for the stopped node.
- **A real service.** The fraud API, ledger SDK and bank are deterministic stand-ins. Nothing goes over a network.

## Run it

```bash
pixi run demo 15
```

It takes a few seconds after it compiles, most of it the 3 s deadline of scenario 5. Every claim it prints is checked: if one stops holding, the demo prints `check failed: ...` and exits with code 1. Anything it waits for gives up after 10 s, so a broken engine fails the demo instead of hanging it.

Output of a real run (identical on every run):

```
=== Scenario 1: a healthy payment run -- handlers and their NodeContext ===
  RunOptions: with_metadata(tenant = acme-eu), with_run_id(payrun-2026-10-24)
  What each handler that takes a context was told:
    node path            node         attempt  thread    run id             tenant
    LoadInvoice          LoadInvoice  1        inv-1001  payrun-2026-10-24  acme-eu
    ScoreFraud           ScoreFraud   1        inv-1001  payrun-2026-10-24  acme-eu
    PayVendor            PayVendor    1        inv-1001  payrun-2026-10-24  acme-eu
  Screen's branches (Sanctions, Duplicates) get no context in this engine, and PostToLedger's handler
  (def(var Invoice) raises NodeError -> Invoice) takes none: no context and no token.
  Completed: Globex GmbH: USD 1250.00 = EUR 1150.00, fraud score 12, ledger LED-1001, payment PAY-7001

=== Scenario 2: the fraud API hangs -- set_timeout(200 ms) + retry(1) ===
  Attempt 1 hung until its 200 ms timeout: its token was cancelled, the handler saw that and stopped, and the attempt failed as transient.
  ScoreFraud attempts seen in NodeContext.attempt(): [1, 2] -- each retry gets a fresh timeout.
  Completed: Initech: EUR 480.00, fraud score 12, ledger LED-1001, payment PAY-7001
  The same hang with no retry:
    NodeFailed: 'ScoreFraud' after 1 attempt(s): node 'ScoreFraud' timed out after 200 ms
    Checkpoint: failed, error_kind = transient

=== Scenario 3: the legacy ledger SDK blocks -- a handler is abandoned, set_timeout(500 ms) + retry(1) ===
  The run completed while ledger call 1 was still blocked: true
  Ledger calls: 2; entries when the run ended: ["LED-1002 inv-1003"]
  Completed: Umbrella Ltd: EUR 99.90, fraud score 12, ledger LED-1002, payment PAY-7001
  Now the SDK's first call returns. Its result is discarded, but its side effect is not:
    ledger entries: ["LED-1002 inv-1003", "LED-1001 inv-1003"] -- one invoice, posted twice.
  A handler whose side effects must not overlap a retry should take its context and honour its token.

=== Scenario 4: an operator cancels during the bank call -- cancelled, then resumed ===
  Cancelled at 'PayVendor', reason requested, stopped at [PayVendor] (run_with returned it; it isn't a failure).
  The bank call's token was cancelled, and it saw that and stopped. Bank calls: 1 -- PayVendor's retry(2) never ran: a cancellation isn't a failure.
  Checkpoint: cancelled, schema 1.2.0, next node PayVendor, metadata { cancel_reason = requested, tenant = acme-eu }
    frozen state: ledger_ref = LED-1001, payment_ref = null (the state PayVendor started with)
  Resumed: only ["PayVendor attempt 1, tenant acme-eu"] ran.
  Invoice loads: 1, ledger calls: 1, bank calls: 2.
  Completed: Hooli: USD 3200.00 = EUR 2944.00, fraud score 12, ledger LED-1001, payment PAY-7002
  A second resume of the same checkpoint: checkpoint for thread 'inv-1004' was already resumed

=== Scenario 5: the run's deadline passes during the bank call -- RunOptions.with_deadline ===
  Cancelled at 'PayVendor', reason deadline; checkpoint cancelled, cancel_reason = deadline
  Resumed with a fresh deadline: Stark Industries: USD 7400.00 = EUR 6808.00, fraud score 12, ledger LED-1001, payment PAY-7002

=== Done: handlers saw their context, timeouts became retries, a blocked handler was abandoned, and cancelled runs resumed where they stopped. ===
```

## Files

- `main.mojo`: the whole demo, one file: the state and the graph (`build`), the handlers, the stand-in services and their files, the operator's thread, and the five scenarios. Money is integer cents, so the FX conversions are exact
