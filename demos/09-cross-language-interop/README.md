# 09 — cross-language-interop

Freeze a graph in one runtime, resume it in another. The wire-transfer graph from demo 05 of the twins, split across two **processes** and two **runtimes** through a single SQLite file: Mojo freezes at the interrupt boundary and exits, and Rust or .NET opens the file in a fresh process and resumes; or Rust or .NET freezes and Mojo resumes.

Strata's wire formats carry a cross-language constraint ([`schema/README.md`](https://github.com/datalium/strata/blob/main/schema/README.md) in `datalium/strata`): every engine, and the `strata` CLI, reads the checkpoints the others write. The Mojo engine's tests prove it at fixture level; this demo proves it through a real file. The twins are [`strata-demos-rust/demos/09-cross-language-interop`](https://github.com/datalium/strata-demos-rust/tree/main/demos/09-cross-language-interop) and [`strata-demos-dotnet/demos/09-cross-language-interop`](https://github.com/datalium/strata-demos-dotnet/tree/main/demos/09-cross-language-interop). The three define the same graph, thread id and state shape **independently**, and the only thing they share is the database file.

> **Status.** Run on 2026-12-21, Mojo (strata-mojo `v0.5.0` on Mojo 1.3, in WSL) against the Rust and .NET twins (Strata `1.0.0`, on Windows), through one file: Rust → Mojo (then a second resume from .NET and from Rust), .NET → Mojo and Mojo → Mojo (each then a second Mojo resume), Mojo → Rust and Mojo → .NET. Every second resume was refused. Plus the `strata` CLI (`1.0.0`) on a Mojo-written file. Outputs below are from those runs. Mojo → Rust needs the Rust twin's `main` from 2026-12-18 on ([strata-demos-rust#11](https://github.com/datalium/strata-demos-rust/pull/11)), which accepts any runtime's freeze stamp; an older checkout resumes the thread, then fails its own check on the stamp and exits 1. The .NET twin has always accepted any stamp.

## What it demonstrates

- A checkpoint written by the Mojo engine's `SqliteCheckpointStore` is read and resumed by Rust's `SqliteCheckpointStore` and .NET's `EfCoreCheckpointStore`, and one either of them wrote is resumed by Mojo: through a real file, across processes, with no shared code.
- Each node stamps the state with the runtime that ran it, so the completed state shows the hand-off: `frozen_by = "rust", executed_by = "mojo"` (or the reverse).
- The checkpoint history is **shared** too: the resume marker one runtime writes (`resumed_at`, through `save_if_latest`) is what the others see, so resuming a thread a second time is refused, from any runtime, with the same message.
- The `strata` CLI reads a file Mojo wrote: `thread list`, `thread inspect`, `checkpoint log`, `checkpoint replay` (below).
- `freeze` checks the row it left in the file: one level, `interrupted`, no wait, `schema_version` `1.0.0`, the plain row the Rust and .NET twins have always exchanged.
- Two things the runtimes must agree on **by hand**, since the state is user-defined JSON inside the checkpoint:
  - **Field names.** The Mojo engine writes a state's fields by their own names (`strata.state`, through reflection), so `WireTransferState`'s fields are named as the JSON is: `invoice_generated`, `approved_by` and so on, which is what serde writes and what the .NET record pins with `[JsonPropertyName]`.
  - **Override keys.** A `HumanSignal` override is merged into the frozen state's *JSON*, so it's keyed by the JSON name (`approved_by`).

Each mode checks what it claims and exits 1 if a check fails: `freeze` that the run stopped at `PrepareWireTransfer` with `ExecuteWireTransfer` next, with the state stamped `frozen_by = "mojo"`, and the row as above; `resume` that it completed, that the `approved_by` override reached the state, that `executed_by` is `mojo`, that `frozen_by` carries the stamp of `rust`, `dotnet` or `mojo`, and that amount and currency survived the trip.

## Where it differs from the twins

- The Mojo engine's `Interruption` carries the thread, the boundary and the next node, but not Rust's `waiting_at` or `wait`, so `freeze` checks the saved checkpoint instead: one level, and no wait.
- Mojo has no debug printing of a struct, so the frozen and completed states are printed as the JSON the engine writes for them (`state_to_json`). It writes the fields in declaration order, as .NET does; Rust writes them in alphabetical order. JSON object order carries no meaning, and no runtime depends on it.
- A resume reads the state back into a default one, so `WireTransferState` is `Defaultable`.

## What it does *not* cover

- **Not automated.** `pixi run demo` runs Mojo → Mojo (`freeze`, then `resume`, from the `runs` file). The hand-offs between runtimes are manual, as in the twins: a test would need all three toolchains in one CI job.
- **No lease, no graph identity, no checkpoint per node, no Postgres or Redis.** As in the twins. The Mojo engine has graph identity since 0.3.0, but the twins' graphs have none, so neither does this one; it has none of the others yet. So after the resume the thread's latest row is the `interrupted` one with `resumed_at` set: the CLI shows it as `resumed`, and the completed state lives in the resuming process, not the file.
- **No graph definition sharing.** Each side builds the graph in code; only the *checkpoint* crosses.

## Run it

Both modes take an optional path as a second argument. With none, the file is `strata-demo-09-interop/checkpoints.sqlite` under `$TMPDIR`, else `/tmp`: on Linux and macOS that is where the Rust and .NET twins put it too, so no argument is needed. `freeze` deletes and recreates it. A bad or missing mode prints usage and exits 2.

**On Windows**, Mojo runs in WSL and the twins usually run on Windows, so their temp folders differ: pass the file's path to the Mojo side as WSL sees it. The twins' default is `%TEMP%\strata-demo-09-interop\checkpoints.sqlite`, which WSL sees as `/mnt/c/Users/<you>/AppData/Local/Temp/strata-demo-09-interop/checkpoints.sqlite`.

**Mojo freezes and resumes** (what `pixi run demo` does), then a second resume is refused, exit 1:

```bash
pixi run demo 09
pixi run demo 09 -- resume
```

```
=== [mojo] freeze: run to the interrupt boundary ===
  Checkpoint log: /tmp/strata-demo-09-interop/checkpoints.sqlite
  Interrupted at 'PrepareWireTransfer' (thread 'wire-transfer-xlang'); next node on resume: 'ExecuteWireTransfer'
  Frozen state: {"invoice_generated":true,"amount":4200.5,"currency":"USD","approved_by":null,"is_completed":false,"frozen_by":"mojo","executed_by":null}

  This process is about to exit; the checkpoint now exists only in the file.
  Next: run the `resume` step -- from another runtime to see the hand-off.
=== [mojo] resume: pick up a checkpoint another process froze ===
  Checkpoint log: /tmp/strata-demo-09-interop/checkpoints.sqlite
  Resumed and ran to completion.
  Completed state: {"invoice_generated":true,"amount":4200.5,"currency":"USD","approved_by":"compliance_officer_07","is_completed":true,"frozen_by":"mojo","executed_by":"mojo"}

  frozen_by = "mojo", executed_by = "mojo"
=== [mojo] resume: pick up a checkpoint another process froze ===
  Checkpoint log: /tmp/strata-demo-09-interop/checkpoints.sqlite
error: resume failed: checkpoint for thread 'wire-transfer-xlang' was already resumed (was this thread already resumed? run `freeze` again)
```

**Rust freezes, Mojo resumes**, then a second resume from .NET and from Rust, both refused:

```bash
# from strata-demos-rust (Windows)
cargo run -p cross-language-interop -- freeze
# from this repo (WSL)
pixi run demo 09 -- resume /mnt/c/Users/<you>/AppData/Local/Temp/strata-demo-09-interop/checkpoints.sqlite
# both refused, exit 1:
dotnet run --project demos/09-cross-language-interop/09-cross-language-interop.csproj -- resume
cargo run -p cross-language-interop -- resume
```

```
=== [rust] freeze: run to the interrupt boundary ===
  Checkpoint log: C:\Users\<you>\AppData\Local\Temp\strata-demo-09-interop\checkpoints.sqlite
  Interrupted at 'PrepareWireTransfer' (thread 'wire-transfer-xlang'); next node on resume: 'ExecuteWireTransfer'
  Frozen state: WireTransferState { invoice_generated: true, amount: 4200.5, currency: "USD", approved_by: None, is_completed: false, frozen_by: Some("rust"), executed_by: None }

  This process is about to exit; the checkpoint now exists only in the file.
  Next: run the `resume` step -- from the other runtime to see the hand-off.

=== [mojo] resume: pick up a checkpoint another process froze ===
  Checkpoint log: /mnt/c/Users/<you>/AppData/Local/Temp/strata-demo-09-interop/checkpoints.sqlite
  Resumed and ran to completion.
  Completed state: {"invoice_generated":true,"amount":4200.5,"currency":"USD","approved_by":"compliance_officer_07","is_completed":true,"frozen_by":"rust","executed_by":"mojo"}

  frozen_by = "rust", executed_by = "mojo"

=== [dotnet] resume: pick up a checkpoint another process froze ===
  Checkpoint log: C:\Users\<you>\AppData\Local\Temp\strata-demo-09-interop\checkpoints.sqlite
error: resume failed: checkpoint for thread 'wire-transfer-xlang' was already resumed (was this thread already resumed? run `freeze` again)

=== [rust] resume: pick up a checkpoint another process froze ===
  Checkpoint log: C:\Users\<you>\AppData\Local\Temp\strata-demo-09-interop\checkpoints.sqlite
error: resume failed: checkpoint for thread 'wire-transfer-xlang' was already resumed (was this thread already resumed? run `freeze` again)
```

**.NET freezes, Mojo resumes**, then a second Mojo resume is refused:

```bash
# from strata-demos-dotnet (Windows)
dotnet run --project demos/09-cross-language-interop/09-cross-language-interop.csproj -- freeze
# from this repo (WSL)
pixi run demo 09 -- resume /mnt/c/Users/<you>/AppData/Local/Temp/strata-demo-09-interop/checkpoints.sqlite
pixi run demo 09 -- resume /mnt/c/Users/<you>/AppData/Local/Temp/strata-demo-09-interop/checkpoints.sqlite
```

```
=== [dotnet] freeze: run to the interrupt boundary ===
  Checkpoint log: C:\Users\<you>\AppData\Local\Temp\strata-demo-09-interop\checkpoints.sqlite
  Interrupted at 'PrepareWireTransfer' (thread 'wire-transfer-xlang'); next node on resume: 'ExecuteWireTransfer'
  Frozen state: WireTransferState { InvoiceGenerated = True, Amount = 4200.5, Currency = USD, ApprovedBy = , IsCompleted = False, FrozenBy = dotnet, ExecutedBy =  }

  This process is about to exit; the checkpoint now exists only in the file.
  Next: run the `resume` step -- from the other runtime to see the hand-off.

=== [mojo] resume: pick up a checkpoint another process froze ===
  Checkpoint log: /mnt/c/Users/<you>/AppData/Local/Temp/strata-demo-09-interop/checkpoints.sqlite
  Resumed and ran to completion.
  Completed state: {"invoice_generated":true,"amount":4200.5,"currency":"USD","approved_by":"compliance_officer_07","is_completed":true,"frozen_by":"dotnet","executed_by":"mojo"}

  frozen_by = "dotnet", executed_by = "mojo"

=== [mojo] resume: pick up a checkpoint another process froze ===
  Checkpoint log: /mnt/c/Users/<you>/AppData/Local/Temp/strata-demo-09-interop/checkpoints.sqlite
error: resume failed: checkpoint for thread 'wire-transfer-xlang' was already resumed (was this thread already resumed? run `freeze` again)
```

**Mojo freezes, Rust or .NET resumes:**

```bash
# from this repo (WSL)
pixi run demo 09 -- freeze /mnt/c/Users/<you>/AppData/Local/Temp/strata-demo-09-interop/checkpoints.sqlite
# from strata-demos-rust, or strata-demos-dotnet (Windows)
cargo run -p cross-language-interop -- resume
dotnet run --project demos/09-cross-language-interop/09-cross-language-interop.csproj -- resume
```

```
=== [mojo] freeze: run to the interrupt boundary ===
  Checkpoint log: /mnt/c/Users/<you>/AppData/Local/Temp/strata-demo-09-interop/checkpoints.sqlite
  Interrupted at 'PrepareWireTransfer' (thread 'wire-transfer-xlang'); next node on resume: 'ExecuteWireTransfer'
  Frozen state: {"invoice_generated":true,"amount":4200.5,"currency":"USD","approved_by":null,"is_completed":false,"frozen_by":"mojo","executed_by":null}

  This process is about to exit; the checkpoint now exists only in the file.
  Next: run the `resume` step -- from another runtime to see the hand-off.

=== [rust] resume: pick up a checkpoint another process froze ===
  Checkpoint log: C:\Users\<you>\AppData\Local\Temp\strata-demo-09-interop\checkpoints.sqlite
  Resumed and ran to completion.
  Completed state: WireTransferState { invoice_generated: true, amount: 4200.5, currency: "USD", approved_by: Some("compliance_officer_07"), is_completed: true, frozen_by: Some("mojo"), executed_by: Some("rust") }

  frozen_by = "mojo", executed_by = "rust"
```

From .NET, after a fresh Mojo `freeze`:

```
=== [dotnet] resume: pick up a checkpoint another process froze ===
  Checkpoint log: C:\Users\<you>\AppData\Local\Temp\strata-demo-09-interop\checkpoints.sqlite
  Resumed and ran to completion.
  Completed state: WireTransferState { InvoiceGenerated = True, Amount = 4200.5, Currency = USD, ApprovedBy = compliance_officer_07, IsCompleted = True, FrozenBy = mojo, ExecutedBy = dotnet }

  frozen_by = "mojo", executed_by = "dotnet"
```

**Inspect the file with the `strata` CLI** (the release binary of [`datalium/strata`](https://github.com/datalium/strata/releases/tag/v1.0.0)). On the Mojo-frozen file, before the resume (timestamps will differ):

```
$ strata thread list --storage <path>
+---------------------+---------------------+-------------+-------------+-------------+----------------------+
| Thread ID           | Current Node        | Sequence ID | State       | Waiting For | Updated At           |
+---------------------+---------------------+-------------+-------------+-------------+----------------------+
| wire-transfer-xlang | PrepareWireTransfer | 0           | interrupted | -           | 2026-12-21T23:05:52Z |
+---------------------+---------------------+-------------+-------------+-------------+----------------------+
```

And after Mojo resumed it:

```
$ strata thread list --storage <path>
+---------------------+---------------------+-------------+---------+-------------+----------------------+
| Thread ID           | Current Node        | Sequence ID | State   | Waiting For | Updated At           |
+---------------------+---------------------+-------------+---------+-------------+----------------------+
| wire-transfer-xlang | PrepareWireTransfer | 1           | resumed | -           | 2026-12-21T23:05:57Z |
+---------------------+---------------------+-------------+---------+-------------+----------------------+

$ strata thread inspect wire-transfer-xlang --storage <path>
Thread: wire-transfer-xlang
  Status:          interrupted
  Thread state:    resumed
  Current node:    PrepareWireTransfer
  Next node:       ExecuteWireTransfer
  Checkpoint count: 2
  Created at:      2026-12-21T23:05:52Z
  Resumed at:      2026-12-21T23:05:57Z
  State:
{
  "amount": 4200.5,
  "approved_by": null,
  "currency": "USD",
  "executed_by": null,
  "frozen_by": "mojo",
  "invoice_generated": true,
  "is_completed": false
}

$ strata checkpoint log wire-transfer-xlang --storage <path>
#0    [interrupted] node=PrepareWireTransfer -> ExecuteWireTransfer at=2026-12-21T23:05:52Z
#1    [interrupted] node=PrepareWireTransfer -> ExecuteWireTransfer at=2026-12-21T23:05:52Z

$ strata checkpoint replay wire-transfer-xlang --sequence 0 --storage <path>
Loading historical state from Checkpoint #0... Done.
Suspended at node: PrepareWireTransfer
Would resume at node: ExecuteWireTransfer
State at this checkpoint:
{
  "amount": 4200.5,
  "approved_by": null,
  "currency": "USD",
  "executed_by": null,
  "frozen_by": "mojo",
  "invoice_generated": true,
  "is_completed": false
}
```

Row `#1` is the resume marker Mojo wrote: the same checkpoint again, with `resumed_at` set. The state shown is the *frozen* one: with only boundary checkpoints, the completed state lives in the resuming process, not the file.

## Files

- `main.mojo`: the whole demo, one file (`freeze` / `resume` modes)
- `runs`: the runs `pixi run demo` makes of it (`freeze`, then `resume`)
