"""Cross-language interop: freeze a graph in one runtime, resume it in another.

Strata's wire formats carry a cross-language constraint (`schema/README.md` in `datalium/strata`):
every engine, and the `strata` CLI, reads the checkpoints the others write. This demo is the same
wire-transfer graph as the Rust and .NET demo 09, split across two *processes* and two *runtimes*
through one SQLite file:

```text
pixi run demo 09 freeze <path>      # Mojo freezes ...
# ... Rust resumes (in ../strata-demos-rust):
cargo run -p cross-language-interop -- resume <path>
```

and every other way round between Mojo, Rust and .NET. The three define the same graph, thread
id and state shape independently; the only thing they share is the database file.

Each node stamps the state with the runtime that ran it (`frozen_by`, `executed_by`), so the
completed state shows the hand-off: `frozen_by: rust, executed_by: mojo`, or the reverse.

Modes: `freeze [path]` and `resume [path]`. `path` defaults to
`strata-demo-09-interop/checkpoints.sqlite` under the temp dir (`$TMPDIR`, else `/tmp`), which is
where the Rust and .NET twins put it on Linux and macOS too.

Everything that crosses the wire (thread id, state field names, mode names) must stay in step with
the twins.
"""

from std.os import getenv, makedirs, remove
from std.os.path import dirname, exists
from std.sys import argv, exit, stderr

from strata import (
    STATUS_INTERRUPTED,
    CompiledGraph,
    HumanSignal,
    SqliteCheckpointStore,
    StateGraph,
    state_to_json,
)

comptime RUNTIME = "mojo"
comptime THREAD_ID = "wire-transfer-xlang"
comptime APPROVER = "compliance_officer_07"


@fieldwise_init
struct WireTransferState(Copyable, Defaultable):
    """The state's JSON is its fields, by these names, in every runtime: nothing but that
    agreement keeps the three `WireTransferState`s compatible. A `HumanSignal` override is keyed
    by the JSON name (`approved_by`) too. A resume reads the frozen state back into a default one,
    so the type is `Defaultable`."""

    var invoice_generated: Bool
    var amount: Float64
    var currency: String
    var approved_by: Optional[String]
    var is_completed: Bool
    var frozen_by: Optional[String]
    var executed_by: Optional[String]

    def __init__(out self):
        self = Self(False, 0.0, String(), None, False, None, None)


def prepare_wire_transfer(var s: WireTransferState) -> WireTransferState:
    s.invoice_generated = True
    s.frozen_by = String(RUNTIME)
    return s^


def execute_wire_transfer(var s: WireTransferState) -> WireTransferState:
    s.is_completed = True
    s.executed_by = String(RUNTIME)
    return s^


def wire_transfer_graph() raises -> CompiledGraph[WireTransferState]:
    var graph = StateGraph[WireTransferState]()
    graph.add_node("PrepareWireTransfer", prepare_wire_transfer)
    graph.add_interrupt_boundary("PrepareWireTransfer")
    graph.add_node("ExecuteWireTransfer", execute_wire_transfer)
    graph.add_edge("PrepareWireTransfer", "ExecuteWireTransfer")
    return graph.compile()


def default_path() -> String:
    return (
        getenv("TMPDIR", "/tmp").rstrip("/")
        + "/strata-demo-09-interop/checkpoints.sqlite"
    )


def freeze(path: String) raises:
    # A fresh log each time: `freeze` always starts a new thread history.
    if exists(path):
        remove(path)
    makedirs(dirname(path), exist_ok=True)

    print("=== [" + RUNTIME + "] freeze: run to the interrupt boundary ===")
    print("  Checkpoint log: " + path)
    var store = SqliteCheckpointStore.open(path)

    var initial = WireTransferState(
        False, 4200.50, "USD", None, False, None, None
    )
    var result = wire_transfer_graph().run(THREAD_ID, initial^, store)
    if result.is_failed():
        raise Error("graph execution failed: " + String(result.error.value()))
    if not result.is_interrupted():
        raise Error("expected Interrupted, got Completed")

    ref stop = result.interruption.value()
    ref frozen = result.state.value()
    print(
        "  Interrupted at '"
        + stop.suspended_node
        + "' (thread '"
        + stop.thread_id
        + "'); next node on resume: '"
        + stop.next_node
        + "'"
    )
    print("  Frozen state: " + state_to_json(frozen))
    check(stop.thread_id == THREAD_ID, "the thread id is the shared one")
    check(
        stop.suspended_node == "PrepareWireTransfer"
        and stop.next_node == "ExecuteWireTransfer",
        "frozen after PrepareWireTransfer, ExecuteWireTransfer next",
    )
    check(
        frozen.invoice_generated
        and not frozen.is_completed
        and frozen.frozen_by
        and frozen.frozen_by.value() == RUNTIME
        and not frozen.executed_by,
        "the frozen state is stamped by this runtime and not yet executed",
    )

    # The row in the file is what the twins read: one level, interrupted, no wait, at the
    # schema_version every engine has always exchanged.
    var saved = store.load(THREAD_ID)
    check(Bool(saved), "the checkpoint is in the file")
    ref levels = saved.value().levels
    check(
        len(levels) == 1
        and levels[0].status == STATUS_INTERRUPTED
        and not levels[0].wait
        and levels[0].schema_version == "1.0.0",
        (
            "a plain 1.0.0 human boundary in the outermost graph (no event,"
            " timer or nesting)"
        ),
    )

    print()
    print(
        "  This process is about to exit; the checkpoint now exists only in the"
        " file."
    )
    print(
        "  Next: run the `resume` step -- from another runtime to see the"
        " hand-off."
    )


def resume(path: String) raises:
    print(
        "=== ["
        + RUNTIME
        + "] resume: pick up a checkpoint another process froze ==="
    )
    print("  Checkpoint log: " + path)
    if not exists(path):
        raise Error("no checkpoint log there -- run the `freeze` step first")
    var store = SqliteCheckpointStore.open(path)

    # The override is keyed by the *JSON* name (`approved_by`): it is merged into the frozen
    # state's JSON before that is read back, whichever runtime wrote it.
    var signal = HumanSignal.approve("token-xyz").with_override(
        "approved_by", String(APPROVER)
    )
    var result = wire_transfer_graph().resume(THREAD_ID, signal, store)
    if result.is_failed():
        raise Error(
            "resume failed: "
            + String(result.error.value())
            + " (was this thread already resumed? run `freeze` again)"
        )
    if not result.is_completed():
        raise Error("expected Completed, got Interrupted")

    ref state = result.state.value()
    print("  Resumed and ran to completion.")
    print("  Completed state: " + state_to_json(state))
    print()
    print(
        '  frozen_by = "'
        + (state.frozen_by.value() if state.frozen_by else String("?"))
        + '", executed_by = "'
        + (state.executed_by.value() if state.executed_by else String("?"))
        + '"'
    )
    check(
        state.frozen_by
        and state.frozen_by.value() in ["rust", "dotnet", "mojo"],
        "the frozen state carries the freezing runtime's stamp",
    )
    check(
        state.executed_by
        and state.executed_by.value() == RUNTIME
        and state.is_completed,
        "this runtime ran ExecuteWireTransfer",
    )
    check(
        state.approved_by and state.approved_by.value() == APPROVER,
        "the `approved_by` override reached the state",
    )
    check(
        state.invoice_generated
        and state.amount == 4200.50
        and state.currency == "USD",
        "the rest of the frozen state survived the hand-off",
    )


def main():
    var args = argv()
    var mode = String(args[1]) if len(args) > 1 else String()
    var path = String(args[2]) if len(args) > 2 else default_path()

    try:
        if mode == "freeze":
            freeze(path)
        elif mode == "resume":
            resume(path)
        else:
            print(
                (
                    "usage: 09-cross-language-interop <freeze|resume>"
                    " [checkpoint-log-path]"
                ),
                file=stderr,
            )
            exit(2)
    except e:
        print("error: " + String(e), file=stderr)
        exit(1)


def check(ok: Bool, what: String) raises:
    """A failed check ends the run with exit code 1, like the twins' errors."""
    if not ok:
        raise Error("check failed: " + what)
