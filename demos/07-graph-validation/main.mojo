"""Compile-time graph validation (STRATA-SPEC-004): every earlier demo's `compile()` call ran the
validator and passed. This one shows it rejecting a graph, and what it takes to pass.

A document review pipeline is built twice from the same four nodes. Only the edges differ.

- **Broken**: `Review` routes back to `Draft` on a plain `add_edge`, and the exit edge to
  `Archive` has a typo (`"Archve"`). `compile()` raises before any node runs, with six errors:
  `STRATA_ERR_DANGLING_EDGE` (the edge names a node that doesn't exist), `STRATA_ERR_ORPHAN` (so
  `Archive` is unreachable), `STRATA_ERR_UNGUARDED_CYCLE` (nothing bounds the `Draft`/`Review`
  loop), and `STRATA_ERR_NO_TERMINAL` for `Draft`, `LegalReview` and `Review` (with the exit
  misspelled, the loop has no way out, so none of them can reach an end).
- **Fixed**: the retry edge becomes an `add_conditional_edge` guarded by a revision count, and the
  typo is fixed. Inside the loop, `Draft` reaches `Review` two ways (through `LegalReview` on the
  first pass, directly after that), both on plain edges. That branch-and-rejoin is fine: the
  validator rejects a cycle only if it is made of plain edges, and every cycle here goes through
  the guarded `Review -> Draft` edge. The graph compiles and runs both paths.
"""

from std.sys import exit, stderr

from strata import (
    ERR_DANGLING_EDGE,
    ERR_NO_TERMINAL,
    ERR_ORPHAN,
    ERR_UNGUARDED_CYCLE,
    InMemoryCheckpointStore,
    StateGraph,
    ValidationError,
    compile_message,
    validate,
)


@fieldwise_init
struct DocumentState(Copyable):
    var title: String
    var revision: Int
    var legal_cleared: Bool
    var approved: Bool
    var archived: Bool
    var trail: List[String]
    """Each node appends its name, so the run shows its path."""


def draft(var s: DocumentState) -> DocumentState:
    s.revision += 1
    s.trail.append("Draft")
    return s^


def legal_review(var s: DocumentState) -> DocumentState:
    s.legal_cleared = True
    s.trail.append("LegalReview")
    return s^


def review(var s: DocumentState) -> DocumentState:
    # Approved once it's survived three drafts.
    s.approved = s.revision >= 3
    s.trail.append("Review")
    return s^


def archive(var s: DocumentState) -> DocumentState:
    s.archived = True
    s.trail.append("Archive")
    return s^


def needs_legal(s: DocumentState) -> Bool:
    return not s.legal_cleared


def needs_revision(s: DocumentState) -> Bool:
    return s.revision < 3


def nodes() -> StateGraph[DocumentState]:
    """The four nodes both versions share."""
    var graph = StateGraph[DocumentState]()
    graph.add_node("Draft", draft)
    graph.add_node("LegalReview", legal_review)
    graph.add_node("Review", review)
    graph.add_node("Archive", archive)
    graph.set_entry_point("Draft")
    return graph^


def main() raises:
    # --- Broken: an unguarded retry loop, and a typo in the exit edge.
    var broken = nodes()
    broken.add_conditional_edge("Draft", "LegalReview", needs_legal)
    broken.add_edge("Draft", "Review")
    broken.add_edge("LegalReview", "Review")
    # Every review sends the document straight back to Draft. Nothing bounds how many times
    # this can fire, so the Draft/Review loop is an unguarded cycle.
    broken.add_edge("Review", "Draft")
    broken.add_edge("Review", "Archve")

    var refusal = String()
    try:
        _ = broken.compile()
        fail("expected the broken graph to fail compilation")
    except e:
        refusal = String(e)

    # compile() raises an Error whose text lists every error. The same errors, as values, come
    # from validate() on the graph's definition, which is what compile() checks.
    var errors = validate(broken.to_definition())

    print("Compilation rejected, as STRATA-SPEC-004 requires:")
    for error in errors:
        print("  " + String(error))

    check(
        refusal == compile_message(errors),
        "compile() refuses with every error validate() finds",
    )
    check(len(errors) == 6, "exactly six errors are reported")
    check(
        has(errors, ERR_DANGLING_EDGE, "Review", "Archve"),
        "the Review -> Archve edge is flagged as dangling",
    )
    check(
        has(errors, ERR_ORPHAN, "Archive", None),
        "Archive is flagged as an orphan node",
    )
    check(
        has(errors, ERR_UNGUARDED_CYCLE, "Review", "Draft"),
        "the Draft/Review loop is flagged as an unguarded cycle",
    )
    var no_terminal = List[String]()
    for error in errors:
        if error.code == ERR_NO_TERMINAL:
            no_terminal.append(error.node)
    check(
        no_terminal == ["Draft", "LegalReview", "Review"],
        "Draft, LegalReview and Review are flagged as having no path to an end",
    )

    # --- Fixed: same nodes, the retry edge guarded, the typo fixed.
    var fixed = nodes()
    # Legal signs off once: the first draft goes through LegalReview, later ones skip it. Both
    # paths rejoin at Review on plain edges.
    fixed.add_conditional_edge("Draft", "LegalReview", needs_legal)
    fixed.add_edge("Draft", "Review")
    fixed.add_edge("LegalReview", "Review")
    # The conditional edge is the "if" (still under three revisions, send it back); the plain
    # edge added right after it is the "else" (approved, file it away). Same
    # declaration-order-wins rule as `04-multi-node-graph`'s shipping branch.
    fixed.add_conditional_edge("Review", "Draft", needs_revision)
    fixed.add_edge("Review", "Archive")
    var graph = fixed.compile()

    print()
    print(
        "Same nodes, fixed: guarded the retry edge and fixed the typo --"
        " compiles clean."
    )

    var store = InMemoryCheckpointStore()
    var initial = DocumentState(
        "Q3 roadmap", 0, False, False, False, List[String]()
    )
    var result = graph.run("roadmap-review-thread", initial^, store)
    if result.is_failed():
        fail("graph execution failed: " + String(result.error.value()))
    check(result.is_completed(), "the run completed")
    ref state = result.state.value()
    print("path: " + " -> ".join(state.trail))
    print(
        "'"
        + state.title
        + "' approved after "
        + String(state.revision)
        + " revision(s), archived: "
        + ("true" if state.archived else "false")
    )
    check(
        state.revision == 3 and state.approved and state.archived,
        "the guarded loop ran three times and exited",
    )
    check(
        state.trail
        == [
            "Draft",
            "LegalReview",
            "Review",
            "Draft",
            "Review",
            "Draft",
            "Review",
            "Archive",
        ],
        (
            "both branches into Review were taken: through LegalReview once,"
            " directly twice"
        ),
    )


def has(
    errors: List[ValidationError],
    code: String,
    node: String,
    related: Optional[String],
) -> Bool:
    """Whether `errors` holds one with this code, node and related node."""
    for error in errors:
        if error.code != code or error.node != node:
            continue
        if Bool(error.related_node) != Bool(related):
            continue
        if not related or error.related_node.value() == related.value():
            return True
    return False


def check(ok: Bool, claim: String):
    """Exits with code 1 when a claim the demo makes turns out false."""
    if not ok:
        fail(claim)


def fail(what: String):
    print("check failed: " + what, file=stderr)
    exit(1)
