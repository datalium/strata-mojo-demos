# 05 — hitl-interruption

Human-in-the-loop interruption (STRATA-SPEC-002) with typed human signals (`design/21-Typed-Human-Signals.md` in [`datalium/strata`](https://github.com/datalium/strata)). A `PrepareWireTransfer` node drafts an outbound wire transfer, the graph freezes at an interrupt boundary before anything irreversible happens, and the human's answer decides what runs next: `ExecuteWireTransfer` on an approval, `CancelWireTransfer` on a rejection. The checkpoints go to a real SQLite file. The store instance that froze the runs is dropped, and a new, independent one at the same file answers them, standing in for the process after a restart.

The twins are [`strata-demos-rust/demos/05-hitl-interruption`](https://github.com/datalium/strata-demos-rust/tree/main/demos/05-hitl-interruption) and [`strata-demos-dotnet/demos/05-hitl-interruption`](https://github.com/datalium/strata-demos-dotnet/tree/main/demos/05-hitl-interruption): same story, same two transfers, same checks.

## What it demonstrates

- **Freeze/Flush/Evict.** `run(...)` runs `PrepareWireTransfer`, saves the frozen state through `SqliteCheckpointStore` (opened on a file with `SqliteCheckpointStore.open(path)`, not `open_in_memory()`) and returns an interrupted `GraphExecutionResult`. Nothing keeps running while the transfer waits.
- **The checkpoint survives a restart.** Store instance #1 is dropped (its connection closes) when the function that froze both transfers returns, before store instance #2 is opened. The only thing they share is the SQLite file, so every later step proves the checkpoints reached disk.
- **Finding what is waiting after the restart.** Store #2 lists threads with `list_threads(ThreadQuery().with_states([THREAD_INTERRUPTED]))`, the engine's port of Rust's `CheckpointQuery`. Both transfers show up, waiting at `PrepareWireTransfer`.
- **Typed overrides.** `HumanSignal.approve("jdoe@acme.io").with_override("amount", 4150.25)` writes a JSON number into the frozen state, so it fits the `Float64` field. A string, `.with_override("amount", String("4150.25"))`, is written as a JSON string. Step 3 shows what that does to a number: the resume is refused with `ExecutionAborted` before the checkpoint is stamped (`resumed_at` stays empty), nothing runs, and the thread can still be answered.
- **The recorded decision.** The resume that answers the boundary records the signal as a `HumanDecision` (boundary, approved or not, reviewer, every override typed, `decided_at`). `ExecuteWireTransfer` is a node with a `def(var S, NodeContext) raises -> S` handler that reads it from `ctx.decision()` and takes `approved_by` from `decision.reviewer`, so the reviewer doesn't have to type their own name into the state. It raises if there is no decision, so a transfer can't run unanswered.
- **The reject route.** `add_interrupt_boundary_with_reject("PrepareWireTransfer", "CancelWireTransfer")`. `HumanSignal.reject("mlee@acme.io")` continues at `CancelWireTransfer` instead of the next node fixed at freeze time, so `ExecuteWireTransfer` never sees a rejected transfer. The rejection is recorded as a decision too, and its override (a `note`) still applies.
- **Each answer is used once.** After both resumes, nothing is listed as waiting: an answered thread's latest checkpoint is stamped, so its state is `resumed`, not `interrupted`.

## Where it differs from the twins

- **The bank and the decisions seen are files.** Handlers can't capture in Mojo 1.3, so the twins' in-memory `Bank` and `Decisions` lists are a `bank.txt` (one line per transfer sent) and a `decisions.jsonl` (each decision a node saw, written with `decision_to_json` and read back with `decision_from_json`). Each node appends to them, and `main` reads them back for its checks.
- **Where the files go.** The checkpoint file and those two are in `strata-demo-05-hitl/` under the temp dir (`$TMPDIR`, else `/tmp`), not in the demo's folder: a handler can't be handed the demo's path. The folder is deleted at the start and at the end of each run.
- **The refusal's text.** Step 3's refusal is the engine's own: `amount: expected a number, found a string`, where Rust's is serde's (`invalid type: string "4150.25", expected f64`). The check is the same: `ExecutionAborted`, the checkpoint not stamped, nothing sent.
- **How it prints.** States are printed as their JSON (`state_to_json`), where the twins print `Debug` or `ToString`, and a thread's state as stored (`interrupted`), where Rust prints its enum (`Interrupted`). The field is `Float64`, where Rust's is `f64` and .NET's `decimal`.

## What it does *not* cover

- **No separate OS processes.** The restart is simulated by dropping one store and opening another at the same file. That is the part that matters (no shared in-memory state). For a real two-process hand-off, between Mojo, Rust and .NET, see [`09-cross-language-interop`](../09-cross-language-interop).
- **A boundary with a timeout, or inside a subgraph** (the twins' demos 19 and 13): the Mojo engine has no boundary timeouts yet. A boundary inside a subgraph, which freezes the whole run and is answered at the child's level, is [`13-subgraph-composition`](../13-subgraph-composition)'s scenario 6.
- **The decision on a later checkpoint.** Every checkpoint a level writes after an approval carries the decision, so a transfer that fails after approval and is resumed later still knows who approved it. Here nothing fails after the boundary, so no such checkpoint is written.
- **Who may approve.** Strata records the reviewer's identity and doesn't judge it; authorization is the caller's job.
- **No staleness check on resume** (for example, re-checking hours later that the transfer is still valid). Put that in the node after the boundary.
- **No real bank.** The bank is a text file, so the demo can count what was sent and runs offline.

## Run it

```bash
pixi run demo 05
```

The demo checks every claim it prints and exits with code 1 if one fails.

Output of a real run (the SQLite path depends on `$TMPDIR`):

```
=== Step 1: two transfers run to the interrupt boundary (store instance #1) ===
  wire-acme-corp: suspended at PrepareWireTransfer, next ExecuteWireTransfer
    frozen: {"beneficiary":"Acme Corp","amount":4200.5,"currency":"USD","invoice_generated":true,"status":"awaiting approval","approved_by":null,"note":null}
  wire-globex: suspended at PrepareWireTransfer, next ExecuteWireTransfer
    frozen: {"beneficiary":"Globex Ltd","amount":9800.0,"currency":"USD","invoice_generated":true,"status":"awaiting approval","approved_by":null,"note":null}
  Store instance #1 dropped. The checkpoints now exist only in the SQLite file.

=== Step 2: after the restart, store instance #2 lists the transfers waiting for a human ===
  SQLite file: /tmp/strata-demo-05-hitl/hitl-checkpoint.sqlite
  wire-acme-corp: interrupted, waiting at PrepareWireTransfer
  wire-globex: interrupted, waiting at PrepareWireTransfer

=== Step 3: a string override for a Float64 field is refused before the checkpoint is touched ===
  Refused: failed to rehydrate state for thread 'wire-acme-corp': amount: expected a number, found a string
  Not stamped, nothing ran: 'wire-acme-corp' can still be answered.

=== Step 4: jdoe approves wire-acme-corp, correcting the amount to the invoice total ===
  completed: {"beneficiary":"Acme Corp","amount":4150.25,"currency":"USD","invoice_generated":true,"status":"sent (ref 0001)","approved_by":"jdoe@acme.io","note":null}
  ExecuteWireTransfer saw: approved by jdoe@acme.io at PrepareWireTransfer, overrides amount=4150.25
  approved_by came from ctx.decision().reviewer. The signal set only amount.

=== Step 5: mlee rejects wire-globex, so the run takes the reject route ===
  completed: {"beneficiary":"Globex Ltd","amount":9800.0,"currency":"USD","invoice_generated":true,"status":"cancelled by mlee@acme.io","approved_by":null,"note":"beneficiary not on the vendor list"}
  CancelWireTransfer saw: rejected by mlee@acme.io at PrepareWireTransfer, overrides note="beneficiary not on the vendor list"
  Transfers sent in total: 1. ExecuteWireTransfer never ran for Globex.

=== Step 6: the waiting list is empty ===
  Threads waiting for a human: 0
```

The decision's `decided_at` timestamp is checked but not printed, since it changes every run.

## Files

- `main.mojo`: the whole demo, one file: `WireTransferState`, the file-backed bank and decision log, the graph and the six steps
