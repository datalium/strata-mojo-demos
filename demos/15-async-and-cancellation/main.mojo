"""Node context, timeouts and cancellation (`design/17-Async-Execution.md`).

A vendor-payment run: LoadInvoice -> Screen (a parallel group: Sanctions, Duplicates) ->
ScoreFraud -> PostToLedger -> PayVendor. LoadInvoice, ScoreFraud and PayVendor take a
`NodeContext`. PostToLedger is a call into a legacy ledger SDK that can't see a token.

  1. A healthy run: what `NodeContext` tells each handler (thread, path, attempt, run id, run
     metadata), with run-level inputs (metadata, run id) in `RunOptions`.
  2. The fraud API hangs: `set_timeout` turns the stuck attempt into a transient failure, and
     `RecoveryPolicy.retry(1)` recovers on attempt 2. Without the retry, the timeout fails the run.
  3. The ledger SDK blocks: the engine abandons a handler it gave up on, and doesn't wait for it.
     The run finishes while the call is still blocked, and when it finally returns, its posting
     lands too.
  4. An operator cancels during the bank call: cancelled, a resumable `cancelled` checkpoint, no
     retry, and a resume that re-enters PayVendor only.
  5. The run's deadline passes during the bank call: the same, with reason `deadline`.

The Mojo engine has no async: a run blocks the thread that calls it, and an attempt that a
timeout, a token or a deadline can stop runs on a thread of its own, which the engine stops
waiting for when one of them fires. So the operator of scenario 4 is a thread of the demo's own.
Timeouts and the deadline run on the wall clock, at a tenth of the twins' times. Handlers can't
capture, so the stand-in services keep what they record in files (making, listing and removing
files is safe across threads), and nothing goes over a network.
"""

from std.ffi import c_int, external_call
from std.memory import OpaquePointer, Pointer
from std.os import getenv, listdir, makedirs, remove, rmdir
from std.os.path import exists
from std.sys import exit, size_of, stderr
from std.sys._libc import free
from std.time import perf_counter_ns, sleep

from strata import (
    CANCELLED_CHECKPOINT_SCHEMA_VERSION,
    CANCEL_DEADLINE,
    CANCEL_REQUESTED,
    EXECUTION_ABORTED,
    NODE_FAILED,
    Cancellation,
    CancellationToken,
    Checkpoint,
    CompiledGraph,
    GraphExecutionResult,
    HumanSignal,
    InMemoryCheckpointStore,
    NodeContext,
    NodeError,
    ParallelBranches,
    RecoveryPolicy,
    RunOptions,
    StateGraph,
    now_milliseconds,
    parse_state,
)

comptime FRAUD_TIMEOUT_MS = 200
comptime LEDGER_TIMEOUT_MS = 500
comptime RUN_DEADLINE_MS = 3000
comptime PATIENCE_NS = 10_000_000_000
"""How long anything in the demo waits before it gives up: a guard against a hang that never
fires in a healthy run."""

# --- The state and the graph.


@fieldwise_init
struct Invoice(Copyable, Defaultable):
    var id: String
    var vendor: String
    var amount_cents: Int
    """Money in cents: integers keep the demo exact."""
    var currency: String
    var amount_eur_cents: Optional[Int]
    var checks: List[String]
    var fraud_score: Optional[Int]
    var ledger_ref: Optional[String]
    var payment_ref: Optional[String]

    def __init__(out self):
        self = Self.new(String(), String(), 0, String())

    @staticmethod
    def new(
        id: String, vendor: String, amount_cents: Int, currency: String
    ) -> Self:
        return Self(
            id, vendor, amount_cents, currency, None, [], None, None, None
        )

    def summary(self) -> String:
        var eur = String()
        if self.currency != "EUR" and self.amount_eur_cents:
            eur = " = EUR " + money(self.amount_eur_cents.value())
        return (
            self.vendor
            + ": "
            + self.currency
            + " "
            + money(self.amount_cents)
            + eur
            + ", fraud score "
            + (String(self.fraud_score.value()) if self.fraud_score else "-")
            + ", ledger "
            + self.ledger_ref.or_else("-")
            + ", payment "
            + self.payment_ref.or_else("-")
        )


def money(cents: Int) -> String:
    var fraction = String(cents % 100)
    return (
        String(cents // 100)
        + "."
        + "0" * (2 - fraction.byte_length())
        + fraction
    )


def build(fraud_retries: Int) raises -> CompiledGraph[Invoice]:
    """LoadInvoice -> Screen (Sanctions, Duplicates) -> ScoreFraud -> PostToLedger -> PayVendor.
    """
    var graph = StateGraph[Invoice]()
    graph.add_node("LoadInvoice", load_invoice)
    graph.add_parallel_group(
        "Screen",
        ParallelBranches[Invoice]()
        .branch("Sanctions", sanctions)
        .branch("Duplicates", duplicates),
        screened,
    )
    graph.add_fallible_node("ScoreFraud", score_fraud)
    graph.set_timeout("ScoreFraud", FRAUD_TIMEOUT_MS)
    if fraud_retries > 0:
        graph.set_recovery_policy(
            "ScoreFraud", RecoveryPolicy.retry(fraud_retries)
        )
    # The legacy SDK has no way to be told to stop: its handler takes no context.
    graph.add_fallible_node("PostToLedger", post_to_ledger)
    graph.set_timeout("PostToLedger", LEDGER_TIMEOUT_MS)
    graph.set_recovery_policy("PostToLedger", RecoveryPolicy.retry(1))
    graph.add_fallible_node("PayVendor", pay_vendor)
    graph.set_recovery_policy("PayVendor", RecoveryPolicy.retry(2))
    graph.add_edge("LoadInvoice", "Screen")
    graph.add_edge("Screen", "ScoreFraud")
    graph.add_edge("ScoreFraud", "PostToLedger")
    graph.add_edge("PostToLedger", "PayVendor")
    return graph.compile()


def options() -> RunOptions:
    """The run-level input every scenario's run shares: the tenant."""
    return RunOptions().with_metadata("tenant", "acme-eu")


# --- The handlers.


def load_invoice(var invoice: Invoice, ctx: NodeContext) raises -> Invoice:
    saw(ctx)
    touch("load-" + stamp())
    invoice.amount_eur_cents = (
        invoice.amount_cents * eur_basis_points(invoice.currency) // 10_000
    )
    return invoice^


def eur_basis_points(currency: String) -> Int:
    """The rate to EUR in basis points (1/10 000)."""
    return 9_200 if currency == "USD" else 10_000


def sanctions(var invoice: Invoice) raises -> Invoice:
    invoice.checks = ["sanctions: clear"]
    return invoice^


def duplicates(var invoice: Invoice) raises -> Invoice:
    invoice.checks = ["duplicates: none"]
    return invoice^


def screened(entry: Invoice, var outputs: List[Invoice]) -> Invoice:
    """The branches' checks, in declaration order."""
    var next = entry.copy()
    next.checks = []
    for output in outputs:
        for found in output.checks:
            next.checks.append(found)
    return next^


def score_fraud(
    var invoice: Invoice, ctx: NodeContext
) raises NodeError -> Invoice:
    try:
        saw(ctx)
        if ctx.attempt() == setting(FRAUD_HANGS_ON_ATTEMPT):
            hang_until_cancelled(ctx, "fraud")
    except e:
        raise NodeError.fatal("the simulated fraud API broke: " + String(e))
    invoice.fraud_score = 12
    return invoice^


def post_to_ledger(var invoice: Invoice) raises NodeError -> Invoice:
    try:
        invoice.ledger_ref = ledger_post(invoice.id)
    except e:
        raise NodeError.fatal("the simulated ledger SDK broke: " + String(e))
    return invoice^


def pay_vendor(
    var invoice: Invoice, ctx: NodeContext
) raises NodeError -> Invoice:
    try:
        saw(ctx)
        var call = len(files("bank-call-")) + 1
        touch("bank-call-" + stamp())
        if setting(BANK_HANGS) == 1:
            hang_until_cancelled(ctx, "bank")
        invoice.payment_ref = "PAY-" + String(7000 + call)
    except e:
        raise NodeError.fatal("the simulated bank broke: " + String(e))
    return invoice^


# --- The stand-in services, and what they record, in files.


def work_dir() -> String:
    """Under the temp dir (`$TMPDIR`, else `/tmp`). Emptied for each scenario, deleted at the end.
    """
    return getenv("TMPDIR", "/tmp").rstrip("/") + "/strata-demo-15-cancel"


comptime FRAUD_HANGS_ON_ATTEMPT = 0
comptime LEDGER_BLOCKS_FIRST_CALL = 1
comptime BANK_HANGS = 2


def fakes(
    fraud_hangs_on: Int = 0,
    ledger_blocks: Bool = False,
    bank_hangs: Bool = False,
) raises:
    """Fresh stand-in services for a scenario: the fraud API hangs on attempt `fraud_hangs_on` (0:
    never), the ledger SDK's first call blocks until the demo opens its gate, and the bank hangs.
    """
    remove_work_dir()
    makedirs(work_dir(), exist_ok=True)
    write_settings(fraud_hangs_on, ledger_blocks, bank_hangs)


def write_settings(
    fraud_hangs_on: Int, ledger_blocks: Bool, bank_hangs: Bool
) raises:
    with open(work_dir() + "/settings", "w") as f:
        f.write(
            String(fraud_hangs_on)
            + "\n"
            + ("1" if ledger_blocks else "0")
            + "\n"
            + ("1" if bank_hangs else "0")
            + "\n"
        )


def setting(index: Int) raises -> Int:
    with open(work_dir() + "/settings", "r") as f:
        return Int(f.read().split("\n")[index])


def remove_work_dir() raises:
    if not exists(work_dir()):
        return
    for name in listdir(work_dir()):
        remove(work_dir() + "/" + name)
    rmdir(work_dir())


def touch(name: String, text: String = "") raises:
    with open(work_dir() + "/" + name, "w") as f:
        f.write(text)


def done(name: String) -> Bool:
    return exists(work_dir() + "/" + name)


def wait_for(name: String) raises:
    """Waits until the file `name` exists."""
    var started = perf_counter_ns()
    while not done(name):
        if perf_counter_ns() - started > PATIENCE_NS:
            raise Error("gave up waiting for '" + name + "'")
        sleep(0.001)


def arrived(name: String) raises -> Bool:
    """Whether the file `name` exists, within the demo's patience."""
    try:
        wait_for(name)
    except:
        return False
    return True


def files(prefix: String) raises -> List[String]:
    """The names in the working directory that start with `prefix`, sorted."""
    var names = List[String]()
    for name in listdir(work_dir()):
        if String(name).startswith(prefix):
            names.append(String(name))
    sort(names)
    return names^


def read(name: String) raises -> String:
    with open(work_dir() + "/" + name, "r") as f:
        return f.read()


def stamp() -> String:
    """Now, zero-padded so names sort in time order."""
    var ns = String(perf_counter_ns())
    return "0" * (20 - ns.byte_length()) + ns


def hang_until_cancelled(ctx: NodeContext, service: String) raises:
    """A call that hangs until the engine gives up on it. It watches the attempt's token
    (`ctx.cancellation()`), as a handler that can stop by itself should, and notes when it saw
    the token cancelled and stopped."""
    var token = ctx.cancellation()
    touch(service + "-hanging")
    var started = perf_counter_ns()
    while not token.is_cancelled():
        if perf_counter_ns() - started > PATIENCE_NS:
            raise Error("nothing cancelled the hung " + service + " call")
        sleep(0.001)
    touch(service + "-stopped")


def ledger_post(invoice_id: String) raises -> String:
    """A blocking SDK: the first call can be made to block on a gate the scenario controls.
    """
    var call = len(files("ledger-call-")) + 1
    touch("ledger-call-" + stamp())
    var blocks = call == 1 and setting(LEDGER_BLOCKS_FIRST_CALL) == 1
    if blocks:
        touch("ledger-blocked")
        wait_for("ledger-gate-open")
    var reference = "LED-" + String(1000 + call)
    touch("ledger-entry-" + stamp(), reference + " " + invoice_id)
    if blocks:
        touch("ledger-returned")
    return reference^


def ledger_entries() raises -> List[String]:
    var entries = List[String]()
    for name in files("ledger-entry-"):
        entries.append(read(name))
    return entries^


@fieldwise_init
struct Seen(Copyable):
    """What one handler was told by its `NodeContext`."""

    var path: String
    var node: String
    var attempt: Int
    var thread: String
    var run_id: String
    var tenant: String


def saw(ctx: NodeContext) raises:
    var fields: List[String] = [
        ctx.node_path(),
        ctx.node(),
        String(ctx.attempt()),
        ctx.thread_id(),
        ctx.run_id(),
        ctx.metadata().get("tenant", "-"),
    ]
    touch("seen-" + stamp() + "-" + ctx.node(), "\t".join(fields))


def contexts() raises -> List[Seen]:
    """What every handler that takes a context was told, in the order they ran.
    """
    var seen = List[Seen]()
    for name in files("seen-"):
        var fields = read(name).split("\t")
        seen.append(
            Seen(
                String(fields[0]),
                String(fields[1]),
                Int(fields[2]),
                String(fields[3]),
                String(fields[4]),
                String(fields[5]),
            )
        )
    return seen^


# --- The operator: a thread of the demo's own, since a run blocks the thread that starts it.


@fieldwise_init
struct _Operator(Movable):
    var token: CancellationToken
    var path: String


def _operator_main(address: Int) -> Int:
    var operator = Pointer[_Operator, MutAnyOrigin](
        unsafe_from_address=address
    ).unsafe_take_pointee()
    free(OpaquePointer[MutAnyOrigin](unsafe_from_address=address))
    var started = perf_counter_ns()
    while not exists(operator.path):
        if perf_counter_ns() - started > PATIENCE_NS:
            return 1
        sleep(0.001)
    operator.token.cancel()
    return 0


def cancel_when(token: CancellationToken, name: String) raises:
    """Cancels `token` from a thread of its own, once the file `name` exists: an operator who
    cancels the run as soon as the bank call is under way."""
    var address = external_call["malloc", Int](size_of[_Operator]())
    Pointer[_Operator, MutAnyOrigin](unsafe_from_address=address).unsafe_write(
        _Operator(token.copy(), work_dir() + "/" + name)
    )
    var thread = 0
    if (
        external_call["pthread_create", c_int](
            Pointer(to=thread), 0, _operator_main, address
        )
        != 0
    ):
        raise Error("couldn't start the operator's thread")
    _ = external_call["pthread_detach", c_int](thread)


# --- The scenarios.


def main() raises:
    var store = InMemoryCheckpointStore()

    # --- Scenario 1: a healthy run, and what each handler's NodeContext says. ---

    print(
        "=== Scenario 1: a healthy payment run -- handlers and their"
        " NodeContext ==="
    )
    fakes()
    var graph = build(1)
    var paid = completed(
        graph.run_with(
            "inv-1001",
            Invoice.new("inv-1001", "Globex GmbH", 125000, "USD"),
            store,
            options().with_run_id("payrun-2026-10-24"),
        )
    )
    print(
        "  RunOptions: with_metadata(tenant = acme-eu),"
        " with_run_id(payrun-2026-10-24)"
    )
    print("  What each handler that takes a context was told:")
    print(
        "    "
        + padded("node path", 20)
        + " "
        + padded("node", 12)
        + " attempt  "
        + padded("thread", 9)
        + " "
        + padded("run id", 18)
        + " tenant"
    )
    var seen = contexts()
    var paths = List[String]()
    var all_agree = True
    for c in seen:
        print(
            "    "
            + padded(c.path, 20)
            + " "
            + padded(c.node, 12)
            + " "
            + padded(String(c.attempt), 8)
            + " "
            + padded(c.thread, 9)
            + " "
            + padded(c.run_id, 18)
            + " "
            + c.tenant
        )
        paths.append(c.path)
        all_agree = (
            all_agree
            and c.attempt == 1
            and c.thread == "inv-1001"
            and c.run_id == "payrun-2026-10-24"
            and c.tenant == "acme-eu"
        )
    print(
        "  Screen's branches (Sanctions, Duplicates) get no context in this"
        " engine, and PostToLedger's handler"
    )
    print(
        "  (def(var Invoice) raises NodeError -> Invoice) takes none: no"
        " context and no token."
    )
    print("  Completed: " + paid.summary())
    check(
        same(paths, ["LoadInvoice", "ScoreFraud", "PayVendor"]),
        "expected exactly one context per handler that takes one",
    )
    check(
        all_agree,
        (
            "expected every handler to see attempt 1, the thread, the run id"
            " and the tenant"
        ),
    )
    check(
        same(paid.checks, ["sanctions: clear", "duplicates: none"]),
        "expected the checks in declaration order",
    )
    check(
        paid.amount_eur_cents.or_else(0) == 115000,
        "expected the amount converted to EUR",
    )

    # --- Scenario 2: the fraud API hangs. A timeout is a transient failure; a retry recovers. ---

    print()
    print(
        "=== Scenario 2: the fraud API hangs -- set_timeout("
        + String(FRAUD_TIMEOUT_MS)
        + " ms) + retry(1) ==="
    )
    fakes(fraud_hangs_on=1)
    graph = build(1)
    paid = completed(
        graph.run_with(
            "inv-1002",
            Invoice.new("inv-1002", "Initech", 48000, "EUR"),
            store,
            options(),
        )
    )
    var fraud_stopped = arrived("fraud-stopped")
    var fraud_attempts = List[String]()
    for c in contexts():
        if c.node == "ScoreFraud":
            fraud_attempts.append(String(c.attempt))
    print(
        "  Attempt 1 hung until its "
        + String(FRAUD_TIMEOUT_MS)
        + " ms timeout: its token was cancelled, the handler saw that and"
        " stopped, and the attempt failed as transient."
    )
    print(
        "  ScoreFraud attempts seen in NodeContext.attempt(): ["
        + ", ".join(fraud_attempts)
        + "] -- each retry gets a fresh timeout."
    )
    print("  Completed: " + paid.summary())
    check(
        fraud_stopped,
        (
            "expected the hung attempt's token to be cancelled, and its handler"
            " to stop"
        ),
    )
    check(
        same(fraud_attempts, ["1", "2"]),
        "expected the timed-out attempt to be retried once",
    )

    print("  The same hang with no retry:")
    fakes(fraud_hangs_on=1)
    graph = build(0)
    var failure = node_failed(
        graph.run_with(
            "inv-1002b",
            Invoice.new("inv-1002b", "Initech", 48000, "EUR"),
            store,
            options(),
        )
    )
    check(
        arrived("fraud-stopped"),
        "expected the hung attempt's token to be cancelled",
    )
    var failed = latest(store, "inv-1002b")
    var error_kind = meta(failed, "error_kind")
    print(
        "    NodeFailed: '"
        + failure.node
        + "' after "
        + String(failure.attempts)
        + " attempt(s): "
        + failure.message
    )
    print(
        "    Checkpoint: "
        + failed.levels[0].status
        + ", error_kind = "
        + error_kind
    )
    check(
        failure.message
        == "node 'ScoreFraud' timed out after "
        + String(FRAUD_TIMEOUT_MS)
        + " ms",
        "expected the engine's timeout message",
    )
    check(
        failed.levels[0].status == "failed" and error_kind == "transient",
        "expected a timeout to be a transient failure with a failed checkpoint",
    )

    # --- Scenario 3: a handler that blocks is abandoned, not waited for. ---

    print()
    print(
        "=== Scenario 3: the legacy ledger SDK blocks -- a handler is"
        " abandoned, set_timeout("
        + String(LEDGER_TIMEOUT_MS)
        + " ms) + retry(1) ==="
    )
    fakes(ledger_blocks=True)
    graph = build(1)
    paid = completed(
        graph.run_with(
            "inv-1003",
            Invoice.new("inv-1003", "Umbrella Ltd", 9990, "EUR"),
            store,
            options(),
        )
    )
    var blocked_when_run_ended = done("ledger-blocked") and not done(
        "ledger-returned"
    )
    var entries_when_run_ended = ledger_entries()
    var ledger_calls = len(files("ledger-call-"))
    print(
        "  The run completed while ledger call 1 was still blocked: "
        + yes(blocked_when_run_ended)
    )
    print(
        "  Ledger calls: "
        + String(ledger_calls)
        + "; entries when the run ended: "
        + quoted(entries_when_run_ended)
    )
    print("  Completed: " + paid.summary())
    # Open the gate and wait (a moment) for the abandoned call to return.
    touch("ledger-gate-open")
    check(arrived("ledger-returned"), "expected the abandoned call to return")
    var entries = ledger_entries()
    print(
        "  Now the SDK's first call returns. Its result is discarded, but its"
        " side effect is not:"
    )
    print(
        "    ledger entries: "
        + quoted(entries)
        + " -- one invoice, posted twice."
    )
    print(
        "  A handler whose side effects must not overlap a retry should take"
        " its context and honour its token."
    )
    check(
        blocked_when_run_ended,
        "expected the engine not to wait for the abandoned handler",
    )
    check(
        ledger_calls == 2
        and same(entries_when_run_ended, ["LED-1002 inv-1003"]),
        "expected only the retry's posting when the run ended",
    )
    check(
        paid.ledger_ref.or_else("") == "LED-1002",
        "expected the state to hold the retry's ledger reference",
    )
    check(
        same(entries, ["LED-1002 inv-1003", "LED-1001 inv-1003"]),
        "expected the abandoned call to post late",
    )

    # --- Scenario 4: an operator cancels the run mid-flight; resume it. ---

    print()
    print(
        "=== Scenario 4: an operator cancels during the bank call -- cancelled,"
        " then resumed ==="
    )
    fakes(bank_hangs=True)
    graph = build(1)
    var token = CancellationToken()
    cancel_when(token, "bank-hanging")
    var stopped = cancelled(
        graph.run_with(
            "inv-1004",
            Invoice.new("inv-1004", "Hooli", 320000, "USD"),
            store,
            options().with_cancellation(token),
        )
    )
    check(
        arrived("bank-stopped"),
        (
            "expected the bank call's token to be cancelled, and its handler to"
            " stop"
        ),
    )
    var bank_calls = len(files("bank-call-"))
    print(
        "  Cancelled at '"
        + stopped.node
        + "', reason "
        + stopped.reason
        + ", stopped at ["
        + ", ".join(stopped.stopped_at)
        + "] (run_with returned it; it isn't a failure)."
    )
    print(
        "  The bank call's token was cancelled, and it saw that and stopped."
        " Bank calls: "
        + String(bank_calls)
        + " -- PayVendor's retry(2) never ran: a cancellation isn't a failure."
    )
    var checkpoint = latest(store, "inv-1004")
    ref level = checkpoint.levels[0]
    var frozen = parse_state[Invoice](level.frozen_state)
    print(
        "  Checkpoint: "
        + level.status
        + ", schema "
        + level.schema_version
        + ", next node "
        + level.next_node.or_else("-")
        + ", metadata { "
        + described(level.metadata.copy().or_else(Dict[String, String]()))
        + " }"
    )
    print(
        "    frozen state: ledger_ref = "
        + frozen.ledger_ref.or_else("null")
        + ", payment_ref = "
        + frozen.payment_ref.or_else("null")
        + " (the state PayVendor started with)"
    )
    check(
        stopped.node == "PayVendor" and stopped.reason == CANCEL_REQUESTED,
        "expected a requested cancellation at PayVendor",
    )
    check(
        same(stopped.stopped_at, ["PayVendor"]),
        "expected the run to have stopped at PayVendor",
    )
    check(bank_calls == 1, "expected no retry after a cancellation")
    check(
        level.status == "cancelled"
        and level.schema_version == CANCELLED_CHECKPOINT_SCHEMA_VERSION,
        "expected a cancelled checkpoint, schema 1.2.0",
    )
    check(
        level.suspended_node.or_else("") == "PayVendor"
        and level.next_node.or_else("") == "PayVendor",
        "expected the checkpoint at PayVendor",
    )
    check(
        meta(checkpoint, "cancel_reason") == "requested"
        and meta(checkpoint, "tenant") == "acme-eu",
        "expected cancel_reason requested next to the run's tenant",
    )
    check(
        not frozen.payment_ref and frozen.ledger_ref.or_else("") == "LED-1001",
        "expected the state PayVendor started with",
    )

    write_settings(0, False, False)
    var before = len(contexts())
    # No metadata here: a resume carries the stored run metadata forward.
    paid = completed(
        graph.resume_with(
            "inv-1004", HumanSignal.approve("ops-oncall"), store, RunOptions()
        )
    )
    var resumed = List[String]()
    var all = contexts()
    for i in range(before, len(all)):
        resumed.append(
            all[i].path
            + " attempt "
            + String(all[i].attempt)
            + ", tenant "
            + all[i].tenant
        )
    var loads = len(files("load-"))
    ledger_calls = len(files("ledger-call-"))
    bank_calls = len(files("bank-call-"))
    print("  Resumed: only " + quoted(resumed) + " ran.")
    print(
        "  Invoice loads: "
        + String(loads)
        + ", ledger calls: "
        + String(ledger_calls)
        + ", bank calls: "
        + String(bank_calls)
        + "."
    )
    print("  Completed: " + paid.summary())
    var again = graph.resume(
        "inv-1004", HumanSignal.approve("ops-oncall"), store
    )
    if not again.is_failed() or again.error.value().kind != EXECUTION_ABORTED:
        fail("expected a second resume to be refused")
    var refusal = again.error.value().message
    print("  A second resume of the same checkpoint: " + refusal)
    check(
        same(resumed, ["PayVendor attempt 1, tenant acme-eu"]),
        (
            "expected the resume to re-enter PayVendor only, at attempt 1, with"
            " the stored tenant"
        ),
    )
    check(
        loads == 1 and ledger_calls == 1 and bank_calls == 2,
        "expected no earlier node to run again",
    )
    check(
        refusal == "checkpoint for thread 'inv-1004' was already resumed",
        "expected a second resume to be refused as already resumed",
    )

    # --- Scenario 5: the run's deadline passes mid-flight; resume it. ---

    print()
    print(
        "=== Scenario 5: the run's deadline passes during the bank call --"
        " RunOptions.with_deadline ==="
    )
    fakes(bank_hangs=True)
    graph = build(1)
    var late = cancelled(
        graph.run_with(
            "inv-1005",
            Invoice.new("inv-1005", "Stark Industries", 740000, "USD"),
            store,
            options().with_deadline(now_milliseconds() + RUN_DEADLINE_MS),
        )
    )
    check(
        arrived("bank-stopped"),
        "expected the bank call's token to be cancelled at the deadline",
    )
    var late_checkpoint = latest(store, "inv-1005")
    var late_reason = meta(late_checkpoint, "cancel_reason")
    print(
        "  Cancelled at '"
        + late.node
        + "', reason "
        + late.reason
        + "; checkpoint "
        + late_checkpoint.levels[0].status
        + ", cancel_reason = "
        + late_reason
    )
    write_settings(0, False, False)
    paid = completed(
        graph.resume_with(
            "inv-1005",
            HumanSignal.approve("ops-oncall"),
            store,
            options().with_deadline(now_milliseconds() + RUN_DEADLINE_MS),
        )
    )
    print("  Resumed with a fresh deadline: " + paid.summary())
    check(
        late.node == "PayVendor" and late.reason == CANCEL_DEADLINE,
        "expected a deadline cancellation at PayVendor",
    )
    check(late_reason == "deadline", "expected cancel_reason deadline")
    check(
        len(files("load-")) == 1 and len(files("bank-call-")) == 2,
        "expected the resume to re-enter PayVendor only",
    )

    remove_work_dir()

    print()
    print(
        "=== Done: handlers saw their context, timeouts became retries, a"
        " blocked handler was abandoned, and cancelled runs resumed where they"
        " stopped. ==="
    )


# --- Helpers.


@fieldwise_init
struct Failure(Copyable):
    """A `NodeFailed`'s node, attempts and message."""

    var node: String
    var attempts: Int
    var message: String


def node_failed(result: GraphExecutionResult[Invoice]) -> Failure:
    if not result.is_failed() or result.error.value().kind != NODE_FAILED:
        fail("expected NodeFailed")
    ref error = result.error.value()
    return Failure(error.node, error.attempts, error.message)


def completed(var result: GraphExecutionResult[Invoice]) -> Invoice:
    if not result.is_completed():
        if result.error:
            fail("expected Completed, got " + String(result.error.value()))
        fail("expected Completed")
    return result.state.take()


def cancelled(result: GraphExecutionResult[Invoice]) -> Cancellation:
    if not result.is_cancelled():
        if result.error:
            fail("expected Cancelled, got " + String(result.error.value()))
        fail("expected Cancelled")
    return result.cancellation.value().copy()


def latest(
    store: InMemoryCheckpointStore, thread_id: String
) raises -> Checkpoint:
    var checkpoint = store.load(thread_id)
    if not checkpoint:
        fail("expected a checkpoint for '" + thread_id + "'")
    return checkpoint.value().copy()


def meta(checkpoint: Checkpoint, key: String) raises -> String:
    ref metadata = checkpoint.levels[0].metadata
    if not metadata:
        return String()
    return metadata.value().get(key, String())


def described(metadata: Dict[String, String]) -> String:
    """`key = value` pairs, sorted by key."""
    var keys = List[String]()
    for key in metadata.keys():
        keys.append(key)
    sort(keys)
    var pairs = List[String]()
    for key in keys:
        pairs.append(key + " = " + metadata.get(key, String()))
    return ", ".join(pairs)


def quoted(items: List[String]) -> String:
    var out = List[String]()
    for item in items:
        out.append('"' + item + '"')
    return "[" + ", ".join(out) + "]"


def yes(ok: Bool) -> String:
    return "true" if ok else "false"


def padded(text: String, width: Int) -> String:
    return text + " " * max(width - text.byte_length(), 0)


def same(a: List[String], b: List[String]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def check(ok: Bool, what: String):
    if not ok:
        fail(what)


def fail(what: String):
    print("check failed: " + what, file=stderr)
    exit(1)
