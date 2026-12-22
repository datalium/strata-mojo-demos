"""The loop circuit breaker: STRATA-SPEC-004's max node hops (`design/24-Loop-Circuit-Breaker.md`).

A meeting-scheduling agent: `ProposeSlot` -> `CheckCalendars` -> back to `ProposeSlot` while
someone is busy, else `SendInvite`. The back edge is guarded, so `compile()` accepts the graph:
validation is structural and can't know whether the guard ever turns false. With an attendee who
is on leave all week it never does, and the agent re-plans forever. In a real agent every pass is
an LLM call.

`compile_with(CompileOptions().with_max_node_hops(12))` caps every thread at 12 node starts:

1. A meeting that can be booked converges in 7 hops and never notices the limit.
2. One that can't is refused before hop 13: `HopLimitExceeded`, a `failed` checkpoint with
   `error_kind` `hop_limit`, and the count in its metadata as `strata.hops`.
3. A retry isn't a hop: a flaky calendar API doubles `CheckCalendars`' handler calls, not the
   hops. With a limit of N the N-th node runs, and only the node that would be N+1 is refused.
4. The count survives interrupts: with an organizer reviewing every proposal, each freeze and
   resume (by a freshly built graph, as another process would) carries `strata.hops` forward, and
   the thread trips at exactly the hop a run without interrupts does.
5. `RunOptions.with_max_node_hops` replaces the limit for one run: resuming the tripped thread
   as it is trips again, an operator who fixes the attendee list lets it go on with a higher
   limit for that resume, a test runs with a tighter one, and a graph compiled with no limit
   gets one for a run.

Everything is deterministic: the calendars are a lookup and the agent proposes slots in order.
Handlers can't capture in Mojo 1.3, so the nodes count their calls in a file, and whether the
calendar API is flaky is a file too.
"""

from std.os import getenv, listdir, makedirs, remove, rmdir
from std.os.path import exists
from std.sys import exit, stderr

from strata import (
    EXECUTION_ABORTED,
    HOP_LIMIT_EXCEEDED,
    STATUS_FAILED,
    Checkpoint,
    CompileOptions,
    CompiledGraph,
    GraphExecutionResult,
    HumanSignal,
    InMemoryCheckpointStore,
    NodeContext,
    NodeError,
    RecoveryPolicy,
    RunOptions,
    StateGraph,
    parse_json,
)


def slots() -> List[String]:
    """The slots the agent proposes, in order."""
    return ["Mon 09:00", "Mon 14:00", "Tue 10:00", "Tue 15:00", "Wed 11:00"]


def busy_slots(attendee: String) -> List[String]:
    """The calendars: Ravi is busy on Monday, Dana is on leave all week."""
    if attendee == "Ravi":
        return ["Mon 09:00", "Mon 14:00"]
    if attendee == "Dana":
        return slots()
    return []


@fieldwise_init
struct Meeting(Copyable, Defaultable):
    """A resume reads the frozen state back into a default one, so the type is `Defaultable`.
    """

    var title: String
    var attendees: List[String]
    var proposals: Int
    var slot: Optional[String]
    var conflicts: List[String]
    var tried: List[String]
    var invite: Optional[String]

    def __init__(out self):
        self = Self(String(), [], 0, None, [], [], None)

    @staticmethod
    def new(title: String, attendees: List[String]) -> Self:
        return Self(title, attendees.copy(), 0, None, [], [], None)


# --- Handler calls, one line each in a file: the nodes can't capture a counter. A retry's line
# is marked, as it is a handler call but not a node start.


def calls_path() -> String:
    return work_dir() + "/calls.txt"


def flaky_path() -> String:
    """There while the calendar API fails the first attempt of every check."""
    return work_dir() + "/flaky-calendar"


def work_dir() -> String:
    """Under the temp dir (`$TMPDIR`, else `/tmp`). Deleted at the start and the end of a run.
    """
    return getenv("TMPDIR", "/tmp").rstrip("/") + "/strata-demo-16-hops"


def ran(node: String, first_attempt: Bool = True) raises:
    var text = String()
    if exists(calls_path()):
        with open(calls_path(), "r") as f:
            text = f.read()
    with open(calls_path(), "w") as f:
        f.write(text + node + ("" if first_attempt else " retry") + "\n")


def calls_reset() raises:
    if exists(calls_path()):
        remove(calls_path())


def calls() raises -> List[String]:
    var out = List[String]()
    if exists(calls_path()):
        with open(calls_path(), "r") as f:
            for line in f.read().splitlines():
                if line:
                    out.append(String(line))
    return out^


def calls_of(node: String) raises -> Int:
    """`node`'s handler calls, retries included."""
    var count = 0
    for line in calls():
        if line == node or line == node + " retry":
            count += 1
    return count


def started() raises -> Int:
    """Node starts: handler calls that weren't retries."""
    var count = 0
    for line in calls():
        if not line.endswith(" retry"):
            count += 1
    return count


def handler_calls() raises -> Int:
    return len(calls())


def calls_text() raises -> String:
    return (
        "ProposeSlot "
        + String(calls_of("ProposeSlot"))
        + ", CheckCalendars "
        + String(calls_of("CheckCalendars"))
        + ", SendInvite "
        + String(calls_of("SendInvite"))
    )


# --- The graph.


def propose_slot(var meeting: Meeting) raises -> Meeting:
    ran("ProposeSlot")
    var all = slots()
    meeting.slot = all[meeting.proposals % len(all)]
    meeting.proposals += 1
    return meeting^


def check_calendars(
    var meeting: Meeting, ctx: NodeContext
) raises NodeError -> Meeting:
    var flaky: Bool
    try:
        # A retry is a handler call, not a node start.
        ran("CheckCalendars", ctx.attempt() == 1)
        flaky = exists(flaky_path())
    except e:
        raise NodeError.fatal("the demo's call log is broken: " + String(e))
    if flaky and ctx.attempt() == 1:
        raise NodeError.transient("calendar API returned 503")
    var slot = meeting.slot.or_else(String())
    var busy = List[String]()
    for attendee in meeting.attendees:
        if slot in busy_slots(attendee):
            busy.append(attendee)
    if len(busy) == 0:
        meeting.tried.append(slot + " free")
    else:
        meeting.tried.append(slot + " " + ", ".join(busy) + " busy")
    meeting.conflicts = busy^
    return meeting^


def send_invite(var meeting: Meeting) raises -> Meeting:
    ran("SendInvite")
    meeting.invite = (
        "'"
        + meeting.title
        + "' "
        + meeting.slot.or_else("-")
        + " for "
        + ", ".join(meeting.attendees)
    )
    return meeting^


def someone_busy(meeting: Meeting) -> Bool:
    return len(meeting.conflicts) > 0


def build(
    options: CompileOptions,
    organizer_reviews: Bool,
    flaky_calendar: Bool = False,
) raises -> CompiledGraph[Meeting]:
    """The scheduling graph. `organizer_reviews` puts an interrupt boundary on `ProposeSlot`;
    `flaky_calendar` makes the calendar API fail the first attempt of every check, which
    `CheckCalendars`' `retry(1)` absorbs."""
    if flaky_calendar:
        with open(flaky_path(), "w") as f:
            f.write("503\n")
    elif exists(flaky_path()):
        remove(flaky_path())
    var graph = StateGraph[Meeting]()
    graph.add_node("ProposeSlot", propose_slot)
    graph.add_fallible_node("CheckCalendars", check_calendars)
    graph.set_recovery_policy("CheckCalendars", RecoveryPolicy.retry(1))
    graph.add_node("SendInvite", send_invite)
    graph.add_edge("ProposeSlot", "CheckCalendars")
    graph.add_conditional_edge("CheckCalendars", "ProposeSlot", someone_busy)
    graph.add_edge("CheckCalendars", "SendInvite")
    if organizer_reviews:
        graph.add_interrupt_boundary("ProposeSlot")
    return graph.compile_with(options)


def limit(hops: Int) -> CompileOptions:
    return CompileOptions().with_max_node_hops(hops)


# --- The scenarios.


def main() raises:
    remove_work_dir()
    makedirs(work_dir(), exist_ok=True)
    var store = InMemoryCheckpointStore()
    var can_book = Meeting.new("Q4 planning", ["Alice", "Ravi"])
    var cannot_book = Meeting.new("Offsite", ["Alice", "Bob", "Dana"])
    print(
        "Calendars: Ravi is busy "
        + " and ".join(busy_slots("Ravi"))
        + "; Dana is on leave all week."
    )
    print(
        "The agent proposes, in order: "
        + ", ".join(slots())
        + ", then starts over."
    )

    # --- Scenario 1: a meeting that can be booked converges under the limit.

    print()
    print(
        "=== Scenario 1: Alice + Ravi -- the loop converges, the limit is never"
        " reached ==="
    )
    calls_reset()
    var graph = build(limit(12), False)
    var booked = completed(graph.run("mtg-1", can_book.copy(), store))
    print(
        "  Compiled with max_node_hops = "
        + optional_int(graph.max_node_hops())
        + "."
    )
    print("  Tried: " + " | ".join(booked.tried))
    print(
        "  Nodes started: "
        + String(started())
        + " ("
        + calls_text()
        + "). Invite: "
        + booked.invite.or_else("none")
    )
    check(
        graph.max_node_hops() and graph.max_node_hops().value() == 12,
        "expected the compiled limit on the graph",
    )
    check(
        started() == 7,
        "expected 7 hops: three proposals, three checks, one invite",
    )

    # --- Scenario 2: a meeting that can't be booked is stopped before hop 13.

    print()
    print(
        "=== Scenario 2: Alice + Bob + Dana -- the agent re-plans until the"
        " breaker trips ==="
    )
    calls_reset()
    var stuck_graph = build(limit(12), False)
    var result = stuck_graph.run("mtg-2", cannot_book.copy(), store)
    var caught_as_failed = result.is_failed()
    var tripped = trip(store, "mtg-2", result)
    var checkpoint = latest(store, "mtg-2")
    print(
        "  HopLimitExceeded: node '"
        + tripped.node
        + "', hops "
        + String(tripped.hops)
        + ", limit "
        + String(tripped.limit)
    )
    print("  Message: " + tripped.message)
    print(
        "  It is a StrataError inside a failed result, so code that handles"
        " failure catches it: "
        + String(caught_as_failed)
    )
    print(
        "  Nodes started: "
        + String(started())
        + " ("
        + calls_text()
        + ") -- the 13th never ran."
    )
    print_checkpoint(checkpoint)
    check(caught_as_failed, "expected the trip to be a failed result")
    check(
        tripped.is_at("ProposeSlot", 12, 12),
        "expected the trip before the 7th proposal",
    )
    check(
        tripped.message
        == "hop limit of 12 reached: node 'ProposeSlot' would be hop 13",
        "expected the engine's message",
    )
    check(
        calls_of("ProposeSlot") == 6
        and calls_of("CheckCalendars") == 6
        and calls_of("SendInvite") == 0,
        "expected 12 nodes to run",
    )
    ref top = checkpoint.levels[0]
    check(
        top.status == STATUS_FAILED
        and top.suspended_node.or_else(String()) == "ProposeSlot"
        and top.next_node.or_else(String()) == "ProposeSlot",
        "expected a failed checkpoint at the refused node",
    )
    check(
        meta(checkpoint, "error_kind").or_else(String()) == "hop_limit",
        "expected error_kind hop_limit",
    )
    check(
        meta(checkpoint, "strata.hops").or_else(String()) == "12",
        "expected strata.hops = 12",
    )
    check(
        not meta(checkpoint, "attempts"),
        "expected no attempts: nothing was attempted",
    )
    check(
        frozen_proposals(checkpoint) == 6,
        "expected the last committed state, six proposals",
    )
    var stuck_started = started()

    # --- Scenario 3: retries are not hops.

    print()
    print(
        "=== Scenario 3: the calendar API fails once per check -- retry(1) on"
        " CheckCalendars ==="
    )
    calls_reset()
    _ = completed(
        build(limit(7), False, flaky_calendar=True).run(
            "mtg-3", can_book.copy(), store
        )
    )
    print(
        "  max_node_hops = 7: completed. Handler calls: "
        + String(handler_calls())
        + " ("
        + calls_text()
        + "); nodes started: "
        + String(started())
        + "."
    )
    check(
        calls_of("CheckCalendars") == 6
        and started() == 7
        and handler_calls() == 10,
        "expected 6 calendar attempts inside 7 hops",
    )
    calls_reset()
    result = build(limit(6), False, flaky_calendar=True).run(
        "mtg-3b", can_book.copy(), store
    )
    tripped = trip(store, "mtg-3b", result)
    print("  max_node_hops = 6: " + tripped.message)
    print(
        "  With a limit of N the N-th node runs; only the node that would be"
        " N+1 is refused."
    )
    check(
        tripped.is_at("SendInvite", 6, 6) and started() == 6,
        "expected the trip at the invite, hop 7",
    )

    # --- Scenario 4: the count survives interrupts and resumes.

    print()
    print(
        "=== Scenario 4: the organizer reviews every proposal -- an interrupt"
        " boundary inside the loop ==="
    )
    calls_reset()
    result = build(limit(12), True).run("mtg-4", cannot_book.copy(), store)
    var hops_at_each_freeze = List[String]()
    while result.is_interrupted():
        check(len(hops_at_each_freeze) < 20, "expected the loop to trip")
        var round = len(hops_at_each_freeze)
        var hops = meta(latest(store, "mtg-4"), "strata.hops").or_else("none")
        var label = String("run") if round == 0 else "resume " + String(round)
        ref frozen = result.state.value()
        print(
            "  "
            + pad(label, 9)
            + " -> Interrupted after "
            + result.interruption.value().suspended_node
            + " (proposal "
            + String(frozen.proposals)
            + ": "
            + frozen.slot.or_else("-")
            + "), strata.hops = "
            + hops
        )
        hops_at_each_freeze.append(hops)

        # A graph built from scratch, as another process would: the count comes from the
        # checkpoint.
        result = build(limit(12), True).resume(
            "mtg-4", HumanSignal.approve("organizer"), store
        )
    tripped = trip(store, "mtg-4", result)
    print(
        "  resume "
        + pad(String(len(hops_at_each_freeze)), 2)
        + " -> "
        + tripped.message
    )
    print(
        "  Nodes started across "
        + String(len(hops_at_each_freeze) + 1)
        + " runs: "
        + String(started())
        + " ("
        + calls_text()
        + ") -- the same trip as scenario 2."
    )
    check(
        hops_at_each_freeze
        == [
            String("1"),
            String("3"),
            String("5"),
            String("7"),
            String("9"),
            String("11"),
        ],
        "expected strata.hops to carry on across every freeze",
    )
    check(
        tripped.is_at("ProposeSlot", 12, 12),
        "expected the same trip as an uninterrupted run",
    )
    check(
        calls_of("ProposeSlot") == 6 and calls_of("CheckCalendars") == 6,
        "expected the same 12 nodes as an uninterrupted run",
    )

    # --- Scenario 5: RunOptions.with_max_node_hops replaces the limit for one run.

    print()
    print(
        "=== Scenario 5: RunOptions.with_max_node_hops -- one run's limit,"
        " higher or lower ==="
    )
    calls_reset()
    result = stuck_graph.resume(
        "mtg-2", HumanSignal.approve("ops-oncall"), store
    )
    tripped = trip(store, "mtg-2", result)
    print(
        "  Resuming scenario 2's thread as it is: "
        + tripped.message
        + " (nodes run: "
        + String(started())
        + ")"
    )
    check(
        started() == 0 and tripped.is_at("ProposeSlot", 12, 12),
        "expected the resume to trip again before running anything",
    )

    # The operator drops Dana from the invite and gives the thread room to finish.
    var fixed_up = HumanSignal.approve("ops-oncall").with_json_override(
        "attendees", '["Alice","Bob"]'
    )
    booked = completed(
        stuck_graph.resume_with(
            "mtg-2", fixed_up, store, RunOptions().with_max_node_hops(20)
        )
    )
    print(
        "  Resumed with attendees = [Alice, Bob] and"
        " RunOptions().with_max_node_hops(20):"
    )
    print(
        "    nodes run: "
        + String(started())
        + " (hops 13-15, counted on from the stored 12). Invite: "
        + booked.invite.or_else("none")
    )
    check(
        started() == 3 and Bool(booked.invite),
        "expected propose, check, invite",
    )
    check(
        stuck_started == 12,
        "expected scenario 2's 12 node starts before the resumes",
    )

    result = build(limit(12), False).run_with(
        "mtg-5", can_book.copy(), store, RunOptions().with_max_node_hops(5)
    )
    tripped = trip(store, "mtg-5", result)
    print(
        "  A test runs the bookable meeting with"
        " RunOptions().with_max_node_hops(5): "
        + tripped.message
    )
    check(
        tripped.is_at("CheckCalendars", 5, 5),
        "expected a lower per-run limit to replace the compiled one",
    )

    var uncapped = build(CompileOptions(), False)
    result = uncapped.run_with(
        "mtg-6", cannot_book.copy(), store, RunOptions().with_max_node_hops(4)
    )
    tripped = trip(store, "mtg-6", result)
    print(
        "  A graph compiled with no limit (max_node_hops = "
        + optional_int(uncapped.max_node_hops())
        + ") gets one for a run: "
        + tripped.message
    )
    check(
        not uncapped.max_node_hops() and tripped.is_at("ProposeSlot", 4, 4),
        "expected the per-run limit to apply to an uncapped graph",
    )

    # --- A limit below 1 is refused, at compile time and per run.

    print()
    print(
        "=== Step 6: a limit below 1 is refused, by compile_with and by"
        " run_with ==="
    )
    try:
        _ = build(limit(0), False)
        fail("expected max_node_hops = 0 to be refused")
    except e:
        print("  compile_with raised: " + String(e))
        check(
            String(e) == "max_node_hops must be at least 1",
            "expected the compile-time refusal",
        )
    var refused = uncapped.run_with(
        "mtg-7", cannot_book.copy(), store, RunOptions().with_max_node_hops(0)
    )
    if (
        not refused.is_failed()
        or refused.error.value().kind != EXECUTION_ABORTED
    ):
        fail("expected a per-run limit of 0 to be refused")
    var refusal = refused.error.value().message
    print(
        "  run_with failed, ExecutionAborted: " + refusal + "; nothing written"
    )
    check(
        refusal == "a run's max_node_hops must be at least 1",
        "expected the per-run refusal",
    )
    check(
        not store.load("mtg-7"),
        "expected the refused run to write nothing",
    )

    print()
    print(
        "=== Done: the breaker stopped a loop that never converged, counted"
        " through retries and interrupts, and let one run go further. ==="
    )
    remove_work_dir()


# --- Helpers.


@fieldwise_init
struct Trip(Copyable):
    """A hop-limit trip, with the message the engine wrote on its checkpoint."""

    var node: String
    var hops: Int
    var limit: Int
    var message: String

    def is_at(self, node: String, hops: Int, limit: Int) -> Bool:
        return self.node == node and self.hops == hops and self.limit == limit


def trip(
    store: InMemoryCheckpointStore,
    thread: String,
    result: GraphExecutionResult[Meeting],
) raises -> Trip:
    """Expects `result` to be the breaker tripping on `thread`, and checks the checkpoint the
    engine wrote for it against the error's fields."""
    if not result.is_failed():
        fail(thread + ": expected HopLimitExceeded")
    ref error = result.error.value()
    if error.kind != HOP_LIMIT_EXCEEDED:
        fail(thread + ": expected HopLimitExceeded, got " + String(error))
    var checkpoint = latest(store, thread)
    var message = meta(checkpoint, "error").or_else(String())
    check(
        message
        == "hop limit of "
        + String(error.limit)
        + " reached: node '"
        + error.node
        + "' would be hop "
        + String(error.hops + 1),
        "expected the checkpoint's error to describe the trip",
    )
    check(
        meta(checkpoint, "error_kind").or_else(String()) == "hop_limit"
        and meta(checkpoint, "strata.hops").or_else(String())
        == String(error.hops),
        "expected a hop_limit checkpoint carrying the count",
    )
    check(
        message == error.message,
        "expected the error's own message on the checkpoint",
    )
    return Trip(error.node, error.hops, error.limit, message)


def completed(result: GraphExecutionResult[Meeting]) raises -> Meeting:
    if not result.is_completed():
        if result.is_failed():
            fail("expected Completed, got " + String(result.error.value()))
        fail("expected Completed")
    return result.state.value().copy()


def latest(store: InMemoryCheckpointStore, thread: String) raises -> Checkpoint:
    var checkpoint = store.load(thread)
    if not checkpoint:
        fail("expected a checkpoint for " + thread)
    return checkpoint.value().copy()


def meta(checkpoint: Checkpoint, key: String) -> Optional[String]:
    ref metadata = checkpoint.levels[0].metadata
    if not metadata or key not in metadata.value():
        return None
    return metadata.value().get(key, String())


def frozen_proposals(checkpoint: Checkpoint) raises -> Int:
    var doc = parse_json(checkpoint.levels[0].frozen_state)
    return doc.int(doc.get(doc.root, "proposals"))


def print_checkpoint(checkpoint: Checkpoint) raises:
    ref top = checkpoint.levels[0]
    var entries = List[String]()
    if top.metadata:
        for entry in top.metadata.value().items():
            entries.append(entry.key + " = " + entry.value)
    sort(entries)
    print(
        "  Checkpoint: "
        + top.status
        + " at "
        + top.next_node.or_else("-")
        + ", "
        + String(frozen_proposals(checkpoint))
        + " proposals in the frozen state"
    )
    print("    metadata { " + ", ".join(entries) + " }")


def optional_int(value: Optional[Int]) -> String:
    return String(value.value()) if value else "None"


def pad(text: String, width: Int) -> String:
    return text + " " * max(width - text.byte_length(), 0)


def remove_work_dir() raises:
    if not exists(work_dir()):
        return
    for name in listdir(work_dir()):
        remove(work_dir() + "/" + name)
    rmdir(work_dir())


def check(ok: Bool, what: String):
    """Exits with code 1 when a claim the demo makes turns out false."""
    if not ok:
        fail(what)


def fail(what: String):
    print("check failed: " + what, file=stderr)
    exit(1)
