"""Multi-node graphs: a "diamond" shaped graph combining a linear chain (`add_edge`) with a
conditional branch (`add_conditional_edge`) that converges back to a shared node: the first graph
in this suite with more than one node.

`CalculateSubtotal` -> `ApplyDiscount` -> (branch on order size) -> `TagBulkShipping` or
`TagStandardShipping` -> `FormatReceipt`.

Also demonstrates that execution order comes from edges and the entry point, not from the order
nodes are added: nodes are deliberately added out of run order below, and `set_entry_point`
overrides the "first node added" default that `01-hello-agent` relies on.

The graph runs once per sample order and checks that each took the branch it should, exiting with
code 1 if not.
"""

from std.sys import exit, stderr

from strata import InMemoryCheckpointStore, StateGraph


@fieldwise_init
struct OrderState(Copyable):
    var item: String
    var quantity: Int
    var unit_price: Float64
    var subtotal: Optional[Float64]
    var discount: Optional[Float64]
    var total: Optional[Float64]
    var shipping_note: Optional[String]
    var receipt: Optional[String]


def order(quantity: Int) -> OrderState:
    """A widget order at $9.50 a unit, before any node has run."""
    return OrderState("widget", quantity, 9.50, None, None, None, None, None)


def format_receipt(var state: OrderState) raises -> OrderState:
    # A handler that raises fails the run at its node. These can't, given the edges, but a
    # handler can't capture anything, so the state is all it can check.
    var receipt = (
        String(state.quantity)
        + "x "
        + state.item
        + " @ "
        + dollars(state.unit_price)
        + " = "
        + dollars(needed(state.subtotal, "CalculateSubtotal"))
        + " (- "
        + dollars(needed(state.discount, "ApplyDiscount"))
        + " discount) => "
        + dollars(needed(state.total, "ApplyDiscount"))
        + " ["
        + needed_text(state.shipping_note, "a shipping tag")
        + "]"
    )
    state.receipt = receipt
    return state^


def calculate_subtotal(var state: OrderState) -> OrderState:
    state.subtotal = Float64(state.quantity) * state.unit_price
    return state^


def apply_discount(var state: OrderState) raises -> OrderState:
    var subtotal = needed(state.subtotal, "CalculateSubtotal")
    # Orders of $100+ get a flat 10% off.
    var discount = subtotal * 0.10 if subtotal >= 100.0 else 0.0
    state.discount = discount
    state.total = subtotal - discount
    return state^


def tag_bulk_shipping(var state: OrderState) -> OrderState:
    state.shipping_note = String("bulk order, ships via freight")
    return state^


def tag_standard_shipping(var state: OrderState) -> OrderState:
    state.shipping_note = String("standard shipping")
    return state^


def ships_freight(state: OrderState) -> Bool:
    """10+ units ship freight."""
    return state.quantity >= 10


def main() raises:
    var builder = StateGraph[OrderState]()
    # `FormatReceipt` is added first. Without `set_entry_point` below it would become the entry
    # point (the "first node added" rule) and the graph would format a receipt from a
    # half-filled state before anything computed a subtotal.
    builder.add_node("FormatReceipt", format_receipt)
    builder.add_node("CalculateSubtotal", calculate_subtotal)
    builder.add_node("ApplyDiscount", apply_discount)
    builder.add_node("TagBulkShipping", tag_bulk_shipping)
    builder.add_node("TagStandardShipping", tag_standard_shipping)
    builder.set_entry_point("CalculateSubtotal")
    builder.add_edge("CalculateSubtotal", "ApplyDiscount")
    # The conditional edge is the "if" (10+ units ships freight); the plain edge added right
    # after it is the "else". `run` tries a node's edges in the order they were added and takes
    # the first that matches, so a plain edge added after conditional ones is the default
    # branch. This condition (quantity) is independent of `ApplyDiscount`'s dollar threshold, so
    # the two sample orders below each take a different combination.
    builder.add_conditional_edge(
        "ApplyDiscount", "TagBulkShipping", ships_freight
    )
    builder.add_edge("ApplyDiscount", "TagStandardShipping")
    builder.add_edge("TagBulkShipping", "FormatReceipt")
    builder.add_edge("TagStandardShipping", "FormatReceipt")
    var graph = builder.compile()

    var store = InMemoryCheckpointStore()
    # Each order names the branch it must take, so the run proves both fire.
    var threads = ["bulk-order-thread", "standard-order-thread"]
    var quantities = [12, 3]
    var expected = ["bulk order, ships via freight", "standard shipping"]

    for i in range(2):
        var result = graph.run(threads[i], order(quantities[i]), store)
        if result.is_failed():
            fail("graph execution failed: " + String(result.error.value()))
        check(result.is_completed(), String(threads[i]) + " completed")
        ref state = result.state.value()
        print(state.receipt.value())
        check(
            state.shipping_note and state.shipping_note.value() == expected[i],
            String(threads[i]) + " took the wrong branch",
        )


def needed(value: Optional[Float64], node: String) raises -> Float64:
    if not value:
        raise Error(node + " runs before this node")
    return value.value()


def needed_text(value: Optional[String], what: String) raises -> String:
    if not value:
        raise Error(what + " runs before this node")
    return value.value()


def dollars(amount: Float64) -> String:
    """`$` and the amount to the cent, as Rust's `${:.2}` writes it."""
    var cents = Int(round(amount * 100.0))
    var rest = cents % 100
    return (
        "$"
        + String(cents // 100)
        + "."
        + ("0" if rest < 10 else "")
        + String(rest)
    )


def check(ok: Bool, claim: String):
    """Exits with code 1 when a claim the demo makes turns out false."""
    if not ok:
        fail(claim)


def fail(what: String):
    print("check failed: " + what, file=stderr)
    exit(1)
