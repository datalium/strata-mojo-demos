"""Parallel fan-out / fan-in (`design/14-Parallel-Execution.md`).

A trip planner -- `ParseRequest` -> `GatherInfo` -> `BuildItinerary` -- where `GatherInfo` is a
*parallel group* (`add_parallel_group(...)`): it asks three simulated services at once (flights,
hotels, weather) and merges what they return with a reducer. To the rest of the graph the group is
one ordinary node, with ordinary edges in and out.

Every service takes a different amount of time (flights 300 ms, hotels 200 ms, weather 100 ms),
so the demo can watch three things:

1. **Real concurrency** -- the three calls overlap (peak in flight: 3), so the group takes as long
   as its slowest branch, not the sum.
2. **A deterministic merge** -- the services *finish* in the order weather, hotels, flights, but
   the reducer receives their results in the order the branches were *declared*, so the merged
   log is the same on every run.
3. **Group-level failure** -- the first branch to fail fails the whole group at once. The group's
   `RecoveryPolicy` then retries *every* branch (a transient blip), or routes to a fallback node
   on the pre-group state (a fatal error); with no fallback, the error names the failing branch.
4. **Streaming branches** -- the same group under `run_streaming`, each branch writing tokens to
   the run's one channel, named `GatherInfo/<branch>`.

Branches run on POSIX threads, and a branch can't be cancelled: when the group fails, a sibling
still running finishes on its own thread and its result is dropped. Handlers can't capture in
Mojo 1.3, so each service writes what happens to it to its own file, and the demo reads the
timeline back from them. A service's fault is a file too. Times are the wall clock's, rounded to
10 ms.

No live service and no LLM -- the services are a `sleep` and a canned answer, so the demo runs
offline.
"""

from std.os import getenv, listdir, makedirs, remove, rmdir
from std.os.path import exists
from std.sys import exit, stderr
from std.time import perf_counter_ns, sleep

from strata import (
    NODE_FAILED,
    CompiledGraph,
    GraphExecutionResult,
    InMemoryCheckpointStore,
    NodeError,
    ParallelBranches,
    RecoveryPolicy,
    StateGraph,
    StreamChunk,
    StreamChunkType,
    StreamContext,
    json_string,
    parse_json,
)


def services() -> List[String]:
    """The services, in the order their branches are declared."""
    return ["flights", "hotels", "weather"]


@fieldwise_init
struct TripPlan(Copyable, Defaultable):
    var destination: String
    var flight: Optional[String]
    var hotel: Optional[String]
    var forecast: Optional[String]
    var log: List[String]
    var summary: Optional[String]

    def __init__(out self):
        self = Self(String(), None, None, None, [], None)

    @staticmethod
    def new(destination: String) -> Self:
        return Self(destination, None, None, None, [], None)


# --- The services: a sleep and a canned answer, each writing what happens to its own file.


def work_dir() -> String:
    """Under the temp dir (`$TMPDIR`, else `/tmp`). Emptied before each scenario, deleted at the
    end."""
    return getenv("TMPDIR", "/tmp").rstrip("/") + "/strata-demo-10-fanout"


def events_path(service: String) -> String:
    return work_dir() + "/" + service + ".events"


def fault_path(service: String) -> String:
    return work_dir() + "/" + service + ".fault"


def record(service: String, call: Int, event: String) raises:
    """One line, `<ns> <call> <event>`, appended to the service's own file. A call carries its
    number because a call the group gave up on can still be running when the next one starts.
    """
    with open(events_path(service), "a") as f:
        f.write(
            String(perf_counter_ns()) + " " + String(call) + " " + event + "\n"
        )


def calls_started(service: String) raises -> Int:
    var count = 0
    if exists(events_path(service)):
        with open(events_path(service), "r") as f:
            for line in f.read().splitlines():
                if line.endswith(" started"):
                    count += 1
    return count


def set_fault(service: String, fault: String) raises:
    """`timeout_first <n>` (times out for the first n calls, then works) or `rejects <reason>`
    (always rejects the request: retrying can't help)."""
    with open(fault_path(service), "w") as f:
        f.write(fault)


def call_service(
    service: String, latency_ms: Int
) raises -> Optional[NodeError]:
    """One request to the service: takes `latency_ms`, then answers (None) or fails, as its fault
    file says."""
    var call = calls_started(service) + 1
    record(service, call, "started")
    sleep(Float64(latency_ms) / 1000)
    var fault = String()
    if exists(fault_path(service)):
        with open(fault_path(service), "r") as f:
            fault = f.read()
    var result = Optional[NodeError]()
    if fault.startswith("timeout_first ") and call <= Int(fault[byte=14:]):
        result = NodeError.transient(service + " timed out")
    elif fault.startswith("rejects "):
        result = NodeError.fatal(String(fault[byte=8:]))
    if not result:
        record(service, call, "answered")
    elif result.value().is_transient():
        record(service, call, "transient error: " + result.value().message())
    else:
        record(service, call, "fatal error: " + result.value().message())
    return result^


def ask(service: String, latency_ms: Int) raises NodeError:
    var failure: Optional[NodeError]
    try:
        failure = call_service(service, latency_ms)
    except e:
        raise NodeError.fatal(
            "the simulated " + service + " is broken: " + String(e)
        )
    if failure:
        raise failure.value().copy()


def ask_flights(var plan: TripPlan) raises NodeError -> TripPlan:
    # Each branch gets its own copy of the plan as it was when the group started, and returns it
    # with one field filled in. Branches can't see each other.
    ask("flights", 300)
    plan.flight = String("LH 401, $612")
    plan.log.append("flights: LH 401 for $612")
    return plan^


def ask_hotels(var plan: TripPlan) raises NodeError -> TripPlan:
    ask("hotels", 200)
    plan.hotel = String("Hotel Aurora, $148/night")
    plan.log.append("hotels: Hotel Aurora at $148/night")
    return plan^


def ask_weather(var plan: TripPlan) raises NodeError -> TripPlan:
    ask("weather", 100)
    plan.forecast = String("sunny, 24C")
    plan.log.append("weather: sunny, 24C")
    return plan^


def say(stream: StreamContext, token: String) raises NodeError:
    try:
        stream.emit_token(token)
    except e:
        raise NodeError.fatal("stream closed: " + String(e))


# Streaming branches: the same calls, with a token before and after. Each gets a `StreamContext`
# named `GatherInfo/<branch>`.


def stream_flights(
    var plan: TripPlan, stream: StreamContext
) raises NodeError -> TripPlan:
    say(stream, "asking...")
    plan = ask_flights(plan^)
    say(stream, plan.log[len(plan.log) - 1])
    return plan^


def stream_hotels(
    var plan: TripPlan, stream: StreamContext
) raises NodeError -> TripPlan:
    say(stream, "asking...")
    plan = ask_hotels(plan^)
    say(stream, plan.log[len(plan.log) - 1])
    return plan^


def stream_weather(
    var plan: TripPlan, stream: StreamContext
) raises NodeError -> TripPlan:
    say(stream, "asking...")
    plan = ask_weather(plan^)
    say(stream, plan.log[len(plan.log) - 1])
    return plan^


# --- The graph.


def parse_request(var plan: TripPlan) -> TripPlan:
    var trimmed = String(plan.destination.strip())
    plan.destination = trimmed^
    plan.log.append("request: trip to " + plan.destination)
    return plan^


def merge(entry: TripPlan, var outputs: List[TripPlan]) -> TripPlan:
    """Merges the three branch results back into one state.

    Each branch fills in its own field, and adds a line to `log` after whatever `entry.log`
    already held; the reducer keeps just that new suffix from each output. `outputs` is in
    *declaration* order (flights, hotels, weather) however the branches finished, which is what
    makes the merged log identical on every run."""
    var merged = entry.copy()
    for output in outputs:
        if not merged.flight:
            merged.flight = output.flight.copy()
        if not merged.hotel:
            merged.hotel = output.hotel.copy()
        if not merged.forecast:
            merged.forecast = output.forecast.copy()
        for i in range(len(entry.log), len(output.log)):
            merged.log.append(output.log[i])
    return merged^


def build_itinerary(var plan: TripPlan) -> TripPlan:
    plan.summary = (
        plan.destination
        + ": "
        + plan.flight.or_else("-")
        + " | "
        + plan.hotel.or_else("-")
        + " | "
        + plan.forecast.or_else("-")
    )
    return plan^


def use_cached_plan(var plan: TripPlan) -> TripPlan:
    plan.summary = plan.destination + ": cached plan (live lookup unavailable)"
    return plan^


def trip_graph(
    var branches: ParallelBranches[TripPlan],
    var policy: Optional[RecoveryPolicy] = None,
) raises -> CompiledGraph[TripPlan]:
    """`ParseRequest` -> `GatherInfo` (the branches) -> `BuildItinerary`. When `policy` names a
    fallback node, `UseCachedPlan` is added as that node: it gets no ordinary edge, so the
    recovery policy is the only way in."""
    var graph = StateGraph[TripPlan]()
    graph.add_node("ParseRequest", parse_request)
    graph.add_parallel_group("GatherInfo", branches^, merge)
    graph.add_node("BuildItinerary", build_itinerary)
    graph.add_edge("ParseRequest", "GatherInfo")
    graph.add_edge("GatherInfo", "BuildItinerary")
    if policy:
        var found = policy.take()
        if found.fallback:
            graph.add_node(found.fallback.value(), use_cached_plan)
        graph.set_recovery_policy("GatherInfo", found^)
    return graph.compile()


def three_services() -> ParallelBranches[TripPlan]:
    # Fallible branches: each raises the `NodeError` its service answered with, so a transient
    # failure leaves the group's failure transient, and its recovery policy can retry it.
    return (
        ParallelBranches[TripPlan]()
        .fallible_branch("flights", ask_flights)
        .fallible_branch("hotels", ask_hotels)
        .fallible_branch("weather", ask_weather)
    )


def three_streaming_services() -> ParallelBranches[TripPlan]:
    return (
        ParallelBranches[TripPlan]()
        .streaming_branch("flights", stream_flights)
        .streaming_branch("hotels", stream_hotels)
        .streaming_branch("weather", stream_weather)
    )


# --- The timeline, read back from the services' files.


@fieldwise_init
struct Event(Copyable):
    var ns: Int
    var service: String
    var call: Int
    var what: String


def events() raises -> List[Event]:
    """Every service's events, by time, then by declaration order."""
    var out = List[Event]()
    for service in services():
        if not exists(events_path(service)):
            continue
        with open(events_path(service), "r") as f:
            for line in f.read().splitlines():
                if not line:
                    continue
                var first = line.find(" ").value()
                var second = line.find(" ", first + 1).value()
                out.append(
                    Event(
                        Int(line[byte=:first]),
                        String(service),
                        Int(line[byte = first + 1 : second]),
                        String(line[byte = second + 1 :]),
                    )
                )
    for i in range(1, len(out)):
        var j = i
        while j > 0 and out[j].ns < out[j - 1].ns:
            out.swap_elements(j, j - 1)
            j -= 1
    return out^


def ms(ns: Int, since: Int) -> Int:
    """Milliseconds from `since` to `ns`, rounded to 10."""
    return Int(round(Float64(ns - since) / 10_000_000)) * 10


def print_timeline(timeline: List[Event], since: Int):
    # Calls that start or end in the same 10 ms are printed by call, then in declaration order, as
    # the twins' paused clock prints them.
    var order = List[Int]()
    for i in range(len(timeline)):
        order.append(i)
    for i in range(1, len(order)):
        var j = i
        while j > 0 and before(
            timeline[order[j]], timeline[order[j - 1]], since
        ):
            order.swap_elements(j, j - 1)
            j -= 1
    for i in order:
        ref event = timeline[i]
        print(
            "    ["
            + right(String(ms(event.ns, since)), 4)
            + " ms] "
            + event.service
            + " call "
            + String(event.call)
            + ": "
            + event.what
        )


def before(a: Event, b: Event, since: Int) -> Bool:
    var a_ms = ms(a.ns, since)
    var b_ms = ms(b.ns, since)
    if a_ms != b_ms:
        return a_ms < b_ms
    if a.call != b.call:
        return a.call < b.call
    return rank(a.service) < rank(b.service)


def rank(service: String) -> Int:
    var all = services()
    for i in range(len(all)):
        if all[i] == service:
            return i
    return len(all)


def peak_in_flight(timeline: List[Event]) -> Int:
    var now = 0
    var peak = 0
    for event in timeline:
        if event.what == "started":
            now += 1
            peak = max(peak, now)
        else:
            now -= 1
    return peak


def finished_order(timeline: List[Event]) -> List[String]:
    var out = List[String]()
    for event in timeline:
        if event.what != "started":
            out.append(event.service)
    return out^


def count(timeline: List[Event], service: String, what: String) -> Int:
    """How many of `service`'s events are `what` (`started` counts its calls).
    """
    var n = 0
    for event in timeline:
        if event.service == service and event.what == what:
            n += 1
    return n


def start_of(timeline: List[Event], service: String, call: Int) -> Int:
    for event in timeline:
        if (
            event.service == service
            and event.call == call
            and event.what == "started"
        ):
            return event.ns
    return -1


def end_of(timeline: List[Event], service: String) -> Int:
    for event in timeline:
        if event.service == service and event.what != "started":
            return event.ns
    return -1


def reset() raises:
    remove_work_dir()
    makedirs(work_dir(), exist_ok=True)


# --- The scenarios.


def main() raises:
    var store = InMemoryCheckpointStore()

    # --- Scenario 1: everything healthy. Concurrency + deterministic merge.

    print("=== Scenario 1: all three services healthy ===")
    reset()
    var graph = trip_graph(three_services())
    var began = perf_counter_ns()
    var result = graph.run("trip-1", TripPlan.new("  Lisbon "), store)
    var elapsed = ms(perf_counter_ns(), began)
    var plan = completed(result)
    var timeline = events()
    print_timeline(timeline, began)
    var finished = finished_order(timeline)
    print("  Completed in " + String(elapsed) + " ms (wall clock, to 10 ms).")
    print("  Sequentially the three calls would take 600 ms (300 + 200 + 100).")
    print(
        "  Peak branches in flight: "
        + String(peak_in_flight(timeline))
        + " of 3 -- they really overlapped."
    )
    print("  Completion order:  " + ", ".join(finished))
    print("  Merged log (declaration order, identical on every run):")
    for line in plan.log:
        print("    - " + line)
    print("  Summary: " + plan.summary.or_else("(none)"))
    check(
        elapsed >= 300 and elapsed < 600,
        (
            "expected the group to take at least its slowest branch (300 ms),"
            " and less than the 600 ms sum"
        ),
    )
    check(
        peak_in_flight(timeline) == 3,
        "expected all three branches to be in flight at once",
    )
    # Weather (100 ms) answers before flights (300 ms), though flights is declared first. Hotels
    # (200 ms) sits 100 ms from each, close enough for a busy machine to swap, so it isn't checked.
    check(
        end_of(timeline, "weather") < end_of(timeline, "flights"),
        "expected weather to finish before flights, declared first",
    )
    check(
        plan.log
        == [
            String("request: trip to Lisbon"),
            String("flights: LH 401 for $612"),
            String("hotels: Hotel Aurora at $148/night"),
            String("weather: sunny, 24C"),
        ],
        "expected the merged log in declaration order",
    )
    check(
        plan.summary.or_else(String())
        == "Lisbon: LH 401, $612 | Hotel Aurora, $148/night | sunny, 24C",
        "expected the itinerary from all three answers",
    )

    # --- Scenario 2: a transient blip in one branch retries the whole group.

    print()
    print("=== Scenario 2: hotels times out once -- retry(2) on the group ===")
    reset()
    set_fault("hotels", "timeout_first 1")
    began = perf_counter_ns()
    result = trip_graph(three_services(), RecoveryPolicy.retry(2)).run(
        "trip-2", TripPlan.new("Porto"), store
    )
    elapsed = ms(perf_counter_ns(), began)
    plan = completed(result)
    timeline = events()
    print_timeline(timeline, began)
    var total = 0
    for service in services():
        total += count(timeline, service, "started")
    print(
        "  Completed in "
        + String(elapsed)
        + " ms. Service calls -- flights: "
        + String(count(timeline, "flights", "started"))
        + ", hotels: "
        + String(count(timeline, "hotels", "started"))
        + ", weather: "
        + String(count(timeline, "weather", "started"))
        + "."
    )
    print(
        "  The retry started when hotels failed, while flights' first call ran"
        " on (a branch can't be cancelled; its answer was dropped), and it"
        " re-ran *all three*: "
        + String(total)
        + " calls in total, not the 4 a hotels-only retry would make. Branches"
        " must be safe to repeat."
    )
    print("  Summary: " + plan.summary.or_else("(none)"))
    check(total == 6, "expected the retry to re-run every branch (6 calls)")
    check(
        start_of(timeline, "flights", 2) < end_of(timeline, "flights"),
        (
            "expected the retry to start when hotels failed (200 ms), not when"
            " flights' first call finished"
        ),
    )
    check(
        elapsed >= 490,
        (
            "expected the run to take at least 500 ms: 200 until hotels"
            " failed, then 300 for the retried flights"
        ),
    )
    check(
        len(plan.log) == 4,
        "expected the failed attempt's log lines to be discarded",
    )
    check(
        plan.summary.or_else(String())
        == "Porto: LH 401, $612 | Hotel Aurora, $148/night | sunny, 24C",
        "expected the itinerary from the retried group's answers",
    )

    # --- Scenario 3: a fatal branch fails the group; fall back.

    print()
    print(
        "=== Scenario 3: hotels has no rooms -- retry(3), fallback"
        " 'UseCachedPlan' ==="
    )
    reset()
    set_fault("hotels", "rejects no rooms left on these dates")
    began = perf_counter_ns()
    result = trip_graph(
        three_services(), RecoveryPolicy.retry(3).with_fallback("UseCachedPlan")
    ).run("trip-3", TripPlan.new("Madeira"), store)
    # The flights call the group gave up on is still running on its own thread: wait for it.
    sleep(0.25)
    plan = completed(result)
    timeline = events()
    print_timeline(timeline, began)
    total = 0
    for service in services():
        total += count(timeline, service, "started")
    print(
        "  Fell back after "
        + String(total)
        + " service call(s) in total -- a fatal error skips all 3 retries."
    )
    print(
        "  Weather had already answered, and flights ran on to the end of its"
        " call. What finished is discarded with the failed group:"
    )
    print(
        "    flight: "
        + optional_text(plan.flight)
        + ", hotel: "
        + optional_text(plan.hotel)
        + ", forecast: "
        + optional_text(plan.forecast)
    )
    var quoted = List[String]()
    for line in plan.log:
        quoted.append(json_string(line))
    print("  Log: [" + ", ".join(quoted) + "]")
    print("  Summary: " + plan.summary.or_else("(none)"))
    check(total == 3, "expected a fatal error to skip retries (3 calls)")
    check(
        count(timeline, "weather", "answered") == 1
        and count(timeline, "flights", "answered") == 1,
        "expected weather to answer, and flights to run on to its answer",
    )
    check(
        not plan.flight and not plan.hotel and not plan.forecast,
        "expected sibling results to be discarded",
    )
    check(
        len(plan.log) == 1,
        "expected the fallback to run on the pre-group state",
    )
    check(
        plan.summary.or_else(String())
        == "Madeira: cached plan (live lookup unavailable)",
        "expected the fallback's summary",
    )

    # --- Scenario 4: the same fatal error with no fallback names the branch.

    print()
    print(
        "=== Scenario 4: same failure, no fallback -- the error names the"
        " branch ==="
    )
    reset()
    set_fault("hotels", "rejects no rooms left on these dates")
    began = perf_counter_ns()
    result = trip_graph(three_services(), RecoveryPolicy.retry(3)).run(
        "trip-4", TripPlan.new("Madeira"), store
    )
    var returned_ns = perf_counter_ns()
    # The flights call the group gave up on is still running on its own thread: wait for it.
    sleep(0.25)
    timeline = events()
    print_timeline(timeline, began)
    if not result.is_failed():
        fail("expected the group to fail, got Completed")
    ref error = result.error.value()
    print(
        "  Failed: group '"
        + error.node
        + "' gave up after "
        + String(error.attempts)
        + " attempt(s) -- "
        + error.message
    )
    print(
        "  The run returned at "
        + String(ms(returned_ns, began))
        + " ms, without waiting for flights. Flights ran on to the end of its"
        " call: a branch can't be cancelled, and its answer was dropped."
    )
    var checkpoint = store.load("trip-4")
    check(Bool(checkpoint), "expected a failed checkpoint")
    var frozen = parse_json(checkpoint.value().levels[0].frozen_state)
    var forecast = frozen.get(frozen.root, "forecast")
    var log = frozen.get(frozen.root, "log")
    print(
        "  The failed checkpoint holds the state before the group: forecast is "
        + ("null" if frozen.is_null(forecast) else "set")
        + ", the log has "
        + String(frozen.len(log))
        + " line(s). Weather's answer is discarded with the group."
    )
    check(
        error.kind == NODE_FAILED
        and error.node == "GatherInfo"
        and error.attempts == 1,
        "expected the group to fail as one node, after one attempt",
    )
    check(
        error.message == "branch 'hotels': no rooms left on these dates",
        "expected the failure message to name only the failing branch",
    )
    var flights_end = end_of(timeline, "flights")
    check(
        flights_end > returned_ns,
        "expected the run to return before flights finished",
    )
    check(
        end_of(timeline, "weather") < flights_end,
        "expected weather to answer, hotels to fail, and flights to run on",
    )
    check(
        checkpoint.value().levels[0].next_node.or_else(String()) == "GatherInfo"
        and frozen.is_null(forecast)
        and frozen.len(log) == 1,
        "expected the checkpoint at the group, with the state it started with",
    )

    # --- Scenario 5: the same group, streaming.

    print()
    print("=== Scenario 5: streaming branches under run_streaming ===")
    reset()
    graph = trip_graph(three_streaming_services())
    began = perf_counter_ns()
    var run = graph.run_streaming("trip-5", TripPlan.new("Faro"), store)
    var chunks = List[StreamChunk]()
    while True:
        var chunk = run.recv()
        if not chunk:
            break
        chunks.append(chunk.value().copy())
    plan = completed(run^.result())
    timeline = events()
    print_timeline(timeline, began)

    # Tokens grouped by the node name they arrived with, sorted by name.
    var sources = List[String]()
    var tokens = List[List[String]]()
    var lifecycle = List[String]()
    for chunk in chunks:
        if chunk.chunk_type == StreamChunkType.NODE_START:
            lifecycle.append(chunk.node_name)
        if chunk.chunk_type != StreamChunkType.TOKEN:
            continue
        var at = -1
        for i in range(len(sources)):
            if sources[i] == chunk.node_name:
                at = i
        if at < 0:
            sources.append(chunk.node_name)
            tokens.append(List[String]())
            at = len(sources) - 1
        tokens[at].append(chunk.content)
    var by_name = List[Int]()
    for i in range(len(sources)):
        by_name.append(i)
    for i in range(1, len(by_name)):
        var j = i
        while j > 0 and sources[by_name[j]] < sources[by_name[j - 1]]:
            by_name.swap_elements(j, j - 1)
            j -= 1
    print(
        "  Tokens, grouped by the node name they arrived with (each branch's"
        " own stay in order):"
    )
    var names = List[String]()
    var in_order = True
    for i in by_name:
        names.append(sources[i])
        print("    " + padded(sources[i], 18) + " " + " | ".join(tokens[i]))
        in_order = (
            in_order and len(tokens[i]) == 2 and tokens[i][0] == "asking..."
        )
    print(
        "  node_start chunks: "
        + ", ".join(lifecycle)
        + " -- branches are not nodes and get none."
    )
    print("  Summary: " + plan.summary.or_else("(none)"))
    check(
        names
        == [
            String("GatherInfo/flights"),
            String("GatherInfo/hotels"),
            String("GatherInfo/weather"),
        ],
        "expected tokens attributed to GatherInfo/<branch>",
    )
    check(in_order, "expected each branch's tokens in order")
    check(
        lifecycle
        == [
            String("ParseRequest"),
            String("GatherInfo"),
            String("BuildItinerary"),
        ],
        "expected one node_start per node, none per branch",
    )
    check(
        peak_in_flight(timeline) == 3,
        "expected the streaming branches to run at once too",
    )
    check(
        plan.summary.or_else(String())
        == "Faro: LH 401, $612 | Hotel Aurora, $148/night | sunny, 24C",
        "expected the itinerary from the streamed group's answers",
    )

    # --- Step 6: a malformed group is rejected at compile().

    print()
    print(
        "=== Step 6: a malformed group is rejected at compile(), not at runtime"
        " ==="
    )
    try:
        _ = trip_graph(
            ParallelBranches[TripPlan]()
            .fallible_branch("flights", ask_flights)
            .fallible_branch("flights", ask_hotels)
        )
        fail("expected two branches of one name to be refused")
    except e:
        print("  Rejected: " + String(e))
        check(
            String(e)
            == "parallel group 'GatherInfo' has more than one branch named"
            " 'flights'",
            "expected the duplicate branch name to be refused",
        )

    print()
    print(
        "=== Done: three services ran at once, merged in a fixed order, a"
        " failing branch was handled at the group level, and branches"
        " streamed. ==="
    )
    remove_work_dir()


# --- Helpers.


def completed(result: GraphExecutionResult[TripPlan]) raises -> TripPlan:
    if not result.is_completed():
        if result.is_failed():
            fail("expected Completed, got " + String(result.error.value()))
        fail("expected Completed")
    return result.state.value().copy()


def optional_text(value: Optional[String]) -> String:
    """`value` as JSON writes it: quoted, or null."""
    if value:
        return json_string(value.value())
    return "null"


def padded(text: String, width: Int) -> String:
    return text + " " * max(width - text.byte_length(), 0)


def right(text: String, width: Int) -> String:
    return " " * max(width - text.byte_length(), 0) + text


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
