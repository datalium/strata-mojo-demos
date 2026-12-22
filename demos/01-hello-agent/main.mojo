"""The smallest possible Strata agent: a single-node graph that reads `name` from its state and
writes a `greeting`. No tools, no streaming, no interruption: just `StateGraph` -> `compile()` ->
`run()`.
"""

from std.sys import exit, stderr

from strata import InMemoryCheckpointStore, StateGraph


@fieldwise_init
struct HelloState(Copyable):
    var name: String
    var greeting: Optional[String]


def greet(var state: HelloState) -> HelloState:
    state.greeting = "Hello, " + state.name + "!"
    return state^


def main() raises:
    var builder = StateGraph[HelloState]()
    builder.add_node("Greet", greet)
    # compile() checks the graph's structure, and raises if it is broken.
    var graph = builder.compile()

    # A run of a thread takes a CheckpointStore. A run writes a checkpoint only where it stops
    # early (an interrupt or a failure), and this one never does, so the store stays empty.
    var store = InMemoryCheckpointStore()
    var result = graph.run("hello-thread", HelloState("World", None), store)

    if result.is_failed():
        fail("graph execution failed: " + String(result.error.value()))
    check(result.is_completed(), "the run completed")
    print(result.state.value().greeting.value())
    check(
        not store.load("hello-thread"),
        "a run that completes saves no checkpoint",
    )


def check(ok: Bool, claim: String):
    """Exits with code 1 when a claim the demo makes turns out false."""
    if not ok:
        fail(claim)


def fail(what: String):
    print("check failed: " + what, file=stderr)
    exit(1)
