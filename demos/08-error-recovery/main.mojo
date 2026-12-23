"""Error recovery (`design/04-Error-Recovery.md`, `design/25-Retry-Backoff.md`): retry with
backoff, a fallback that knows why, rollback on failure, and resuming a failed thread.

An order pipeline -- `ValidateOrder` -> `ChargePayment` -> `SendConfirmation` -- where
`ChargePayment` talks to a flaky simulated payment gateway. `ChargePayment` is a *fallible* node
(`add_fallible_node(...)`): its handler raises a `NodeError`, and its `RecoveryPolicy`
(`set_recovery_policy(...)`) says what the engine does when it does: wait, retry a transient
failure, then go on at a fallback node, or save a `failed` checkpoint if there is none.

Every attempt of `ChargePayment` first *reserves a receipt number* on the state it is building,
and only then calls the gateway. That reservation is the partial work the demo watches: a failed
attempt must not leak it into the committed state, the fallback, or the checkpoint.

The scenarios:

1. **Transient blip** -- the gateway times out twice, then works. The retries wait 200 ms, then
   400 ms (exponential backoff, no jitter so the numbers are stable).
2. **Rate limited** -- every call is a 503 with `Retry-After: 30s` (`NodeError.transient_after`).
   The hint replaces the computed delay, capped at the policy's 2 s max. Retries run out, and the
   fallback reads why from `NodeContext.last_failure()`.
3. **Card declined** -- a fatal error skips every retry and every wait. With no fallback, the
   engine saves a `failed` checkpoint to a real SQLite file.
4. A second, independent store instance reads that checkpoint back.
5. The customer updates their card, and the `failed` checkpoint is resumed with the new card as an
   override: `ChargePayment` runs again, `ValidateOrder` doesn't. A second resume is refused.
6. A fallback that doesn't exist is caught by `compile()`.

The engine waits on the real clock, so the run takes about five seconds. The waits printed are
measured between the gateway's calls, to the 100 ms below.

Handlers can't capture in Mojo 1.3, so the gateway (its outage, its calls) and the count of
`ValidateOrder`'s runs are files in the demo's working directory, where the twins keep them in
memory. No live service and no LLM: the gateway is a deterministic stand-in, so the demo runs
offline.
"""

from std.os import getenv, listdir, makedirs, remove, rmdir
from std.os.path import exists
from std.sys import exit, stderr
from std.time import perf_counter_ns

from strata import (
    EXECUTION_ABORTED,
    NODE_FAILED,
    BackoffJitter,
    CompiledGraph,
    GraphExecutionResult,
    HumanSignal,
    NodeContext,
    NodeError,
    RecoveryPolicy,
    SqliteCheckpointStore,
    StateGraph,
    parse_json,
    state_to_json,
)

comptime FALLBACK = "QueueForManualReview"
comptime EXPIRED_CARD = "tok_expired_0119"
comptime NEW_CARD = "tok_visa_4242"


@fieldwise_init
struct OrderState(Copyable, Defaultable):
    """A resume reads the failed checkpoint's state back into a default one, so the type is
    `Defaultable`."""

    var order_id: String
    var amount: Float64
    var card_token: String
    var payment_status: String
    var receipt_id: Optional[String]
    var confirmed: Bool
    var review_note: Optional[String]

    def __init__(out self):
        self = Self(String(), 0.0, String(), String(), None, False, None)

    @staticmethod
    def new(order_id: String, amount: Float64, card_token: String) -> Self:
        return Self(order_id, amount, card_token, "new", None, False, None)


# --- The demo's working directory: the checkpoint file, the gateway, the validations.


def work_dir() -> String:
    """Under the temp dir (`$TMPDIR`, else `/tmp`). Deleted at the start and the end of a run.
    """
    return getenv("TMPDIR", "/tmp").rstrip("/") + "/strata-demo-08-recovery"


def db_path() -> String:
    return work_dir() + "/recovery-checkpoint.sqlite"


def outage_path() -> String:
    return work_dir() + "/gateway-outage.txt"


def calls_path() -> String:
    return work_dir() + "/gateway-calls.txt"


def validations_path() -> String:
    return work_dir() + "/validations.txt"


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


# --- The simulated payment gateway. Whatever its outage, it declines an expired card.


def new_gateway(outage: String) raises:
    """A fresh gateway, its call count at 0: `none`, `blip <n>` (times out for the first n calls,
    then works) or `rate_limited` (every call is a 503 that asks the caller to wait 30 seconds).
    """
    with open(outage_path(), "w") as f:
        f.write(outage)
    if exists(calls_path()):
        remove(calls_path())


def gateway_calls() raises -> Int:
    return len(read_lines(calls_path()))


def call_times() raises -> List[Int]:
    """When each call started, from `perf_counter_ns`."""
    var times = List[Int]()
    for line in read_lines(calls_path()):
        times.append(Int(line))
    return times^


def gateway_charge(
    order_id: String, amount: Float64, card_token: String
) raises -> Optional[NodeError]:
    """One call: None when approved, else the error the gateway answered with.
    """
    append_line(calls_path(), String(perf_counter_ns()))
    var call = gateway_calls()
    var outage: String
    with open(outage_path(), "r") as f:
        outage = f.read()
    var result = Optional[NodeError]()
    if outage.startswith("blip ") and call <= Int(outage[byte=5:]):
        result = NodeError.transient("gateway timed out")
    elif outage == "rate_limited":
        # A 503 with Retry-After: the hint travels with the error.
        result = NodeError.transient_after("gateway unavailable (503)", 30_000)
    elif card_token.startswith("tok_expired"):
        result = NodeError.fatal("card declined: expired")

    var outcome = String("approved")
    if result:
        if result.value().is_transient():
            outcome = "transient error: " + result.value().message()
        else:
            outcome = "fatal error: " + result.value().message()
    print(
        "    [gateway] call "
        + String(call)
        + " for "
        + order_id
        + " ($"
        + two_decimals(amount)
        + ", "
        + card_token
        + "): "
        + outcome
    )
    return result^


# --- The nodes.


def validate_order(var s: OrderState) raises -> OrderState:
    append_line(validations_path(), s.order_id)
    s.payment_status = "validated"
    return s^


def charge_payment(var s: OrderState) raises NodeError -> OrderState:
    # `s` is this attempt's own copy of the committed state. Reserve a receipt number on it
    # *before* calling the gateway: if the call fails, the reservation is discarded with the rest
    # of the failed attempt.
    var failure: Optional[NodeError]
    try:
        s.receipt_id = "RCPT-" + s.order_id + "-" + String(gateway_calls() + 1)
        failure = gateway_charge(s.order_id, s.amount, s.card_token)
    except e:
        raise NodeError.fatal("the simulated gateway is broken: " + String(e))
    if failure:
        raise failure.value().copy()
    s.payment_status = "charged"
    return s^


def send_confirmation(var s: OrderState) -> OrderState:
    s.confirmed = True
    return s^


def queue_for_manual_review(
    var s: OrderState, ctx: NodeContext
) raises -> OrderState:
    # Only a fallback's context carries `last_failure()`: the final failure that made the policy
    # give up, with its kind, attempts and retry hint.
    var failure = ctx.last_failure()
    if not failure:
        raise Error("a fallback always has a last_failure")
    ref f = failure.value()
    var kind = "Transient" if f.error.is_transient() else "Fatal"
    var note = (
        f.node
        + " failed ("
        + kind
        + ") after "
        + String(f.attempts)
        + " attempt(s): "
        + f.error.message()
    )
    if f.error.retry_after_ms():
        note += (
            "; gateway asked to wait "
            + String(f.error.retry_after_ms().value() // 1000)
            + "s"
        )
    s.payment_status = "manual_review"
    s.review_note = note
    return s^


def order_graph(var policy: RecoveryPolicy) raises -> CompiledGraph[OrderState]:
    """`ValidateOrder` -> `ChargePayment` -> `SendConfirmation`. When `policy` names a fallback,
    `QueueForManualReview` is added as that node. It gets no ordinary edge, so the recovery policy
    is the only way in."""
    var graph = StateGraph[OrderState]()
    graph.add_node("ValidateOrder", validate_order)
    graph.add_fallible_node("ChargePayment", charge_payment)
    graph.add_node("SendConfirmation", send_confirmation)
    graph.add_edge("ValidateOrder", "ChargePayment")
    graph.add_edge("ChargePayment", "SendConfirmation")
    if policy.fallback:
        graph.add_node(policy.fallback.value(), queue_for_manual_review)
    graph.set_recovery_policy("ChargePayment", policy^)
    return graph.compile()


def backoff(max_retries: Int) -> RecoveryPolicy:
    """Exponential backoff: the n-th retry waits 200 ms x 2^(n-1), capped at 2 s. The default
    jitter is full (a random wait in [0, d]); the demo turns it off so the numbers are stable.
    """
    return RecoveryPolicy.retry(max_retries).with_backoff(
        200, 2000, BackoffJitter.none()
    )


# --- Reading what happened.


def waits() raises -> List[Int]:
    """The wait before each retry, in ms: the time between two gateway calls, to the 100 ms
    below (a call itself takes well under that)."""
    var times = call_times()
    var gaps = List[Int]()
    for i in range(1, len(times)):
        gaps.append((times[i] - times[i - 1]) // 100_000_000 * 100)
    return gaps^


def format_waits(gaps: List[Int]) -> String:
    if len(gaps) == 0:
        return "none"
    var out = String()
    for i in range(len(gaps)):
        if i > 0:
            out += ", "
        out += String(gaps[i]) + " ms"
    return out^


def checkpoint_status(
    store: SqliteCheckpointStore, thread_id: String
) raises -> String:
    var checkpoint = store.load(thread_id)
    if not checkpoint:
        return "none"
    return checkpoint.value().levels[0].status


def completed(var result: GraphExecutionResult[OrderState]) -> OrderState:
    if not result.is_completed():
        fail("expected the run to complete, got " + describe(result))
    return result.state.take()


def describe(result: GraphExecutionResult[OrderState]) -> String:
    if result.is_completed():
        return "completed"
    if result.is_interrupted():
        return "interrupted"
    return "failed: " + String(result.error.value())


def main() raises:
    # Start fresh so a stale checkpoint from a previous run can't leak in.
    remove_work_dir()
    makedirs(work_dir(), exist_ok=True)

    # --- Scenarios 1-3, all against store instance #1. ---

    var store = SqliteCheckpointStore.open(db_path())

    # --- Scenario 1: a transient blip, recovered by retries that back off. ---

    print(
        "=== Scenario 1: transient blip -- retry(3), backoff 200 ms doubling to"
        " 2 s, fallback '"
        + FALLBACK
        + "' ==="
    )
    new_gateway("blip 2")
    var graph = order_graph(backoff(3).with_fallback(FALLBACK))
    var started = perf_counter_ns()
    var state = completed(
        graph.run(
            "order-1001", OrderState.new("ord-1001", 129.99, NEW_CARD), store
        )
    )
    var took_ms = (perf_counter_ns() - started) // 1_000_000
    var gaps = waits()
    print(
        "  Completed after "
        + String(gateway_calls())
        + " gateway call(s). Waits before each retry: "
        + format_waits(gaps)
    )
    print(
        "  The run took at least those 600 ms: the engine slept on the real"
        " clock between attempts."
    )
    print("  State: " + state_to_json(state))
    print(
        "  Only the successful attempt's reservation was committed: "
        + state.receipt_id.or_else("none")
    )
    var status = checkpoint_status(store, "order-1001")
    print(
        "  Checkpoint for 'order-1001': "
        + status
        + " (a recovered failure leaves nothing behind)"
    )
    check(
        gateway_calls() == 3
        and state.receipt_id.or_else(String()) == "RCPT-ord-1001-3",
        "expected the third attempt to succeed with its own reservation",
    )
    # A wait never ends early, and a busy machine makes it longer (CI's macOS runner has
    # measured 300 for 200), so each wait is bounded from below, and from above only enough to
    # tell a doubling backoff from one that doesn't double.
    check(
        len(gaps) == 2
        and gaps[0] >= 200
        and gaps[0] < 400
        and gaps[1] >= 400
        and gaps[1] < 800,
        "expected 200 ms, then 400 ms",
    )
    check(
        took_ms >= 600, "expected the run to take at least the 600 ms of waits"
    )
    check(status == "none", "expected no checkpoint for a recovered run")

    # --- Scenario 2: rate limited until retries run out; the fallback learns why. ---

    print()
    print(
        "=== Scenario 2: rate limited (Retry-After: 30s) -- retry(2), same"
        " backoff, fallback '"
        + FALLBACK
        + "' ==="
    )
    new_gateway("rate_limited")
    graph = order_graph(backoff(2).with_fallback(FALLBACK))
    state = completed(
        graph.run(
            "order-1002", OrderState.new("ord-1002", 54.00, NEW_CARD), store
        )
    )
    gaps = waits()
    print(
        "  Retries exhausted after "
        + String(gateway_calls())
        + " gateway call(s). Waits: "
        + format_waits(gaps)
    )
    print(
        "  The 30 s hint replaced the computed delay, capped at the policy's 2"
        " s max."
    )
    print("  State: " + state_to_json(state))
    print(
        "  receipt_id is null and 'SendConfirmation' never ran (confirmed: "
        + ("true" if state.confirmed else "false")
        + "): the fallback ran on the state from before ChargePayment."
    )
    check(
        len(gaps) == 2
        and gaps[0] >= 2000
        and gaps[0] < 4000
        and gaps[1] >= 2000
        and gaps[1] < 4000,
        "expected the hint, capped at 2 s, twice",
    )
    check(
        state.payment_status == "manual_review"
        and not state.receipt_id
        and not state.confirmed,
        (
            "expected the manual-review fallback with the failed attempts'"
            " reservations rolled back"
        ),
    )
    check(
        state.review_note.or_else(String())
        == "ChargePayment failed (Transient) after 3 attempt(s): gateway"
        " unavailable (503); gateway asked to wait 30s",
        "expected the fallback to record the failure it was given",
    )

    # --- Scenario 3: a fatal error with no fallback. ---

    print()
    print(
        "=== Scenario 3: card declined -- retry(3), same backoff, no"
        " fallback ==="
    )
    new_gateway("none")
    graph = order_graph(backoff(3))
    var result = graph.run(
        "order-1003", OrderState.new("ord-1003", 899.00, EXPIRED_CARD), store
    )
    if not result.is_failed() or result.error.value().kind != NODE_FAILED:
        fail("expected a NodeFailed run, got " + describe(result))
    ref error = result.error.value()
    print(
        "  Failed: node '"
        + error.node
        + "' gave up after "
        + String(error.attempts)
        + " attempt(s) -- '"
        + error.message
        + "'. Retries made: "
        + String(gateway_calls() - 1)
        + "."
    )
    check(error.attempts == 1, "expected a single attempt for a fatal error")
    print("  A fatal error is never retried, so it never waits either.")
    check(gateway_calls() == 1, "expected exactly one gateway call")

    # --- Step 4: drop store instance #1. A brand-new one reads the failed checkpoint from disk.

    _ = store^
    print()
    print(
        "=== Step 4: reading the failed checkpoint back (store instance #2) ==="
    )
    var store_2 = SqliteCheckpointStore.open(db_path())
    var loaded = store_2.load("order-1003")
    if not loaded:
        fail("a failed checkpoint must have been saved")
    ref checkpoint = loaded.value().levels[0]
    print("  status:         " + checkpoint.status)
    print("  failed node:    " + checkpoint.suspended_node.or_else("none"))
    print("  resume from:    " + checkpoint.next_node.or_else("none"))
    print("  frozen state:   " + checkpoint.frozen_state)
    var metadata = checkpoint.metadata.copy().or_else(Dict[String, String]())
    var keys = List[String]()
    for key in metadata.keys():
        keys.append(key)
    sort(keys)
    for key in keys:
        print("  metadata." + key + ": " + metadata.get(key, String()))
    print(
        "  The frozen state is the last committed state (after ValidateOrder)."
        " receipt_id is null: the declined attempt's reservation never reached"
        " it."
    )
    check(checkpoint.status == "failed", "expected a failed checkpoint")
    check(
        checkpoint.suspended_node.or_else(String()) == "ChargePayment"
        and checkpoint.next_node.or_else(String()) == "ChargePayment",
        "expected the failed node as both suspended_node and next_node",
    )
    var frozen = parse_json(checkpoint.frozen_state)
    check(
        frozen.is_null(frozen.get(frozen.root, "receipt_id"))
        and frozen.string(frozen.get(frozen.root, "payment_status"))
        == "validated",
        (
            "expected the committed state from after ValidateOrder, with no"
            " receipt"
        ),
    )
    check(
        metadata.get("error", String()) == "card declined: expired"
        and metadata.get("error_kind", String()) == "fatal"
        and metadata.get("attempts", String()) == "1",
        "expected error, error_kind and attempts in the metadata",
    )

    # --- Step 5: fix the cause, then resume the failed checkpoint. ---

    print()
    print(
        "=== Step 5: the customer updates their card; the failed checkpoint is"
        " resumed (store instance #2) ==="
    )
    # A new gateway and a new graph, as a separate process would have.
    new_gateway("none")
    var resume_graph = order_graph(backoff(3))

    # Resuming a failed thread re-enters the node that failed, with the committed state plus the
    # signal's overrides. It isn't answering an interrupt boundary, so no decision is recorded;
    # the signal is just the carrier for the fix and who made it.
    var fix = HumanSignal.approve("support@shop.example").with_override(
        "card_token", NEW_CARD
    )
    var resumed = completed(resume_graph.resume("order-1003", fix, store_2))
    var validations = len(read_lines(validations_path()))
    print("  State: " + state_to_json(resumed))
    print(
        "  ChargePayment ran again ("
        + String(gateway_calls())
        + " gateway call), ValidateOrder did not ("
        + String(validations - 3)
        + " runs), and SendConfirmation completed the order."
    )
    # ValidateOrder ran once in each of scenarios 1-3, and not since.
    check(
        gateway_calls() == 1 and validations == 3,
        "expected the resume to re-enter ChargePayment only",
    )
    check(
        resumed.payment_status == "charged"
        and resumed.confirmed
        and resumed.card_token == NEW_CARD,
        "expected the order to complete on the new card",
    )

    var again = resume_graph.resume("order-1003", fix, store_2)
    if not again.is_failed() or again.error.value().kind != EXECUTION_ABORTED:
        fail("expected the second resume to be refused, got " + describe(again))
    var refusal = again.error.value().message
    print("  Resuming the same checkpoint again is refused: " + refusal)
    check(
        "already resumed" in refusal,
        "expected the refusal to say the checkpoint was already resumed",
    )
    check(
        gateway_calls() == 1, "a refused resume must not charge the card again"
    )

    # --- Step 6: a fallback that doesn't exist. ---

    print()
    print(
        "=== Step 6: a recovery policy is checked at compile(), not at"
        " runtime ==="
    )
    var misconfigured = StateGraph[OrderState]()
    misconfigured.add_fallible_node("ChargePayment", charge_payment)
    misconfigured.set_recovery_policy(
        "ChargePayment",
        RecoveryPolicy.retry(1).with_fallback("QueueForManualReveiw"),
    )
    var message = String()
    try:
        _ = misconfigured.compile()
    except e:
        message = String(e)
    if not message:
        fail("expected the misspelled fallback to be rejected")
    print("  Rejected: " + message)
    check(
        "does not exist" in message,
        "expected the misspelled fallback to be named as missing",
    )

    # Leave no state behind for the next run.
    _ = store_2^
    remove_work_dir()

    print()
    print(
        "=== Done: retries backed off, a rate limit's hint set the wait, the"
        " fallback knew why, and a fatal failure was resumed once its cause was"
        " fixed. ==="
    )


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
