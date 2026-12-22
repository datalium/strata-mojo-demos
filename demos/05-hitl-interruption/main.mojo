"""Human-in-the-loop interruption (STRATA-SPEC-002) with typed human signals
(`design/21-Typed-Human-Signals.md` in `datalium/strata`).

`PrepareWireTransfer` -> [interrupt boundary] -> `ExecuteWireTransfer`, rejecting to
`CancelWireTransfer`. A node drafts something high-risk (an outbound wire transfer), the graph
freezes for a human before anything irreversible happens, and the human's answer decides where it
goes next.

The core proof is still "Flush": the checkpoints go to a real SQLite file
(`SqliteCheckpointStore.open(path)`, not `open_in_memory()`). Store instance #1 runs two transfers
to their boundary and is dropped. Store instance #2, which shares nothing with #1 but the file,
stands in for the process after a restart: it finds the waiting transfers with the query port
(`list_threads`) and answers them.

What the answer carries:
- Typed overrides. `HumanSignal.approve(reviewer).with_override("amount", 4150.25)` writes a JSON
  number, so it fits a `Float64` field. A string, `with_override("amount", "4150.25")`, writes
  `"4150.25"`, which doesn't, and the engine refuses it before touching the checkpoint.
- A recorded decision. The resume records who answered as a `HumanDecision`, and the nodes after
  the boundary read it from `NodeContext.decision()`. The audit trail comes from the engine, not
  from a field the reviewer has to fill in.
- A reject route. `add_interrupt_boundary_with_reject(name, on_reject)` sends a rejection to its
  own node, so the transfer node never sees one.

Handlers can't capture in Mojo 1.3, so the bank and the record of the decisions the nodes saw are
files in the demo's working directory, where the twins keep them in memory.
"""

from std.os import getenv, listdir, makedirs, remove, rmdir
from std.os.path import exists
from std.sys import exit, stderr

from strata import (
    EXECUTION_ABORTED,
    THREAD_INTERRUPTED,
    CompiledGraph,
    GraphExecutionResult,
    HumanDecision,
    HumanSignal,
    NodeContext,
    SqliteCheckpointStore,
    StateGraph,
    ThreadQuery,
    ThreadSummary,
    decision_from_json,
    decision_to_json,
    json_text,
    parse_json,
    state_to_json,
)

comptime ACME_THREAD = "wire-acme-corp"
comptime GLOBEX_THREAD = "wire-globex"


@fieldwise_init
struct WireTransferState(Copyable, Defaultable):
    """A resume reads the frozen state back into a default one, so the type is `Defaultable`.
    """

    var beneficiary: String
    var amount: Float64
    var currency: String
    var invoice_generated: Bool
    var status: String
    var approved_by: Optional[String]
    var note: Optional[String]

    def __init__(out self):
        self = Self(String(), 0.0, String(), False, String(), None, None)

    @staticmethod
    def new(beneficiary: String, amount: Float64) -> Self:
        return Self(beneficiary, amount, "USD", False, "new", None, None)


# --- The demo's working directory: the checkpoint file, the bank, the decisions seen.


def work_dir() -> String:
    """Under the temp dir (`$TMPDIR`, else `/tmp`). Deleted at the start and the end of a run.
    """
    return getenv("TMPDIR", "/tmp").rstrip("/") + "/strata-demo-05-hitl"


def db_path() -> String:
    return work_dir() + "/hitl-checkpoint.sqlite"


def bank_path() -> String:
    return work_dir() + "/bank.txt"


def decisions_path() -> String:
    return work_dir() + "/decisions.jsonl"


def read_lines(path: String) raises -> List[String]:
    var lines = List[String]()
    if not exists(path):
        return lines^
    with open(path, "r") as f:
        for line in f.read().splitlines():
            if line:
                lines.append(String(line))
    return lines^


def append_line(path: String, line: String) raises:
    var text = String()
    if exists(path):
        with open(path, "r") as f:
            text = f.read()
    with open(path, "w") as f:
        f.write(text + line + "\n")


# --- The bank: the irreversible side effect, one line per transfer sent.


def bank_send(
    beneficiary: String, amount: Float64, currency: String
) raises -> String:
    append_line(
        bank_path(), beneficiary + " " + two_decimals(amount) + " " + currency
    )
    var count = String(len(read_lines(bank_path())))
    return "ref " + "0" * (4 - count.byte_length()) + count


def bank_sent() raises -> List[String]:
    return read_lines(bank_path())


# --- Every decision a node after the boundary saw, in the order they ran.


def record_decision(decision: HumanDecision) raises:
    append_line(decisions_path(), decision_to_json(decision))


def decisions_seen() raises -> List[HumanDecision]:
    var out = List[HumanDecision]()
    for line in read_lines(decisions_path()):
        out.append(decision_from_json(line))
    return out^


# --- The graph.


def prepare_wire_transfer(var s: WireTransferState) -> WireTransferState:
    s.invoice_generated = True
    s.status = "awaiting approval"
    return s^


def execute_wire_transfer(
    var s: WireTransferState, ctx: NodeContext
) raises -> WireTransferState:
    # The run resumed at the boundary, so a decision is in effect. The reviewer comes from it,
    # and `s.amount` already holds any amount the reviewer corrected.
    var decision = ctx.decision()
    if not decision:
        raise Error("a transfer must not run without a decision")
    record_decision(decision.value())
    var reference = bank_send(s.beneficiary, s.amount, s.currency)
    s.status = "sent (" + reference + ")"
    s.approved_by = decision.value().reviewer
    return s^


def cancel_wire_transfer(
    var s: WireTransferState, ctx: NodeContext
) raises -> WireTransferState:
    # A rejection is recorded as a decision too, so the reject route knows who said no.
    var decision = ctx.decision()
    if not decision:
        raise Error("a rejection is a decision")
    record_decision(decision.value())
    s.status = "cancelled by " + decision.value().reviewer
    return s^


def wire_transfer_graph() raises -> CompiledGraph[WireTransferState]:
    var graph = StateGraph[WireTransferState]()
    graph.add_node("PrepareWireTransfer", prepare_wire_transfer)
    graph.add_interrupt_boundary_with_reject(
        "PrepareWireTransfer", "CancelWireTransfer"
    )
    graph.add_node("ExecuteWireTransfer", execute_wire_transfer)
    graph.add_node("CancelWireTransfer", cancel_wire_transfer)
    graph.add_edge("PrepareWireTransfer", "ExecuteWireTransfer")
    return graph.compile()


# --- The six steps.


def main() raises:
    # Deleted up front so a run never resumes a checkpoint left over from the previous one, and
    # again at the end.
    remove_work_dir()
    makedirs(work_dir(), exist_ok=True)
    var graph = wire_transfer_graph()

    print(
        "=== Step 1: two transfers run to the interrupt boundary (store"
        " instance #1) ==="
    )
    freeze_both(graph)
    print(
        "  Store instance #1 dropped. The checkpoints now exist only in the"
        " SQLite file."
    )
    check(len(bank_sent()) == 0, "nothing may be sent before a human answers")

    print()
    print(
        "=== Step 2: after the restart, store instance #2 lists the transfers"
        " waiting for a human ==="
    )
    print("  SQLite file: " + db_path())
    var restarted = SqliteCheckpointStore.open(db_path())
    var waiting = list_waiting(restarted)
    var ids = List[String]()
    for thread in waiting:
        print(
            "  "
            + thread.thread_id
            + ": "
            + thread.state
            + ", waiting at "
            + "/".join(thread.waiting_at)
        )
        ids.append(thread.thread_id)
    check(
        ids == [String(ACME_THREAD), String(GLOBEX_THREAD)],
        "expected both transfers to be waiting",
    )

    print()
    print(
        "=== Step 3: a string override for a Float64 field is refused before"
        " the checkpoint is touched ==="
    )
    var stringly = HumanSignal.approve("jdoe@acme.io").with_override(
        "amount", String("4150.25")
    )
    var refused = graph.resume(ACME_THREAD, stringly, restarted)
    if not refused.is_failed():
        fail(
            "expected the string override to be refused, got: "
            + describe_result(refused)
        )
    ref error = refused.error.value()
    check(
        error.kind == EXECUTION_ABORTED,
        "expected ExecutionAborted, got " + error.kind,
    )
    print("  Refused: " + error.message)
    var checkpoint = restarted.load(ACME_THREAD)
    check(Bool(checkpoint), "the thread still has its checkpoint")
    check(
        not checkpoint.value().levels[0].resumed_at,
        "a refused resume must not stamp the checkpoint",
    )
    check(len(bank_sent()) == 0, "a refused resume must not run anything")
    print(
        "  Not stamped, nothing ran: '"
        + ACME_THREAD
        + "' can still be answered."
    )

    print()
    print(
        "=== Step 4: jdoe approves wire-acme-corp, correcting the amount to the"
        " invoice total ==="
    )
    var approval = HumanSignal.approve("jdoe@acme.io").with_override(
        "amount", 4150.25
    )
    var approved = completed(graph.resume(ACME_THREAD, approval, restarted))
    print("  completed: " + state_to_json(approved))
    var seen = decisions_seen()
    check(len(seen) == 1, "expected exactly one decision so far")
    ref acme = seen[0]
    print("  ExecuteWireTransfer saw: " + describe(acme))
    var overrides = parse_json(acme.overrides)
    var amount = overrides.find(overrides.root, "amount")
    check(
        acme.is_approved
        and acme.boundary == "PrepareWireTransfer"
        and acme.reviewer == "jdoe@acme.io"
        and overrides.len(overrides.root) == 1
        and amount >= 0
        and overrides.float(amount) == 4150.25
        and acme.decided_at != "",
        "expected the decision to record the approval and its typed override",
    )
    check(
        approved.amount == 4150.25,
        "expected the typed override to set the amount",
    )
    check(
        approved.approved_by and approved.approved_by.value() == "jdoe@acme.io",
        "expected the reviewer from the recorded decision",
    )
    check(
        bank_sent() == [String("Acme Corp 4150.25 USD")],
        "expected exactly the corrected transfer to be sent",
    )
    print(
        "  approved_by came from ctx.decision().reviewer. The signal set only"
        " amount."
    )

    print()
    print(
        "=== Step 5: mlee rejects wire-globex, so the run takes the reject"
        " route ==="
    )
    var rejection = HumanSignal.reject("mlee@acme.io").with_override(
        "note", String("beneficiary not on the vendor list")
    )
    var rejected = completed(graph.resume(GLOBEX_THREAD, rejection, restarted))
    print("  completed: " + state_to_json(rejected))
    seen = decisions_seen()
    check(len(seen) > 0, "a decision was recorded")
    ref last = seen[len(seen) - 1]
    print("  CancelWireTransfer saw: " + describe(last))
    check(
        len(seen) == 2
        and not last.is_approved
        and last.reviewer == "mlee@acme.io",
        "expected the rejection to be recorded",
    )
    check(
        rejected.status == "cancelled by mlee@acme.io",
        "expected CancelWireTransfer to run",
    )
    check(
        rejected.note
        and rejected.note.value() == "beneficiary not on the vendor list",
        "expected the rejection's override to apply too",
    )
    check(
        len(bank_sent()) == 1, "a rejected transfer must never reach the bank"
    )
    print(
        "  Transfers sent in total: "
        + String(len(bank_sent()))
        + ". ExecuteWireTransfer never ran for Globex."
    )

    print()
    print("=== Step 6: the waiting list is empty ===")
    var still_waiting = list_waiting(restarted)
    print("  Threads waiting for a human: " + String(len(still_waiting)))
    check(
        len(still_waiting) == 0,
        "expected both answers to have used up their checkpoints",
    )

    _ = restarted^
    remove_work_dir()


def freeze_both(graph: CompiledGraph[WireTransferState]) raises:
    """Runs both transfers to the boundary with store instance #1, which is dropped on return: its
    connection to the file closes."""
    var store = SqliteCheckpointStore.open(db_path())
    for transfer in [
        (String(ACME_THREAD), WireTransferState.new("Acme Corp", 4200.50)),
        (String(GLOBEX_THREAD), WireTransferState.new("Globex Ltd", 9800.00)),
    ]:
        ref thread_id = transfer[0]
        var result = graph.run(thread_id, transfer[1].copy(), store)
        if not result.is_interrupted():
            fail(
                "expected '"
                + thread_id
                + "' to interrupt at the boundary, got: "
                + describe_result(result)
            )
        ref stop = result.interruption.value()
        print(
            "  "
            + stop.thread_id
            + ": suspended at "
            + stop.suspended_node
            + ", next "
            + stop.next_node
        )
        print("    frozen: " + state_to_json(result.state.value()))


def list_waiting(store: SqliteCheckpointStore) raises -> List[ThreadSummary]:
    """The threads waiting for a human, by thread id."""
    var page = store.list_threads(
        ThreadQuery().with_states([String(THREAD_INTERRUPTED)])
    )
    # Newest first is the store's order; both were saved in the same second, so sort for stable
    # output.
    var threads = page.threads.copy()
    for i in range(1, len(threads)):
        var j = i
        while j > 0 and threads[j].thread_id < threads[j - 1].thread_id:
            threads.swap_elements(j, j - 1)
            j -= 1
    return threads^


def describe(decision: HumanDecision) raises -> String:
    """`decided_at` (when the resume began) is left out: it changes every run.
    """
    var doc = parse_json(decision.overrides)
    var overrides = List[String]()
    for i in range(doc.len(doc.root)):
        overrides.append(
            doc.key(doc.root, i) + "=" + json_text(doc, doc.item(doc.root, i))
        )
    return (
        ("approved" if decision.is_approved else "rejected")
        + " by "
        + decision.reviewer
        + " at "
        + decision.boundary
        + ", overrides "
        + ", ".join(overrides)
    )


def describe_result(result: GraphExecutionResult[WireTransferState]) -> String:
    if result.is_completed():
        return "Completed"
    if result.is_interrupted():
        return "Interrupted at " + result.interruption.value().suspended_node
    return "Failed(" + String(result.error.value()) + ")"


def completed(
    result: GraphExecutionResult[WireTransferState],
) raises -> WireTransferState:
    if not result.is_completed():
        fail("expected Completed, got: " + describe_result(result))
        raise Error("unreachable")
    return result.state.value().copy()


def two_decimals(amount: Float64) -> String:
    """`amount` with two decimals, as the twins' `{:.2}` writes it."""
    var cents = Int(round(amount * 100))
    var fraction = String(cents % 100)
    return (
        String(cents // 100)
        + "."
        + "0" * (2 - fraction.byte_length())
        + fraction
    )


def remove_work_dir() raises:
    """The working directory, with the checkpoint file and any sidecar files SQLite may leave
    next to it."""
    if not exists(work_dir()):
        return
    for name in listdir(work_dir()):
        remove(work_dir() + "/" + name)
    rmdir(work_dir())


def check(ok: Bool, what: String):
    if not ok:
        fail(what)


def fail(what: String):
    print("check failed: " + what, file=stderr)
    exit(1)
