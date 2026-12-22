"""Graph identity (`design/31-Graph-Identity.md`): deploying a new version of a graph while threads
the old one wrote are still waiting.

A shop's returns process: `Inspect` -> `Approve` (a manager's sign-off) -> `Refund`. Returns wait
at `Approve` for days, so when version 2 ships, some threads version 1 wrote are still suspended
in the store. Version 2 renames a state field (`amount` -> `refund_amount`), adds two
(`refund_method`, `restocked`), renames a node (`Refund` -> `IssueRefund`) and adds a node after
it (`Restock`).

A graph compiled with `CompileOptions().with_graph_id(...)` / `with_graph_version(...)` writes
that identity on every checkpoint, and refuses a thread another graph or another version wrote,
before writing anything, unless its `with_migration(...)` adopts it. Everything runs against one
SQLite file, read back through the store's query API (`list_threads`, `get_log`), whose
`list_threads` filters on the file's `graph_id` / `graph_version` columns.

A migration can't capture in Mojo 1.3, so it records the threads it adopted in a file next to the
database, where the twins push them onto a shared list.
"""

from std.os import getenv, makedirs, remove
from std.os.path import exists
from std.sys import exit, stderr

from strata import (
    EXECUTION_ABORTED,
    MAX_PAGE_SIZE,
    THREAD_INTERRUPTED,
    Checkpoint,
    CompileOptions,
    CompiledGraph,
    GraphExecutionResult,
    HumanSignal,
    SqliteCheckpointStore,
    StateGraph,
    ThreadQuery,
    json_string,
    json_text,
    parse_json,
)


@fieldwise_init
struct ReturnV1(Copyable, Defaultable):
    """Version 1's state."""

    var return_id: String
    var amount: Int
    var inspected: Bool
    var refunded: Bool
    var log: List[String]

    def __init__(out self):
        self = Self(String(), 0, False, False, [])

    @staticmethod
    def new(return_id: String, amount: Int) -> Self:
        return Self(return_id, amount, False, False, [])


@fieldwise_init
struct ReturnV2(Copyable, Defaultable):
    """Version 2's state: `amount` is now `refund_amount`, and `refund_method` and `restocked`
    are new."""

    var return_id: String
    var refund_amount: Int
    var refund_method: String
    var inspected: Bool
    var refunded: Bool
    var restocked: Bool
    var log: List[String]

    def __init__(out self):
        self = Self(String(), 0, String(), False, False, False, [])

    @staticmethod
    def new(return_id: String, amount: Int) -> Self:
        return Self(
            return_id, amount, "original-payment", False, False, False, []
        )


# --- Version 1 ---


def inspect_v1(var r: ReturnV1) -> ReturnV1:
    r.inspected = True
    r.log.append("inspected")
    return r^


def approve_v1(var r: ReturnV1) -> ReturnV1:
    r.log.append("sent for approval")
    return r^


def refund(var r: ReturnV1) -> ReturnV1:
    r.refunded = True
    r.log.append("refunded $" + String(r.amount))
    return r^


def returns_v1() -> StateGraph[ReturnV1]:
    var graph = StateGraph[ReturnV1]()
    graph.add_node("Inspect", inspect_v1)
    graph.add_node("Approve", approve_v1)
    graph.add_interrupt_boundary("Approve")
    graph.add_node("Refund", refund)
    graph.add_edge("Inspect", "Approve")
    graph.add_edge("Approve", "Refund")
    return graph^


# --- Version 2 ---


def inspect_v2(var r: ReturnV2) -> ReturnV2:
    r.inspected = True
    r.log.append("inspected")
    return r^


def approve_v2(var r: ReturnV2) -> ReturnV2:
    r.log.append("sent for approval")
    return r^


def issue_refund(var r: ReturnV2) -> ReturnV2:
    r.refunded = True
    r.log.append(
        "refunded $" + String(r.refund_amount) + " to " + r.refund_method
    )
    return r^


def restock(var r: ReturnV2) -> ReturnV2:
    r.restocked = True
    r.log.append("restocked")
    return r^


def returns_v2() -> StateGraph[ReturnV2]:
    var graph = StateGraph[ReturnV2]()
    graph.add_node("Inspect", inspect_v2)
    graph.add_node("Approve", approve_v2)
    graph.add_interrupt_boundary("Approve")
    graph.add_node("IssueRefund", issue_refund)
    graph.add_node("Restock", restock)
    graph.add_edge("Inspect", "Approve")
    graph.add_edge("Approve", "IssueRefund")
    graph.add_edge("IssueRefund", "Restock")
    return graph^


def named(id: String, version: String) -> CompileOptions:
    return CompileOptions().with_graph_id(id).with_graph_version(version)


def from_version_1(var checkpoint: Checkpoint) raises -> Optional[Checkpoint]:
    """Version 2's migration. It sees the level as stored; anything but version 1 is refused
    (None)."""
    ref level = checkpoint.levels[0]
    if not level.graph or level.graph.value().version.or_else("") != "1":
        return None
    append_line(migrations_path(), level.thread_id)
    level.frozen_state = reshaped(level.frozen_state)
    if level.next_node and level.next_node.value() == "Refund":
        level.next_node = String("IssueRefund")
    return checkpoint^


def reshaped(frozen_state: String) raises -> String:
    """Version 1's state JSON as version 2's: `amount` renamed `refund_amount`, in its place, and
    `refund_method` and `restocked` added after the rest."""
    var doc = parse_json(frozen_state)
    var out = String("{")
    for i in range(doc.len(doc.root)):
        var key = doc.key(doc.root, i)
        if key == "amount":
            key = "refund_amount"
        out += json_string(key) + ":" + json_text(doc, doc.item(doc.root, i))
        out += ","
    out += '"refund_method":"original-payment","restocked":false}'
    return out^


# --- The demo's working directory: the database, and the threads the migration adopted.


def work_dir() -> String:
    """Under the temp dir (`$TMPDIR`, else `/tmp`)."""
    return getenv("TMPDIR", "/tmp").rstrip("/") + "/strata-demo-22-identity"


def db_path() -> String:
    return work_dir() + "/returns.db"


def migrations_path() -> String:
    return work_dir() + "/migrated.txt"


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


def main() raises:
    # The file is deleted first so every run starts from an empty one, and left behind for
    # inspection.
    makedirs(work_dir(), exist_ok=True)
    for suffix in ["", "-wal", "-shm", "-journal"]:
        if exists(db_path() + suffix):
            remove(db_path() + suffix)
    if exists(migrations_path()):
        remove(migrations_path())

    var approve = HumanSignal.approve("manager-ines")
    var v1 = returns_v1().compile_with(named("returns", "1"))
    var v2 = returns_v2().compile_with(named("returns", "2"))

    # --- Step 1: version 1 is live. Two returns wait for a manager. ---

    step("Step 1: version 1 is deployed; two returns wait for approval", True)
    var store = SqliteCheckpointStore.open(db_path())
    var ids = List[String]()
    ids.append("R-1")
    ids.append("R-2")
    var amounts = List[Int]()
    amounts.append(120)
    amounts.append(75)
    for i in range(len(ids)):
        ref id = ids[i]
        var result = v1.run(id, ReturnV1.new(id, amounts[i]), store)
        check(
            result.is_interrupted()
            and result.interruption.value().suspended_node == "Approve",
            id + " should wait at Approve",
        )
        print(
            "  "
            + id
            + " ($"
            + String(amounts[i])
            + ") waits at Approve, written by "
            + written_by(load(store, id))
        )
    _ = store^

    # --- Step 2: version 2 ships, with no migration. It runs new returns and refuses old ones.

    step("Step 2: version 2 is deployed, with no migration")
    store = SqliteCheckpointStore.open(db_path())
    var fresh = v2.run("R-3", ReturnV2.new("R-3", 40), store)
    check(fresh.is_interrupted(), "R-3 should wait at Approve")
    print(
        "  R-3 ($40) is new: version 2 runs it, and it waits at Approve,"
        " written by "
        + written_by(load(store, "R-3"))
    )
    print_threads(store)

    var before = rows(store)
    var refused = refusal(v2.resume("R-1", approve, store))
    print("  Version 2 resumes R-1: " + refused)
    check(
        refused
        == "thread 'R-1' was written by graph 'returns' version 1, not version"
        " 2, and this graph has no migration",
        "version 2 should refuse a version 1 thread",
    )
    var after = rows(store)
    print(
        "  Checkpoint rows before and after: "
        + String(before)
        + " and "
        + String(after)
        + ". R-1 still waits, resumable by version 1."
    )
    check(after == before, "a refused resume should write nothing")

    # `owns` is the cheap pre-check a worker can make before resuming anything.
    var r1 = load(store, "R-1")
    var r3 = load(store, "R-3")
    print(
        "  v2.owns(R-1): "
        + yes_no(v2.owns(r1))
        + ", v2.owns(R-3): "
        + yes_no(v2.owns(r3))
    )
    check(
        not v2.owns(r1) and v2.owns(r3),
        "v2 should own its own version's threads only",
    )
    _ = store^

    # --- Step 3: another graph, even with the same node names and state, is refused. ---

    step("Step 3: a different graph can't take a returns thread")
    store = SqliteCheckpointStore.open(db_path())
    before = rows(store)

    # Same builder, same nodes, same state type: only the identity differs.
    var exchanges = returns_v1().compile_with(named("exchanges", "1"))
    var other = refusal(exchanges.resume("R-1", approve, store))
    print("  'exchanges' resumes R-1:      " + other)
    check(
        other
        == "thread 'R-1' was written by graph 'returns' version 1, not"
        " 'exchanges' version 1",
        "another id should be refused",
    )

    var unnamed = returns_v1().compile()
    var anonymous = refusal(unnamed.resume("R-1", approve, store))
    print("  An unnamed graph resumes R-1: " + anonymous)
    check(
        anonymous.endswith("and this graph has no identity"),
        "a graph without an identity should be refused",
    )

    var end = refusal(exchanges.end("R-1", store))
    print("  'exchanges' ends R-1:         " + end)
    check(end == other, "an end should be refused like a resume")
    check(rows(store) == before, "refusals should write nothing")
    _ = store^

    # --- Step 4: which threads still need version 1? Drain them with version 1. ---

    step("Step 4: the query port lists each version's waiting threads")
    store = SqliteCheckpointStore.open(db_path())
    var v1_waiting = waiting(store, "1")
    var v2_waiting = waiting(store, "2")
    print("  returns version 1, interrupted: " + joined(v1_waiting, ", "))
    print("  returns version 2, interrupted: " + joined(v2_waiting, ", "))
    check(
        joined(v1_waiting, ",") == "R-1,R-2"
        and joined(v2_waiting, ",") == "R-3",
        "unexpected listing by version",
    )

    # Version 1 stays deployed beside version 2 for a while. A dispatcher picks the runner by the
    # identity stored on the thread's latest checkpoint.
    var latest = store.load_latest("R-1")
    if not latest:
        fail("R-1 should exist")
    ref stored = latest.value().checkpoint.levels[0].graph
    var version = String()
    if stored:
        version = stored.value().version.or_else(String())
    print(
        "  R-1 was written by version " + version + ", so it goes to version 1:"
    )
    check(version == "1", "R-1 should be a version 1 thread")
    var refunded = completed(v1.resume("R-1", approve, store), "R-1")
    print("    completed: " + joined(refunded.log, " / "))
    check(refunded.refunded, "version 1 should refund R-1")
    _ = store^

    # --- Step 5: version 2 gets a migration, and adopts the last version 1 thread. ---

    step(
        "Step 5: version 2 is redeployed with a migration for version 1 threads"
    )
    var v2_migrating = returns_v2().compile_with(
        named("returns", "2").with_migration(from_version_1)
    )
    store = SqliteCheckpointStore.open(db_path())
    var r2 = load(store, "R-2")
    print(
        "  v2.owns(R-2) without the migration: "
        + yes_no(v2.owns(r2))
        + "; with it: "
        + yes_no(v2_migrating.owns(r2))
    )
    check(
        not v2.owns(r2) and v2_migrating.owns(r2),
        "a graph with a migration should own other versions of its id",
    )

    var state = completed(v2_migrating.resume("R-2", approve, store), "R-2")
    print("  Version 2 resumes R-2: completed: " + joined(state.log, " / "))
    check(
        joined(read_lines(migrations_path()), ",") == "R-2",
        "the migration should run once, for R-2",
    )
    check(
        state.refund_amount == 75
        and state.refund_method == "original-payment"
        and state.refunded
        and state.restocked,
        (
            "R-2 should be refunded and restocked by version 2, with its amount"
            " carried over"
        ),
    )

    # Version 2's own threads need no migration.
    var own = completed(v2_migrating.resume("R-3", approve, store), "R-3")
    check(own.restocked, "R-3 should complete")
    check(
        len(read_lines(migrations_path())) == 1,
        "a version 2 thread should not be migrated",
    )

    print(
        "  R-2's log (get_log): the resume stamp carries the migrated identity,"
        " state and next node:"
    )
    var log = store.get_log("R-2", None, MAX_PAGE_SIZE).entries.copy()
    for entry in log:
        ref level = entry.checkpoint.levels[0]
        var next = level.next_node.or_else("-")
        print(
            "    #"
            + String(entry.sequence)
            + " graph_version "
            + version_of(entry.checkpoint)
            + "  next_node "
            + next
            + " " * max(1, 12 - next.byte_length())
            + " frozen_state "
            + level.frozen_state
        )
    check(
        len(log) == 2
        and version_of(log[0].checkpoint) == "1"
        and version_of(log[1].checkpoint) == "2",
        "the stamp should record version 2",
    )
    var stamp = parse_json(log[1].checkpoint.levels[0].frozen_state)
    check(
        log[1].checkpoint.levels[0].next_node.or_else(String()) == "IssueRefund"
        and stamp.int(stamp.get(stamp.root, "refund_amount")) == 75
        and stamp.find(stamp.root, "amount") < 0,
        "the stamp should be the migrated checkpoint",
    )

    v1_waiting = waiting(store, "1")
    print(
        "  returns version 1, interrupted: "
        + (
            "none: version 1 can be retired" if len(v1_waiting)
            == 0 else joined(v1_waiting, ", ")
        )
    )
    check(len(v1_waiting) == 0, "no version 1 thread should be left waiting")
    _ = store^

    step("Done: what the file holds now")
    print_threads(SqliteCheckpointStore.open(db_path()))


# --- Helpers ---


def load(store: SqliteCheckpointStore, thread: String) raises -> Checkpoint:
    var checkpoint = store.load(thread)
    if not checkpoint:
        fail("expected a checkpoint for " + thread)
    return checkpoint.value().copy()


def written_by(checkpoint: Checkpoint) -> String:
    ref graph = checkpoint.levels[0].graph
    if not graph:
        return "no graph"
    return String(graph.value())


def version_of(checkpoint: Checkpoint) -> String:
    ref graph = checkpoint.levels[0].graph
    if not graph:
        return "-"
    return graph.value().version.or_else("-")


def waiting(
    store: SqliteCheckpointStore, version: String
) raises -> List[String]:
    """The interrupted threads `returns` version `version` wrote, by the `graph_id` /
    `graph_version` columns of the file's head table."""
    var states = List[String]()
    states.append(THREAD_INTERRUPTED)
    var query = (
        ThreadQuery()
        .with_graph("returns")
        .with_graph_version(version)
        .with_states(states)
    )
    var ids = List[String]()
    for thread in store.list_threads(query).threads:
        ids.append(thread.thread_id)
    # The listing is newest first, by wall-clock time; sort for stable output.
    sort(ids)
    return ids^


def rows(store: SqliteCheckpointStore) raises -> Int:
    """How many checkpoint rows the file holds, across every thread."""
    var total = 0
    for thread in store.list_threads(ThreadQuery()).threads:
        total += len(
            store.get_log(thread.thread_id, None, MAX_PAGE_SIZE).entries
        )
    return total


def print_threads(store: SqliteCheckpointStore) raises:
    var page = store.list_threads(ThreadQuery())
    var ids = List[String]()
    for thread in page.threads:
        ids.append(thread.thread_id)
    sort(ids)
    print(
        "    list_threads (each thread's head, with the graph that wrote it):"
    )
    for id in ids:
        for thread in page.threads:
            if thread.thread_id != id:
                continue
            var graph_id = String("-")
            var graph_version = String("-")
            if thread.graph:
                graph_id = thread.graph.value().id
                graph_version = thread.graph.value().version.or_else("-")
            print(
                "      "
                + thread.thread_id
                + "  "
                + thread.state
                + " " * max(1, 13 - thread.state.byte_length())
                + "graph_id "
                + graph_id
                + "  graph_version "
                + graph_version
                + "  schema_version "
                + thread.schema_version
            )


def joined(items: List[String], separator: String) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += separator
        out += items[i]
    return out^


def yes_no(value: Bool) -> String:
    return "true" if value else "false"


def step(title: String, first: Bool = False):
    if not first:
        print()
    print("=== " + title + " ===")


def completed[
    S: Copyable & Deinitable
](var result: GraphExecutionResult[S], thread: String) -> S:
    if not result.is_completed():
        var why = String("not completed")
        if result.is_failed():
            why = String(result.error.value())
        fail(thread + ": expected the run to complete, got " + why)
    return result.state.take()


def refusal[
    S: Copyable & Deinitable
](result: GraphExecutionResult[S]) -> String:
    """A refusal is a failed result whose error is `ExecutionAborted`, returned before anything is
    written."""
    if not result.is_failed() or result.error.value().kind != EXECUTION_ABORTED:
        fail("expected a refusal")
    return result.error.value().message


def check(ok: Bool, what: String):
    if not ok:
        fail(what)


def fail(what: String):
    print("check failed: " + what, file=stderr)
    exit(1)
