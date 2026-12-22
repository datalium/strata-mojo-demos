"""Backpressure (STRATA-SPEC-001), through the real engine.

What happens when a node produces output faster than the consumer reads it? The spec's claim is that the stream channel is bounded at 1024 chunks and that a
full channel *pauses the node* rather than dropping tokens or growing without limit. This demo
proves it through the real engine (`add_streaming_node` + `run_streaming`) by running a flood node
against three deliberately bad consumers:

1. **Stalled**: the consumer doesn't read at all. The node must freeze at exactly the channel's
   capacity (1023 tokens + the engine's `node_start` chunk = 1024 queued chunks), still be
   running, and lose nothing once the consumer finally drains.
2. **Slow**: the consumer reads in bursts with pauses between. The node's lead over the consumer
   must never exceed the capacity, for the whole run.
3. **Abandoned**: the consumer stops reading while the node is frozen:
   - it drops the run: the pending emit raises `ChannelClosed`, the node stops, and the rest of
     the graph runs;
   - it keeps the run but never reads again (a stuck UI thread, say): nothing frees a slot, so the
     caller cancels the run's token (`design/17-Async-Execution.md`). The run ends cancelled at
     `Flood` with a resumable `cancelled` checkpoint, and ending the run closes the stream, which
     releases the blocked emit.

Everything is deterministic and offline: the "flood" is a loop counting up to 20 000, and every
token carries its own sequence number so the consumer can prove none went missing or arrived out
of order. The demo asserts on counts, not on wall-clock time.

A streaming run goes on a thread of its own, and a handler can't capture, so the demo watches the
producer through a `Progress` on the heap whose address is in the state, as the engine's own tests
do: the number of emits that have *returned* (a blocked emit hasn't), and how the handler ended.
"""

from std.atomic import Atomic
from std.ffi import c_int, external_call
from std.memory import Pointer
from std.sys import exit, size_of, stderr
from std.time import perf_counter_ns, sleep

from strata import (
    CANCEL_REQUESTED,
    DEFAULT_CHANNEL_CAPACITY,
    CancellationToken,
    CheckpointStore,
    CompiledGraph,
    InMemoryCheckpointStore,
    RunOptions,
    StateGraph,
    StreamChunkType,
    StreamContext,
    StreamingRun,
)

comptime TOTAL_TOKENS = 20_000
"""Enough tokens to overflow the channel ~19 times over."""

comptime FROZEN_AT = DEFAULT_CHANNEL_CAPACITY - 1
"""The engine sends a `node_start` chunk before the node body runs, and that chunk occupies one of
the 1024 slots, so a stalled node can only get this many tokens out before its next send waits."""

comptime PATIENCE_NS = 10_000_000_000
"""How long the demo waits for anything before it fails instead of hanging."""

# How the flood handler ended, in `Progress.exited`.
comptime RUNNING = 0
comptime RETURNED = 1
comptime CHANNEL_CLOSED = 2
comptime OTHER_ERROR = 3


struct Progress(Movable):
    """Watches the producer from outside while it runs (node state is only visible once the run
    ends). Never freed: a handler may still hold its address when its scenario ends.
    """

    var emitted: Atomic[Int]
    """Emits that have returned."""
    var exited: Atomic[Int]
    """How the handler's body ended: `RUNNING` until it has."""
    var summarized: Atomic[Int]
    """What `Summarize` saw as `sent`, or -1 until it runs."""

    def __init__(out self):
        self.emitted = Atomic[Int](0)
        self.exited = Atomic[Int](RUNNING)
        self.summarized = Atomic[Int](-1)


def new_progress() -> Int:
    var address = external_call["malloc", Int](size_of[Progress]())
    progress(address).unsafe_write(Progress())
    return address


def progress(address: Int) -> Pointer[Progress, MutAnyOrigin]:
    return Pointer[Progress, MutAnyOrigin](unsafe_from_address=address)


def emitted(address: Int) -> Int:
    return progress(address)[].emitted.load()


def exited(address: Int) -> Int:
    return progress(address)[].exited.load()


def how(exit_code: Int) -> String:
    if exit_code == RETURNED:
        return "returned"
    if exit_code == CHANNEL_CLOSED:
        return "ChannelClosed"
    if exit_code == OTHER_ERROR:
        return "another error"
    return "still running"


@fieldwise_init
struct FloodState(Copyable, Defaultable):
    var total: Int
    var sent: Int
    var summary: String
    var progress: Int
    """The address of the scenario's `Progress`."""

    def __init__(out self):
        self = Self(0, 0, String(), 0)

    @staticmethod
    def new(total: Int, progress: Int) -> Self:
        return Self(total, 0, String(), progress)


# --- The graph: Flood (a streaming node) -> Summarize.


def flood(var state: FloodState, stream: StreamContext) raises -> FloodState:
    """Emits `total` tokens as fast as it can, token *i* being the text `i`. `emit_token` waits
    while the channel is full, and raises `ChannelClosed` once the stream is closed: then it
    stops."""
    ref p = progress(state.progress)[]
    for i in range(state.total):
        try:
            stream.emit_token(String(i))
        except e:
            p.exited.store(
                CHANNEL_CLOSED if String(e) == "ChannelClosed" else OTHER_ERROR
            )
            state.sent = p.emitted.load()
            return state^
        _ = p.emitted.fetch_add(1)
    p.exited.store(RETURNED)
    state.sent = p.emitted.load()
    return state^


def summarize(var state: FloodState) raises -> FloodState:
    state.summary = (
        "Flood emitted "
        + String(state.sent)
        + " of "
        + String(state.total)
        + " tokens"
    )
    progress(state.progress)[].summarized.store(state.sent)
    return state^


def build_graph() raises -> CompiledGraph[FloodState]:
    var graph = StateGraph[FloodState]()
    graph.add_streaming_node("Flood", flood)
    graph.add_node("Summarize", summarize)
    graph.add_edge("Flood", "Summarize")
    return graph.compile()


# --- The consumers.


@fieldwise_init
struct Drained(Copyable):
    """What a consumer saw while draining a whole run."""

    var tokens: Int
    var in_order: Bool
    var node_starts: Int
    var node_ends: Int
    var max_lead: Int
    """The largest number of tokens the producer had emitted beyond what the consumer had read,
    sampled every time the consumer read one."""
    var elapsed_ms: Int


def drain[
    Store: CheckpointStore, origin: MutOrigin
](
    mut run: StreamingRun[FloodState, Store, origin],
    address: Int,
    every: Int = 0,
    pause_ms: Int = 0,
) -> Drained:
    """Reads every chunk until the run's stream ends. With `every`, sleeps `pause_ms` after every
    `every` tokens."""
    var started = perf_counter_ns()
    var drained = Drained(0, True, 0, 0, 0, 0)
    while True:
        var chunk = run.recv()
        if not chunk:
            break
        ref c = chunk.value()
        if c.chunk_type == StreamChunkType.NODE_START:
            drained.node_starts += 1
        elif c.chunk_type == StreamChunkType.NODE_END:
            drained.node_ends += 1
        elif c.chunk_type == StreamChunkType.TOKEN:
            if c.content != String(drained.tokens):
                drained.in_order = False
            drained.tokens += 1
            drained.max_lead = max(
                drained.max_lead, emitted(address) - drained.tokens
            )
            if every > 0 and drained.tokens % every == 0:
                sleep(Float64(pause_ms) / 1000)
        else:
            # `Flood` isn't fallible, so nothing here retries or fails.
            fail("unexpected " + c.chunk_type + " chunk: " + c.content)
    drained.elapsed_ms = Int((perf_counter_ns() - started) // 1_000_000)
    return drained^


def let_go[
    Store: CheckpointStore, origin: MutOrigin
](var run: StreamingRun[FloodState, Store, origin]):
    """Drops `run` without its result: its stream is closed, and the run waited for.
    """
    pass


def wait_until_frozen(address: Int) raises:
    """Polls until the producer has filled the channel. A slow machine only delays this.
    """
    var started = perf_counter_ns()
    while emitted(address) < FROZEN_AT:
        if perf_counter_ns() - started > PATIENCE_NS:
            fail("timed out waiting for the flood node to fill the channel")
        sleep(0.001)


def wait_until_exited(address: Int):
    var started = perf_counter_ns()
    while exited(address) == RUNNING:
        if perf_counter_ns() - started > PATIENCE_NS:
            fail("timed out waiting for the flood handler to end")
        sleep(0.001)


# --- The scenarios.


def main() raises:
    var graph = build_graph()
    var store = InMemoryCheckpointStore()

    # --- Scenario 1: a stalled consumer. ---

    print("=== Scenario 1: the consumer stalls (reads nothing) ===")
    var p1 = new_progress()
    var run = graph.run_streaming(
        "stalled", FloodState.new(TOTAL_TOKENS, p1), store
    )
    # Deliberately do not read. Wait for the producer to run out of room, then give it a generous
    # window in which to (wrongly) make more progress.
    wait_until_frozen(p1)
    sleep(0.3)
    var frozen = emitted(p1)
    print(
        "  Consumer has read nothing. The flood node wants to emit "
        + String(TOTAL_TOKENS)
        + " tokens; after 300 ms it has emitted "
        + String(frozen)
        + "."
    )
    print(
        "  The channel is full: capacity "
        + String(DEFAULT_CHANNEL_CAPACITY)
        + " = the engine's node_start + "
        + String(frozen)
        + " tokens."
    )
    check(
        frozen == FROZEN_AT,
        (
            "a stalled consumer must freeze the producer at exactly capacity -"
            " 1 tokens"
        ),
    )
    check(
        exited(p1) == RUNNING, "the node must be paused, not finished or dead"
    )
    print("  The node is still running -- paused in emit_token, not dropping.")

    print("  Now the consumer starts reading...")
    var drained = drain(run, p1)
    var result = run^.result()
    check(result.is_completed(), "expected the run to complete")
    var state = result.state.take()
    print(
        "  Received "
        + String(drained.tokens)
        + " tokens in order: "
        + yes(drained.in_order)
        + ". Lifecycle chunks: "
        + String(drained.node_starts)
        + " node_start, "
        + String(drained.node_ends)
        + " node_end (one pair per node)."
    )
    print("  " + state.summary)
    check(drained.tokens == TOTAL_TOKENS, "tokens were dropped")
    check(drained.in_order, "tokens arrived out of order")
    check(
        drained.node_starts == 2 and drained.node_ends == 2,
        "expected one node_start/node_end pair per node",
    )
    check(state.sent == TOTAL_TOKENS, "the node did not finish emitting")
    print(
        "  Nothing lost: pausing the node cost time, not data ("
        + String(TOTAL_TOKENS)
        + " tokens is "
        + String(TOTAL_TOKENS // DEFAULT_CHANNEL_CAPACITY)
        + "x the channel)."
    )
    print()

    # --- Scenario 2: a slow consumer. ---

    print(
        "=== Scenario 2: the consumer is slow (reads 250 tokens, then naps 1"
        " ms) ==="
    )
    var p2 = new_progress()
    var slow = graph.run_streaming(
        "slow", FloodState.new(TOTAL_TOKENS, p2), store
    )
    drained = drain(slow, p2, every=250, pause_ms=1)
    result = slow^.result()
    check(result.is_completed(), "expected the run to complete")
    state = result.state.take()
    print(
        "  Received "
        + String(drained.tokens)
        + " tokens in order: "
        + yes(drained.in_order)
        + ", in "
        + String(drained.elapsed_ms)
        + " ms."
    )
    print(
        "  Largest lead the producer ever had over the consumer: "
        + String(drained.max_lead)
        + " tokens (capacity "
        + String(DEFAULT_CHANNEL_CAPACITY)
        + ")."
    )
    print("  " + state.summary)
    check(drained.tokens == TOTAL_TOKENS, "tokens were dropped")
    check(drained.in_order, "tokens arrived out of order")
    check(
        drained.max_lead <= DEFAULT_CHANNEL_CAPACITY,
        "the producer got further ahead of the consumer than the channel holds",
    )
    check(
        drained.max_lead >= DEFAULT_CHANNEL_CAPACITY // 2,
        "the producer never got far ahead, so this scenario proved nothing",
    )
    print(
        "  The producer ran flat out and hit the wall over and over; it never"
        " got more than "
        + String(DEFAULT_CHANNEL_CAPACITY)
        + " tokens ahead."
    )
    print()

    # --- Scenario 3: the consumer walks away while the node is frozen. ---

    print(
        "=== Scenario 3: the consumer walks away while the node is frozen ==="
    )
    print("  a) It drops the run:")
    var p3 = new_progress()
    var dropped = graph.run_streaming(
        "dropped", FloodState.new(TOTAL_TOKENS, p3), store
    )
    wait_until_frozen(p3)
    sleep(0.1)
    check(exited(p3) == RUNNING, "the frozen node must still be waiting")
    print(
        "  The node is frozen at "
        + String(FROZEN_AT)
        + " tokens. Dropping the run without reading or asking for its"
        " result..."
    )
    # Dropping a StreamingRun closes its stream and waits for the run to end. `let_go` takes it,
    # so it is dropped right there.
    let_go(dropped^)
    var summarized = progress(p3)[].summarized.load()
    print(
        "  The pending emit_token raised "
        + how(exited(p3))
        + "; the node stopped, and the graph ran to the end: Summarize saw"
        " Flood emitted "
        + String(summarized)
        + " of "
        + String(TOTAL_TOKENS)
        + " tokens."
    )
    check(
        exited(p3) == CHANNEL_CLOSED,
        "expected the pending emit to raise ChannelClosed",
    )
    check(
        summarized == FROZEN_AT,
        (
            "expected Summarize to run, and the failed emit not to sneak one"
            " more token through"
        ),
    )

    print()
    print("  b) It keeps the run but never reads again:")
    var p4 = new_progress()
    var token = CancellationToken()
    var abandoned = graph.run_streaming_with(
        "abandoned",
        FloodState.new(TOTAL_TOKENS, p4),
        store,
        RunOptions().with_cancellation(token),
    )
    wait_until_frozen(p4)
    sleep(0.3)
    check(emitted(p4) == FROZEN_AT, "the frozen node must not make progress")
    check(exited(p4) == RUNNING, "the frozen node must still be waiting")
    print(
        "  The node is frozen at "
        + String(FROZEN_AT)
        + " tokens, and 300 ms later still waiting in emit_token. Nothing"
        " reads, so nothing will free a slot."
    )
    print("  The caller gives up and cancels the run's token.")
    token.cancel()
    # Nobody reads: the run ends by itself, and its end closes the stream, which releases the
    # handler blocked in emit_token.
    wait_until_exited(p4)
    print(
        "  The run ended without anyone reading, and closed its stream: the"
        " blocked emit_token raised "
        + how(exited(p4))
        + " and the handler emitted nothing more ("
        + String(emitted(p4))
        + " tokens)."
    )
    check(
        exited(p4) == CHANNEL_CLOSED and emitted(p4) == FROZEN_AT,
        "expected the blocked emit to raise ChannelClosed once the run ended",
    )
    # What was already queued is still readable: the stream ended, it wasn't torn down.
    var leftover = drain(abandoned, p4)
    var stopped = abandoned^.result()
    check(stopped.is_cancelled(), "expected the cancelled run to end cancelled")
    ref cancellation = stopped.cancellation.value()
    print(
        "  The run ended cancelled ("
        + cancellation.reason
        + ") at '"
        + cancellation.node
        + "'."
    )
    print(
        "  The "
        + String(leftover.tokens)
        + " tokens already queued are still readable; the stream ends with "
        + String(leftover.node_starts)
        + " node_start and "
        + String(leftover.node_ends)
        + " node_end (a cancelled node gets none)."
    )
    check(
        cancellation.reason == CANCEL_REQUESTED
        and cancellation.node == "Flood",
        "expected the run to stop at Flood because it was asked to",
    )
    check(
        leftover.tokens == FROZEN_AT
        and leftover.in_order
        and leftover.node_starts == 1
        and leftover.node_ends == 0,
        "expected the queued tokens and no node_end",
    )
    var checkpoint = store.load("abandoned")
    if not checkpoint:
        fail("expected a cancelled checkpoint")
    ref level = checkpoint.value().levels[0]
    print(
        "  The store holds a '"
        + level.status
        + "' checkpoint at '"
        + level.next_node.or_else("nowhere")
        + "': a resume would re-enter Flood with its starting state."
    )
    check(
        level.status == "cancelled" and level.next_node.or_else("") == "Flood",
        "expected a cancelled checkpoint at Flood",
    )
    print(
        "  So a producer blocked on an abandoned stream is released either way:"
        " by the consumer dropping the run, or by the run ending."
    )
    print()

    print(
        "=== Done: the 1024-chunk channel paused the producer instead of"
        " dropping tokens, never let it run further ahead than its capacity,"
        " and an abandoned producer was released. ==="
    )


# --- Helpers.


def yes(ok: Bool) -> String:
    return "true" if ok else "false"


def check(ok: Bool, what: String):
    if not ok:
        fail(what)


def fail(what: String):
    print("check failed: " + what, file=stderr)
    exit(1)
