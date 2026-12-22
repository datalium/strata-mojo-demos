"""Parallel group controls and join policies (`design/26-Parallel-Group-Controls-And-Joins.md`).

Demo 10's group waits for every branch and merges them all. This demo is about the options that
change when a group is done and what its reducer sees, on a shipping desk that asks three carriers
(swiftship, parcelpro, budgetpost) to quote for one parcel:

  1. `first_success`       -- a race: the first quote wins, the others are cancelled.
  2. A failure mid-race    -- doesn't end the race while another carrier could still win.
  3. `max_concurrency(1)`  -- with `first_success` it is a failover chain: a carrier is only asked
     when the one before it failed, and the rest never start.
  4. `first_matching`      -- the first quote that passes a test, not just the first to arrive;
     with no match, `keep_succeeded` falls back to every answer, `FAIL_GROUP` fails.
  5. `quorum(2)`           -- two quotes, then pick the cheaper.
  6. Transient or fatal    -- a group that can't meet its join fails transiently only if a retry
     could meet it.
  7. `all` + `keep_succeeded` -- an outcomes reducer over every branch, with a branch timeout and a
     concurrency limit.

Who won comes from what the outcomes reducer is handed: every branch's status in declaration order,
and the deciding branches in the order they met the join. The Mojo engine has no run events yet
(the twins read `JoinDecided` and each `BranchCompleted`'s reason), so when each carrier was asked
and answered comes from the carriers themselves.

Handlers can't capture in Mojo 1.3 and a branch has no context, so each carrier is a branch
function that reads its script from a file (when to answer, and what) and writes what happens to it
to a file of its own. A carrier answers at once, never (until the demo lets it go, after the run),
once a named sibling has settled in the same attempt (and 20 ms more), or after a sleep. Times are
the wall clock's, rounded to 10 ms; scenario 7 runs at a hundredth of the twins' paused-clock times.
No live carrier and no LLM: the answers are canned, so the demo runs offline.
"""

from std.os import getenv, listdir, makedirs, remove, rmdir
from std.os.path import exists
from std.sys import exit, stderr
from std.time import perf_counter_ns, sleep

from strata import (
    NODE_FAILED,
    BranchOutcomes,
    BranchStatus,
    CompiledGraph,
    GraphExecutionResult,
    InMemoryCheckpointStore,
    JoinPolicy,
    NodeError,
    ParallelBranches,
    ParallelGroupOptions,
    RecoveryPolicy,
    StateGraph,
    StreamChunkType,
    validate,
)

comptime RATING_API_DOWN = "503 from the rating API"
comptime TOO_HEAVY = "parcels over 2 kg not accepted"
comptime PATIENCE_NS = 5_000_000_000
"""How long a carrier or the demo waits for something that should already have happened."""
comptime SETTLE_MS = 20
"""How long a carrier that answers after a sibling waits once the sibling's file says it settled:
the sibling writes its line just before it returns, and the group must see it first."""

# --- State.


@fieldwise_init
struct Quote(Copyable, Defaultable):
    """A carrier's quote. An empty `carrier` is no quote."""

    var carrier: String
    var cents: Int
    """Euro cents, so the demo needs no decimal type."""
    var days: Int

    def __init__(out self):
        self = Self(String(), 0, 0)

    def text(self) -> String:
        var fraction = String(self.cents % 100)
        return (
            self.carrier
            + " EUR "
            + String(self.cents // 100)
            + "."
            + "0" * (2 - fraction.byte_length())
            + fraction
            + ", "
            + String(self.days)
            + " day(s)"
        )


@fieldwise_init
struct Shipment(Copyable, Defaultable):
    """The parcel, the quote one branch came back with (`offer`), and the one the reducer chose.
    The reducer also writes down what it was handed (`seen`, `deciding`, `join_met`): a reducer
    can't capture, so its state is where the demo reads that back."""

    var parcel: String
    var offer: Quote
    var chosen: Quote
    var note: String
    var seen: List[String]
    var deciding: List[String]
    var join_met: Bool

    def __init__(out self):
        self = Self(String(), Quote(), Quote(), String(), [], [], False)

    @staticmethod
    def for_parcel(parcel: String) -> Self:
        return Self(parcel, Quote(), Quote(), String(), [], [], False)


@fieldwise_init
struct Board(Copyable, Defaultable):
    """Scenario 7's state: what each carrier said about its parcel, and who didn't say.
    """

    var order: String
    var status: String
    var lines: List[String]
    var gaps: List[String]
    var join_met: Bool

    def __init__(out self):
        self = Self(String(), String(), [], [], False)

    @staticmethod
    def for_order(order: String) -> Self:
        return Self(order, String(), [], [], False)


# --- The desk's working directory: each scenario's script, and each carrier's file.


def work_dir() -> String:
    """Under the temp dir (`$TMPDIR`, else `/tmp`). Emptied for each scenario, deleted at the end.
    """
    return getenv("TMPDIR", "/tmp").rstrip("/") + "/strata-demo-17-joins"


def script_path() -> String:
    return work_dir() + "/script.tsv"


def opened_path() -> String:
    return work_dir() + "/opened.txt"


def released_path() -> String:
    return work_dir() + "/released.txt"


def events_path(carrier: String) -> String:
    return work_dir() + "/" + carrier + ".events"


def read_lines(path: String) raises -> List[String]:
    var lines = List[String]()
    if not exists(path):
        return lines^
    with open(path, "r") as f:
        for line in f.read().splitlines():
            if line:
                lines.append(String(line))
    return lines^


def remove_work_dir() raises:
    if not exists(work_dir()):
        return
    for name in listdir(work_dir()):
        remove(work_dir() + "/" + name)
    rmdir(work_dir())


def open_desk(script: List[String]) raises:
    """A fresh desk for one scenario. `script` has one line per carrier, `carrier<TAB>wait<TAB>
    answer`: `wait` is `now`, `never`, `after <carrier>` or `for <ms>`; `answer` is `quote <cents>
    <days>`, `says <text>`, `transient <message>`, `fatal <message>` or `rate_limited_once <cents>
    <days>`."""
    remove_work_dir()
    makedirs(work_dir(), exist_ok=True)
    with open(script_path(), "w") as f:
        for line in script:
            f.write(line + "\n")
    with open(opened_path(), "w") as f:
        f.write(String(perf_counter_ns()))


def since_open() raises -> Int:
    """Nanoseconds since the desk was opened."""
    var opened: Int
    with open(opened_path(), "r") as f:
        opened = Int(f.read())
    return perf_counter_ns() - opened


def close_desk() raises:
    """Lets every carrier still waiting go, and waits until each has returned: a branch the group
    gave up on runs on, unaware, until it does."""
    with open(released_path(), "w") as f:
        f.write("released")
    var started = perf_counter_ns()
    for line in read_lines(script_path()):
        var carrier = String(line.split("\t")[0])
        while settled(carrier) < calls(carrier):
            if perf_counter_ns() - started > PATIENCE_NS:
                fail("expected " + carrier + " to return once let go")
            sleep(0.001)


# --- What each carrier's file says. One line per event: `<ns since open> <event>`.


def record(carrier: String, event: String) raises:
    with open(events_path(carrier), "a") as f:
        f.write(String(since_open()) + " " + event + "\n")


def events(carrier: String) raises -> List[String]:
    return read_lines(events_path(carrier))


def calls(carrier: String) raises -> Int:
    var count = 0
    for line in events(carrier):
        if line.endswith(" asked"):
            count += 1
    return count


def answers(carrier: String) raises -> Int:
    """How many of its calls answered or failed: settled, as the group saw them.
    """
    var count = 0
    for line in events(carrier):
        if " answered" in line or " failed " in line:
            count += 1
    return count


def settled(carrier: String) raises -> Int:
    """How many of its calls returned, a call let go after the run included."""
    var count = 0
    for line in events(carrier):
        if (
            " answered" in line
            or " failed " in line
            or line.endswith(" let go")
        ):
            count += 1
    return count


def when(carrier: String, event: String) raises -> Int:
    """When `carrier` first had `event` (`asked`, `answered`, `failed`, `let go`), in ns since the
    desk opened; -1 if it never did."""
    for line in events(carrier):
        var parts = line.split(" ", 1)
        if String(parts[1]).startswith(event):
            return Int(String(parts[0]))
    return -1


def ms(ns: Int) -> Int:
    """`ns` in milliseconds, to the nearest 10."""
    return (ns + 5_000_000) // 10_000_000 * 10


# --- A carrier: waits as its script says, then answers.


@fieldwise_init
struct Answer(Copyable):
    var error: Optional[NodeError]
    var cents: Int
    var days: Int
    var text: String


def script_for(carrier: String) raises -> List[String]:
    for line in read_lines(script_path()):
        var fields = line.split("\t")
        if String(fields[0]) == carrier:
            return [String(fields[1]), String(fields[2])]
    raise Error("no script for " + carrier)


def ask(carrier: String) raises -> Answer:
    record(carrier, "asked")
    var call = calls(carrier)
    var script = script_for(carrier)
    var wait = script[0]
    var answer = script[1]
    var started = perf_counter_ns()
    if wait == "never":
        # Nothing tells a branch the group gave up on it, so it waits for the demo instead.
        while not exists(released_path()):
            if perf_counter_ns() - started > PATIENCE_NS:
                break
            sleep(0.001)
        record(carrier, "let go")
        return Answer(NodeError.fatal("let go"), 0, 0, String())
    if wait.startswith("after "):
        # Answers once the sibling settled in this attempt: a retried group calls it again.
        var sibling = String(wait[byte=6:])
        while answers(sibling) < call:
            if perf_counter_ns() - started > PATIENCE_NS:
                break
            sleep(0.001)
        sleep(Float64(SETTLE_MS) / 1000)
    elif wait.startswith("for "):
        sleep(Float64(Int(wait[byte=4:])) / 1000)

    var words = answer.split(" ", 1)
    var kind = String(words[0])
    var rest = String(words[1])
    var result: Answer
    if kind == "quote" or (kind == "rate_limited_once" and call > 1):
        var numbers = rest.split(" ")
        result = Answer(
            None, Int(String(numbers[0])), Int(String(numbers[1])), String()
        )
    elif kind == "rate_limited_once":
        result = Answer(NodeError.transient("rate limited"), 0, 0, String())
    elif kind == "says":
        result = Answer(None, 0, 0, rest)
    elif kind == "transient":
        result = Answer(NodeError.transient(rest), 0, 0, String())
    else:
        result = Answer(NodeError.fatal(rest), 0, 0, String())
    if result.error:
        record(carrier, "failed " + result.error.value().message())
    else:
        record(carrier, "answered")
    return result^


def answer_of(carrier: String) raises NodeError -> Answer:
    var answer: Answer
    try:
        answer = ask(carrier)
    except e:
        raise NodeError.fatal("the simulated carrier is broken: " + String(e))
    if answer.error:
        raise answer.error.value().copy()
    return answer^


def quote_from(carrier: String, var s: Shipment) raises NodeError -> Shipment:
    var answer = answer_of(carrier)
    s.offer = Quote(carrier, answer.cents, answer.days)
    return s^


def track_with(carrier: String, var b: Board) raises NodeError -> Board:
    var answer = answer_of(carrier)
    b.status = answer.text
    return b^


# One branch function per carrier: a branch can't capture its carrier's name.


def swiftship(var s: Shipment) raises NodeError -> Shipment:
    return quote_from("swiftship", s^)


def parcelpro(var s: Shipment) raises NodeError -> Shipment:
    return quote_from("parcelpro", s^)


def budgetpost(var s: Shipment) raises NodeError -> Shipment:
    return quote_from("budgetpost", s^)


def track_swiftship(var b: Board) raises NodeError -> Board:
    return track_with("swiftship", b^)


def track_parcelpro(var b: Board) raises NodeError -> Board:
    return track_with("parcelpro", b^)


def track_budgetpost(var b: Board) raises NodeError -> Board:
    return track_with("budgetpost", b^)


def track_northline(var b: Board) raises NodeError -> Board:
    return track_with("northline", b^)


def track_coastal(var b: Board) raises NodeError -> Board:
    return track_with("coastal", b^)


def carriers() -> ParallelBranches[Shipment]:
    return (
        ParallelBranches[Shipment]()
        .fallible_branch("swiftship", swiftship)
        .fallible_branch("parcelpro", parcelpro)
        .fallible_branch("budgetpost", budgetpost)
    )


# --- The quote desk's graph.


def outcome_line[
    S: Copyable & Deinitable
](results: BranchOutcomes[S]) -> List[String]:
    """Each branch as `<name> <status>`, with its error when it has one, in declaration order.
    """
    var seen = List[String]()
    for outcome in results.outcomes:
        var line = outcome.name + " " + outcome.status
        if outcome.error:
            line += " (" + outcome.error.value().message() + ")"
        seen.append(line)
    return seen^


def pick_quote(
    entry: Shipment, var results: BranchOutcomes[Shipment]
) -> Shipment:
    """The winner's quote when the join was met, and otherwise the fastest quote that came back.
    """
    var next = entry.copy()
    next.seen = outcome_line(results)
    next.deciding = results.deciding.copy()
    next.join_met = results.join_met
    if len(results.deciding) > 0:
        var winner = results.deciding[0]
        var outcome = results.get(winner)
        if outcome and outcome.value().state:
            next.chosen = outcome.value().state.value().offer.copy()
        next.note = winner + " decided the join"
    else:
        for state in results.succeeded():
            if not next.chosen.carrier or state.offer.days < next.chosen.days:
                next.chosen = state.offer.copy()
        next.note = "no quote met the join: the fastest that answered"
    return next^


def quote_graph(
    var options: ParallelGroupOptions[Shipment],
    policy: Optional[RecoveryPolicy],
) raises -> CompiledGraph[Shipment]:
    """One group, `Quote`, whose outcomes reducer is `pick_quote`."""
    var graph = StateGraph[Shipment]()
    graph.add_parallel_group_with_outcomes(
        "Quote", carriers(), pick_quote, options^
    )
    if policy:
        graph.set_recovery_policy("Quote", policy.value().copy())
    return graph.compile()


def within_two_days(s: Shipment) -> Bool:
    return s.offer.carrier.byte_length() > 0 and s.offer.days <= 2


def within_two_days_join() -> JoinPolicy[Shipment]:
    return (
        JoinPolicy[Shipment]
        .first_matching(within_two_days)
        .described("delivered within 2 days")
    )


def cheaper_of(entry: Shipment, var offers: List[Shipment]) -> Shipment:
    """Scenario 5's plain reducer: the cheaper quote of those it is handed."""
    var next = entry.copy()
    for offer in offers:
        next.seen.append(offer.offer.carrier)
        if not next.chosen.carrier or offer.offer.cents < next.chosen.cents:
            next.chosen = offer.offer.copy()
    next.note = "cheaper of two"
    return next^


def board_of(entry: Board, var results: BranchOutcomes[Board]) -> Board:
    """Scenario 7's outcomes reducer: what each carrier said, and who didn't say.
    """
    var board = entry.copy()
    for outcome in results.outcomes:
        if outcome.state:
            board.lines.append(
                outcome.name + ": " + outcome.state.value().status
            )
        else:
            var message = String()
            if outcome.error:
                message = outcome.error.value().message()
            board.gaps.append(
                outcome.name + ": " + outcome.status + " -- " + message
            )
    board.join_met = results.join_met
    return board^


def error_kind(
    store: InMemoryCheckpointStore, thread_id: String
) raises -> String:
    """The failed checkpoint's error kind, `transient` or `fatal`."""
    var checkpoint = store.load(thread_id)
    if not checkpoint:
        fail("expected a failed checkpoint for '" + thread_id + "'")
    var metadata = checkpoint.value().levels[0].metadata.copy()
    return metadata^.or_else(Dict[String, String]()).get("error_kind", String())


# --- The scenarios.


def main() raises:
    var store = InMemoryCheckpointStore()
    var parcel = Shipment.for_parcel("2.4 kg, Lisbon -> Berlin")

    # --- Scenario 1: first_success. ---

    print(
        "=== Scenario 1: first_success -- three carriers race, the first quote"
        " wins ==="
    )
    open_desk(
        [
            "swiftship\tnever\tquote 2450 1",
            "parcelpro\tnow\tquote 1420 3",
            "budgetpost\tnever\tquote 690 5",
        ]
    )
    var graph = quote_graph(
        ParallelGroupOptions[Shipment]().with_join(
            JoinPolicy[Shipment].first_success()
        ),
        None,
    )
    var shipment = completed(graph.run("desk-1", parcel.copy(), store))
    var returned = since_open()
    close_desk()
    print_reducer(shipment)
    print("  Chosen: " + shipment.chosen.text() + " (" + shipment.note + ")")
    print(
        "  swiftship and budgetpost were still waiting when the run returned:"
        " nothing tells a branch it lost, so they ran on until the demo let"
        " them go, and their answers were dropped."
    )
    check(
        shipment.chosen.carrier == "parcelpro",
        "expected parcelpro to win the race",
    )
    check(
        shipment.join_met and same(shipment.deciding, ["parcelpro"]),
        "expected parcelpro to decide the join",
    )
    check(
        same(
            shipment.seen,
            [
                "swiftship cancelled",
                "parcelpro succeeded",
                "budgetpost cancelled",
            ],
        ),
        "expected the losers to be cancelled",
    )
    check(
        when("swiftship", "let go") > returned
        and when("budgetpost", "let go") > returned,
        "expected the losers to run on after the run returned",
    )

    # --- Scenario 2: a failure doesn't end a race that can still be won. ---

    print()
    print("=== Scenario 2: swiftship errors first -- the race goes on ===")
    open_desk(
        [
            "swiftship\tnow\ttransient " + RATING_API_DOWN,
            "parcelpro\tafter swiftship\tquote 1420 3",
            "budgetpost\tnever\tquote 690 5",
        ]
    )
    graph = quote_graph(
        ParallelGroupOptions[Shipment]().with_join(
            JoinPolicy[Shipment].first_success()
        ),
        None,
    )
    shipment = completed(graph.run("desk-2", parcel.copy(), store))
    close_desk()
    print_reducer(shipment)
    print("  Chosen: " + shipment.chosen.text())
    print(
        "  parcelpro answered after swiftship had failed, and still won the"
        " race."
    )
    check(
        same(
            shipment.seen,
            [
                "swiftship failed (503 from the rating API)",
                "parcelpro succeeded",
                "budgetpost cancelled",
            ],
        )
        and same(shipment.deciding, ["parcelpro"]),
        "expected the race to survive swiftship's failure",
    )
    check(
        when("parcelpro", "answered") > when("swiftship", "failed"),
        "expected parcelpro to answer after swiftship failed",
    )

    # --- Scenario 3: max_concurrency(1) + first_success = a failover chain. ---

    print()
    print(
        "=== Scenario 3: max_concurrency(1) + first_success -- ask in order of"
        " preference, stop at the first answer ==="
    )
    open_desk(
        [
            "swiftship\tnow\ttransient " + RATING_API_DOWN,
            "parcelpro\tnow\tquote 1420 3",
            "budgetpost\tnow\tquote 690 5",
        ]
    )
    graph = quote_graph(
        ParallelGroupOptions[Shipment]()
        .with_join(JoinPolicy[Shipment].first_success())
        .with_max_concurrency(1),
        None,
    )
    shipment = completed(graph.run("desk-3", parcel.copy(), store))
    close_desk()
    print_reducer(shipment)
    var asked = List[String]()
    for carrier in ["swiftship", "parcelpro", "budgetpost"]:
        if calls(carrier) > 0:
            asked.append(carrier)
    print(
        "  Carriers asked: "
        + ", ".join(asked)
        + " -- parcelpro only once swiftship had failed. budgetpost was never"
        " called."
    )
    check(
        same(asked, ["swiftship", "parcelpro"]) and calls("budgetpost") == 0,
        "expected budgetpost never to start",
    )
    check(
        when("parcelpro", "asked") > when("swiftship", "failed"),
        "expected one carrier at a time",
    )
    check(
        same(
            shipment.seen,
            [
                "swiftship failed (503 from the rating API)",
                "parcelpro succeeded",
                "budgetpost cancelled",
            ],
        ),
        "expected the reducer to see budgetpost as cancelled",
    )

    # --- Scenario 4: first_matching, with and without a match. ---

    print()
    print(
        '=== Scenario 4a: first_matching("delivered within 2 days") -- the'
        " first quote isn't good enough ==="
    )
    open_desk(
        [
            "swiftship\tafter budgetpost\tquote 2450 1",
            "parcelpro\tnever\tquote 1420 3",
            "budgetpost\tnow\tquote 690 5",
        ]
    )
    graph = quote_graph(
        ParallelGroupOptions[Shipment]().with_join(within_two_days_join()),
        None,
    )
    shipment = completed(graph.run("desk-4a", parcel.copy(), store))
    close_desk()
    print_reducer(shipment)
    print(
        "  Chosen: "
        + shipment.chosen.text()
        + ". budgetpost answered first and succeeded, but only `deciding` says"
        " it didn't win."
    )
    check(
        shipment.chosen.carrier == "swiftship",
        "expected the first matching quote to win",
    )
    check(
        same(
            shipment.seen,
            [
                "swiftship succeeded",
                "parcelpro cancelled",
                "budgetpost succeeded",
            ],
        )
        and same(shipment.deciding, ["swiftship"]),
        "expected first_matching to skip a succeeded branch that didn't match",
    )
    check(
        when("budgetpost", "answered") < when("swiftship", "answered"),
        "expected budgetpost to answer first",
    )

    # Every carrier answers at once, and none within two days.
    var slow_carriers: List[String] = [
        "swiftship\tnow\tquote 1980 3",
        "parcelpro\tnow\tquote 1420 4",
        "budgetpost\tnow\tquote 690 5",
    ]

    print()
    print(
        "=== Scenario 4b: no quote matches -- keep_succeeded reduces over"
        " every answer ==="
    )
    open_desk(slow_carriers)
    graph = quote_graph(
        ParallelGroupOptions[Shipment]()
        .with_join(within_two_days_join())
        .keep_succeeded(),
        None,
    )
    shipment = completed(graph.run("desk-4b", parcel.copy(), store))
    close_desk()
    print_reducer(shipment)
    print("  Chosen: " + shipment.chosen.text() + " (" + shipment.note + ")")
    check(
        not shipment.join_met and len(shipment.deciding) == 0,
        "expected an unmet join",
    )
    check(
        same(
            shipment.seen,
            [
                "swiftship succeeded",
                "parcelpro succeeded",
                "budgetpost succeeded",
            ],
        ),
        "expected every answer to reach the reducer",
    )
    check(
        shipment.chosen.carrier == "swiftship",
        "expected the fallback to pick the fastest quote",
    )

    print()
    print(
        "=== Scenario 4c: the same miss under the default"
        " PartialResults.FAIL_GROUP ==="
    )
    open_desk(slow_carriers)
    graph = quote_graph(
        ParallelGroupOptions[Shipment]().with_join(within_two_days_join()),
        None,
    )
    var result = graph.run("desk-4c", parcel.copy(), store)
    close_desk()
    var failure = node_failed(result)
    var kind = error_kind(store, "desk-4c")
    print(
        "  Failed: "
        + failure.message
        + " -- "
        + kind
        + " (a retry asks again, and quotes change)"
    )
    check(
        failure.message == "no branch matched the join (3 succeeded)",
        "expected the no-match message",
    )
    check(
        failure.attempts == 1 and kind == "transient",
        "expected a no-match to be transient",
    )

    # --- Scenario 5: quorum(2), plain reducer. ---

    print()
    print(
        "=== Scenario 5: quorum(2) -- wait for two quotes, take the cheaper ==="
    )
    open_desk(
        [
            "swiftship\tnever\tquote 2450 1",
            "parcelpro\tafter budgetpost\tquote 1420 3",
            "budgetpost\tnow\tquote 690 5",
        ]
    )
    var quorum = StateGraph[Shipment]()
    quorum.add_parallel_group_with(
        "Quote",
        carriers(),
        cheaper_of,
        ParallelGroupOptions[Shipment]().with_join(
            JoinPolicy[Shipment].quorum(2)
        ),
    )
    graph = quorum.compile()
    shipment = completed(graph.run("desk-5", parcel.copy(), store))
    close_desk()
    print("  budgetpost answered first, then parcelpro; swiftship never did.")
    print(
        "  The plain reducer was handed: ["
        + ", ".join(shipment.seen)
        + "] -- declaration order, not completion order."
    )
    print("  Chosen: " + shipment.chosen.text())
    check(
        when("budgetpost", "answered") < when("parcelpro", "answered")
        and answers("swiftship") == 0,
        "expected budgetpost, then parcelpro, to answer",
    )
    check(
        same(shipment.seen, ["parcelpro", "budgetpost"]),
        "expected the reducer to get the deciding states in declaration order",
    )
    check(shipment.chosen.carrier == "budgetpost", "expected the cheaper quote")

    # --- Scenario 6: an unmet join -- can a retry still meet it? ---

    print()
    print(
        "=== Scenario 6a: quorum(2), two carriers refuse for good --"
        " RecoveryPolicy.retry(2) can't help ==="
    )
    open_desk(
        [
            "swiftship\tafter parcelpro\tfatal " + TOO_HEAVY,
            "parcelpro\tnow\tquote 1420 3",
            "budgetpost\tafter parcelpro\tfatal no service to postcode 10115",
        ]
    )
    graph = quote_graph(
        ParallelGroupOptions[Shipment]().with_join(
            JoinPolicy[Shipment].quorum(2)
        ),
        RecoveryPolicy.retry(2),
    )
    result = graph.run("desk-6a", parcel.copy(), store)
    close_desk()
    failure = node_failed(result)
    kind = error_kind(store, "desk-6a")
    print(
        "  Failed after "
        + String(failure.attempts)
        + " attempt(s), "
        + kind
        + ":"
    )
    print("    " + failure.message)
    print(
        "  3 branches - 2 fatal failures = 1, fewer than the 2 needed, so no"
        " retry was made."
    )
    check(
        failure.attempts == 1 and kind == "fatal",
        "expected a fatal failure with no retry",
    )
    check(
        failure.message
        == "quorum of 2 not reached: 1 of 3 branches succeeded; branch"
        " 'swiftship': parcels over 2 kg not accepted; branch 'budgetpost': no"
        " service to postcode 10115",
        (
            "expected the quorum message to name every failure in declaration"
            " order"
        ),
    )
    check(calls("parcelpro") == 1, "expected no retry")

    print()
    print(
        "=== Scenario 6b: one refuses for good, one is rate limited once --"
        " RecoveryPolicy.retry(2) meets the quorum ==="
    )
    open_desk(
        [
            "swiftship\tafter parcelpro\tfatal " + TOO_HEAVY,
            "parcelpro\tnow\tquote 1420 3",
            "budgetpost\tafter parcelpro\trate_limited_once 690 5",
        ]
    )
    graph = quote_graph(
        ParallelGroupOptions[Shipment]().with_join(
            JoinPolicy[Shipment].quorum(2)
        ),
        RecoveryPolicy.retry(2),
    )
    # The engine has no run events yet, but a streaming run tells its reader before each retry.
    var run = graph.run_streaming("desk-6b", parcel.copy(), store)
    var retries = List[String]()
    while True:
        var chunk = run.recv()
        if not chunk:
            break
        if (
            chunk.value().chunk_type == StreamChunkType.RETRY
            and chunk.value().node_name == "Quote"
        ):
            retries.append(chunk.value().content)
    shipment = completed(run^.result())
    close_desk()
    check(len(retries) == 1, "expected exactly one retry")
    print(
        "  Attempt 1 failed transiently (3 branches - 1 fatal = 2, enough for"
        " the quorum):"
    )
    print("    " + retries[0])
    print(
        "  Attempt 2 met the quorum, deciding ["
        + ", ".join(shipment.deciding)
        + "]."
    )
    print(
        "  Calls -- swiftship: "
        + String(calls("swiftship"))
        + ", parcelpro: "
        + String(calls("parcelpro"))
        + ", budgetpost: "
        + String(calls("budgetpost"))
        + ". The retry re-ran parcelpro too: there is no per-branch retry."
    )
    check(
        retries[0]
        == "quorum of 2 not reached: 1 of 3 branches succeeded; branch"
        " 'swiftship': parcels over 2 kg not accepted; branch 'budgetpost':"
        " rate limited",
        "expected the first attempt's quorum message",
    )
    check(
        same(shipment.deciding, ["parcelpro", "budgetpost"]),
        "expected the retry to meet the quorum",
    )
    check(
        calls("parcelpro") == 2 and calls("budgetpost") == 2,
        "expected the retry to re-run every branch",
    )

    # --- Scenario 7: all + keep_succeeded, a branch timeout and a limit. ---

    print()
    print(
        "=== Scenario 7: tracking five parcels -- 2 at a time, 450 ms each,"
        " keep what answered ==="
    )
    open_desk(
        [
            "swiftship\tnever\tsays never answers",
            "parcelpro\tfor 300\tsays out for delivery",
            "budgetpost\tfor 300\tsays in transit, Leipzig hub",
            "northline\tnow\tfatal unknown tracking number NL-77Q",
            "coastal\tfor 300\tsays delivered",
        ]
    )
    var tracking = StateGraph[Board]()
    tracking.add_parallel_group_with_outcomes(
        "Track",
        ParallelBranches[Board]()
        .fallible_branch("swiftship", track_swiftship)
        .fallible_branch("parcelpro", track_parcelpro)
        .fallible_branch("budgetpost", track_budgetpost)
        .fallible_branch("northline", track_northline)
        .fallible_branch("coastal", track_coastal),
        board_of,
        ParallelGroupOptions[Board]()
        .with_max_concurrency(2)
        .with_branch_timeout(450)
        .keep_succeeded(),
    )
    var board = completed(
        tracking.compile().run("track", Board.for_order("order 4471"), store)
    )
    var asked_at = List[Int]()
    var answered_at = List[Int]()
    var carrier_names: List[String] = [
        "swiftship",
        "parcelpro",
        "budgetpost",
        "northline",
        "coastal",
    ]
    for carrier in carrier_names:
        asked_at.append(ms(when(carrier, "asked")))
        answered_at.append(ms(when(carrier, "answered")))
    # Each slot is taken as its holder settles: budgetpost once parcelpro answered, northline once
    # swiftship timed out, coastal once northline failed. A loaded machine runs late, so the check
    # allows SLACK_NS after each, rather than exact times. Swiftship's 450 ms run from when the
    # engine started it: after the desk opened, and a moment before it recorded "asked". The engine
    # counts whole milliseconds, so its 450 ms can be 449.9 by this clock.
    var northline_asked = when("northline", "asked")
    var first_two = (
        when("swiftship", "asked") < SLACK_NS
        and when("parcelpro", "asked") < SLACK_NS
    )
    var budgetpost_kept = slot_taken(
        when("budgetpost", "asked"), when("parcelpro", "answered")
    )
    var northline_kept = (
        northline_asked >= 445_000_000
        and northline_asked - when("swiftship", "asked")
        < 450_000_000 + SLACK_NS
    )
    var coastal_kept = slot_taken(
        when("coastal", "asked"), when("northline", "failed")
    )
    var slots_kept = (
        first_two and budgetpost_kept and northline_kept and coastal_kept
    )
    close_desk()
    var starts = List[String]()
    for i in range(len(carrier_names)):
        starts.append(carrier_names[i] + " " + String(asked_at[i]) + " ms")
    print("  Asked at: " + ", ".join(starts) + ".")
    print(
        "  Two at a time: budgetpost took parcelpro's slot when it answered,"
        " northline swiftship's when it timed out, and coastal northline's"
        " when it failed."
    )
    print("  Tracked (" + board.order + "):")
    for line in board.lines:
        print("    - " + line)
    print("  Gaps:")
    for gap in board.gaps:
        print("    - " + gap)
    print(
        "  join_met: "
        + bool_text(board.join_met)
        + " (an all join with failures)."
    )
    print(
        "  budgetpost was asked at "
        + String(asked_at[2])
        + " ms and answered at "
        + String(answered_at[2])
        + " ms: its 450 ms timeout starts when it starts, so it wasn't charged"
        " for the wait."
    )
    check(
        slots_kept,
        "expected two carriers at a time, each slot taken as one settled",
    )
    check(
        same(
            board.lines,
            [
                "parcelpro: out for delivery",
                "budgetpost: in transit, Leipzig hub",
                "coastal: delivered",
            ],
        ),
        "expected the three answers, in declaration order",
    )
    check(
        same(
            board.gaps,
            [
                (
                    "swiftship: timed_out -- branch 'swiftship' timed out after"
                    " 450 ms"
                ),
                "northline: failed -- unknown tracking number NL-77Q",
            ],
        ),
        "expected a branch timeout and northline's own failure as gaps",
    )
    check(not board.join_met, "expected an unmet all join")
    check(
        answered_at[2] == 600,
        "expected budgetpost to wait 300 ms for a slot, then run 300 ms",
    )

    # --- Step 8: what compile() refuses. ---

    print()
    print(
        "=== Step 8: a quorum the group can't reach is refused at compile() ==="
    )
    var too_many = StateGraph[Shipment]()
    too_many.add_parallel_group_with(
        "Quote",
        carriers(),
        cheaper_of,
        ParallelGroupOptions[Shipment]().with_join(
            JoinPolicy[Shipment].quorum(4)
        ),
    )
    var errors = validate(too_many.to_definition())
    check(len(errors) == 1, "expected exactly one error")
    print(
        "  "
        + errors[0].code
        + " at '"
        + errors[0].node
        + "': "
        + errors[0].message
    )
    check(
        errors[0].code == "STRATA_ERR_INVALID_QUORUM"
        and errors[0].node == "Quote",
        "expected STRATA_ERR_INVALID_QUORUM",
    )
    check(
        "STRATA_ERR_INVALID_QUORUM" in compile_error(too_many),
        "expected compile() to refuse quorum(4) of 3 branches",
    )
    var no_slots = StateGraph[Shipment]()
    no_slots.add_parallel_group_with(
        "Quote",
        carriers(),
        cheaper_of,
        ParallelGroupOptions[Shipment]().with_max_concurrency(0),
    )
    var refusal = compile_error(no_slots)
    print("  with_max_concurrency(0) is refused by compile() too: " + refusal)
    check(
        refusal
        == "parallel group 'Quote' has a max_concurrency of 0; it must be at"
        " least 1",
        "expected with_max_concurrency(0) to be refused",
    )

    remove_work_dir()

    print()
    print(
        "=== Done: every join decided as it should, and each reducer saw who"
        " won and how the rest ended. ==="
    )


# --- Helpers.


def print_reducer(shipment: Shipment):
    print(
        "  Reducer saw (declaration order): "
        + ", ".join(shipment.seen)
        + "; join_met: "
        + bool_text(shipment.join_met)
        + ", deciding ["
        + ", ".join(shipment.deciding)
        + "]"
    )


def bool_text(value: Bool) -> String:
    return "true" if value else "false"


def compile_error[S: Copyable & Deinitable](graph: StateGraph[S]) -> String:
    try:
        _ = graph.compile()
    except e:
        return String(e)
    fail("expected compile() to refuse the graph")
    return String()


def node_failed(result: GraphExecutionResult[Shipment]) -> StrataErrorView:
    if not result.is_failed() or result.error.value().kind != NODE_FAILED:
        fail("expected NodeFailed")
    ref error = result.error.value()
    return StrataErrorView(error.attempts, error.message)


@fieldwise_init
struct StrataErrorView(Copyable):
    """A `NodeFailed`'s attempts and message."""

    var attempts: Int
    var message: String


def completed[
    S: Copyable & Deinitable
](var result: GraphExecutionResult[S]) -> S:
    if not result.is_completed():
        if result.error:
            fail("expected Completed, got " + String(result.error.value()))
        fail("expected Completed")
    return result.state.take()


def same(a: List[String], b: List[String]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


comptime SLACK_NS = 150_000_000
"""How late a slot may be taken after its holder settled, for a loaded machine: 150 ms."""


def slot_taken(asked: Int, settled: Int) -> Bool:
    """Whether a carrier was asked once the slot's holder settled, and soon after.
    """
    return settled >= 0 and asked >= settled and asked - settled < SLACK_NS


def check(ok: Bool, what: String):
    if not ok:
        fail(what)


def fail(what: String):
    print("check failed: " + what, file=stderr)
    exit(1)
