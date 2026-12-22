"""`strata graph validate` as a CI gate (STRATA-SPEC-004's other entry point).

`compile()` rejects a structurally broken graph at startup -- but that is a check you only get by
*running* the program. CI wants the same verdict without running anything, from a file:
`strata graph validate --path graphs/`.

The path from code to that file is `StateGraph.to_definition()`, which exports a graph's structure
**without validating it**, and `definition_to_json`. (`compile()` can't be the export step: it
refuses to hand back a broken graph, and a broken graph is exactly what the gate exists to catch.)

Seven graphs live in one "repo", the twins' seven: four healthy ones and three that each break a
different STRATA-SPEC-004 rule. What the scenarios show:

1. **A broken pull request** -- all seven are exported to `graphs/*.json` and the real `strata`
   binary checks the folder in one call. It reports every file, names each error, and exits
   non-zero. The demo also checks that for every graph the CLI and `compile()` return the *same*
   diagnostics.
2. **A trap the export avoids** -- the edges the executor routes over don't include a recovery
   policy's fallback, so with them alone a node reachable only through the fallback looks like an
   orphan. `to_definition()` adds the fallback route, so the CLI agrees with `compile()`.
3. **An interrupt boundary in the file** -- payout-approval's `Approve` node is a boundary with a
   reject route. The export marks it (`"interrupt"`, `schema_version` 1.6.0) and
   `strata graph view` says so.
4. **The fix** -- the same seven graphs with three small changes: exit 0, and all seven really
   do compile.
5. **When the gate can't check** -- a file that isn't a graph, a hand edit that leaves a reject
   route on a node that is no longer a boundary, an empty folder, a mistyped path. All exit 2,
   never a silent pass.

The `strata` CLI is the release binary of `datalium/strata`: put it on the `PATH` as `strata`, or
set `STRATA_BIN` to its path. Pass `--out <dir>` to keep the final export: the Rust and .NET twins
write byte-identical files for these seven graphs, so `diff` against their folders is the
cross-language check.
"""

from std.ffi import external_call
from std.os import getenv, makedirs, remove
from std.subprocess import run
from std.sys import argv, exit, stderr

from strata import (
    FAILURE_CONDITION,
    REJECT_CONDITION,
    GraphDefinition,
    GraphEdgeDefinition,
    JsonDocument,
    NodeError,
    RecoveryPolicy,
    StateGraph,
    compile_message,
    definition_to_json,
    json_text,
    parse_json,
    read_graph_definition,
    read_json_file,
    validate,
)


@fieldwise_init
struct Run(Copyable):
    """One state type for every graph: nothing here ever *runs*, only the shape matters.
    """

    var attempt: Int


def node(var run: Run) -> Run:
    return run^


def fallible_node(var run: Run) raises NodeError -> Run:
    return run^


def under_three(s: Run) -> Bool:
    return s.attempt < 3


def under_two(s: Run) -> Bool:
    return s.attempt < 2


def first_attempt(s: Run) -> Bool:
    return s.attempt == 0


comptime GRAPHS = [
    "order-pipeline",
    "document-review",
    "support-desk",
    "refund-flow",
    "report-builder",
    "import-job",
    "payout-approval",
]
"""The twins' graphs, in their order."""

comptime CLI_RELEASE = "https://github.com/datalium/strata/releases/tag/v1.0.0"
"""Where the `strata` binary for each platform is published."""


def broken_code(name: String) -> String:
    """The broken version's diagnostic: one STRATA-SPEC-004 rule each, or empty.
    """
    if name == "refund-flow":
        return "STRATA_ERR_UNGUARDED_CYCLE"
    if name == "report-builder":
        return "STRATA_ERR_ORPHAN"
    if name == "import-job":
        return "STRATA_ERR_MISSING_ENTRY"
    return String()


def build(name: String, fixed: Bool) raises -> StateGraph[Run]:
    """Builds a graph. `fixed` picks the broken (False) or fixed (True) version; the healthy
    graphs ignore it."""
    var graph = StateGraph[Run]()
    if name == "order-pipeline":
        # `ManualReview` is reachable only through `Charge`'s fallback: no ordinary edge enters it.
        graph.add_node("Validate", node)
        graph.add_fallible_node("Charge", fallible_node)
        graph.add_node("Ship", node)
        graph.add_node("ManualReview", node)
        graph.add_edge("Validate", "Charge")
        graph.add_edge("Charge", "Ship")
        graph.set_recovery_policy(
            "Charge", RecoveryPolicy.retry(2).with_fallback("ManualReview")
        )
    elif name == "document-review":
        # A retry loop that is bounded by a runtime predicate.
        graph.add_node("Draft", node)
        graph.add_node("Review", node)
        graph.add_node("Publish", node)
        graph.add_edge("Draft", "Review")
        graph.add_conditional_edge("Review", "Draft", under_three)
        graph.add_edge("Review", "Publish")
    elif name == "support-desk":
        # A supervisor branching to two agents that rejoin.
        graph.add_node("Triage", node)
        graph.add_node("Billing", node)
        graph.add_node("Tech", node)
        graph.add_node("Close", node)
        graph.add_conditional_edge("Triage", "Billing", first_attempt)
        graph.add_edge("Triage", "Tech")
        graph.add_edge("Billing", "Close")
        graph.add_edge("Tech", "Close")
    elif name == "refund-flow":
        # Broken: `Approve` loops back to `Request` on a plain edge, so nothing bounds the loop.
        # Fixed: the edge gets a predicate.
        graph.add_node("Request", node)
        graph.add_node("Approve", node)
        graph.add_node("Payout", node)
        graph.add_edge("Request", "Approve")
        if fixed:
            graph.add_conditional_edge("Approve", "Request", under_two)
        else:
            graph.add_edge("Approve", "Request")
        graph.add_edge("Approve", "Payout")
    elif name == "report-builder":
        # Broken: `Archive` is added but nothing leads to it. Fixed: `Render` does.
        graph.add_node("Collect", node)
        graph.add_node("Render", node)
        graph.add_node("Archive", node)
        graph.add_edge("Collect", "Render")
        if fixed:
            graph.add_edge("Render", "Archive")
    elif name == "import-job":
        # Broken: the entry point names a node that doesn't exist. Fixed: it doesn't.
        graph.add_node("Fetch", node)
        graph.add_node("Store", node)
        graph.add_edge("Fetch", "Store")
        if not fixed:
            graph.set_entry_point("Load")
    elif name == "payout-approval":
        # A human approves a payout. `Approve` is an interrupt boundary: a rejection continues
        # at `Refuse`, which no ordinary edge enters. The export writes `interrupt` on `Approve`
        # and the route as an `on_reject` edge.
        graph.add_node("Prepare", node)
        graph.add_node("Approve", node)
        graph.add_node("Pay", node)
        graph.add_node("Refuse", node)
        graph.add_edge("Prepare", "Approve")
        graph.add_edge("Approve", "Pay")
        graph.add_interrupt_boundary_with_reject("Approve", "Refuse")
    else:
        raise Error("no graph named " + name)
    return graph^


def compile_codes(name: String, fixed: Bool) raises -> List[String]:
    """The error codes `compile()` reports for a graph; empty if it compiles."""
    var graph = build(name, fixed)
    var refusal: String
    try:
        _ = graph.compile()
        return List[String]()
    except e:
        refusal = String(e)
    # compile() raises one Error listing every error; validate() on the definition it checks
    # gives the same errors as values.
    var errors = validate(graph.to_definition())
    check(
        refusal == compile_message(errors),
        name + ": compile() refuses with what validate() finds",
    )
    var codes = List[String]()
    for error in errors:
        codes.append(error.code)
    return codes^


def pretty(compact: String) -> String:
    """Compact JSON re-indented as serde_json's `to_string_pretty` and .NET write it: 2-space
    indent, `": "` after a key, `[]` and `{}` when empty, and a final newline. The same bytes the
    twins write."""
    var bytes = compact.as_bytes()
    var out = String()
    var depth = 0
    var in_string = False
    var i = 0
    while i < len(bytes):
        var c = Int(bytes[i])
        var ch = chr(c) if c < 128 else String(compact[byte = i : i + 1])
        if in_string:
            out += ch
            if c == ord("\\"):
                out += String(compact[byte = i + 1 : i + 2])
                i += 1
            elif c == ord('"'):
                in_string = False
        elif c == ord('"'):
            out += ch
            in_string = True
        elif c == ord("{") or c == ord("["):
            var close = ord("}") if c == ord("{") else ord("]")
            if i + 1 < len(bytes) and Int(bytes[i + 1]) == close:
                out += ch + chr(close)
                i += 1
            else:
                depth += 1
                out += ch + "\n" + "  " * depth
        elif c == ord("}") or c == ord("]"):
            depth -= 1
            out += "\n" + "  " * depth + ch
        elif c == ord(","):
            out += ",\n" + "  " * depth
        elif c == ord(":"):
            out += ": "
        else:
            out += ch
        i += 1
    return out + "\n"


def to_json(definition: GraphDefinition) raises -> String:
    return pretty(definition_to_json(definition))


def write_file(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def read_file(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def export_all(dir: String, fixed: Bool) raises:
    """Writes every graph's export to `dir/<name>.json`, *without* compiling it.
    """
    makedirs(dir, exist_ok=True)
    for name in materialize[GRAPHS]():
        write_file(
            dir + "/" + name + ".json",
            to_json(build(name, fixed).to_definition()),
        )


def quote(text: String) -> String:
    """`text` as one single-quoted shell word."""
    return "'" + text.replace("'", "'\\''") + "'"


def cli() -> String:
    """The `strata` binary: `STRATA_BIN` if set, else `strata` on the `PATH`."""
    return getenv("STRATA_BIN", "strata")


@fieldwise_init
struct Output(Movable):
    var code: Int
    var stdout: String
    var stderr: String


def strata(cwd: String, args: String) raises -> Output:
    """`strata <args>` run from `cwd`, so paths in its report are short and relative. Its output
    goes through files beside `cwd`: `run` gives back stdout only, and not the exit code.
    """
    var out = cwd + "/.strata-stdout"
    var err = cwd + "/.strata-stderr"
    var code = run(
        "cd "
        + quote(cwd)
        + " && "
        + quote(cli())
        + " "
        + args
        + " >"
        + quote(out)
        + " 2>"
        + quote(err)
        + "; echo $?"
    )
    var result = Output(Int(code.strip()), read_file(out), read_file(err))
    remove(out)
    remove(err)
    return result^


def prepare_cli(root: String) raises:
    """Checks that the CLI starts, and says which version the demo drives."""
    var version = strata(root, "--version")
    if version.code != 0:
        fail(
            "could not run `"
            + cli()
            + "` ("
            + String(version.stderr.strip())
            + "). Download the strata CLI for your platform from "
            + CLI_RELEASE
            + " and put it on the PATH as `strata`, or set STRATA_BIN to its"
            " path"
        )
    print("Using the strata CLI: " + String(version.stdout.strip()) + "\n")


struct Gate(Movable):
    """What CI sees: the exit code, the human report, and the JSON report."""

    var code: Int
    var human: String
    var stderr: String
    var json: JsonDocument
    var has_json: Bool
    """False when the CLI wrote no JSON: it could not check the path at all."""

    def __init__(out self, root: String, path: String) raises:
        var human = strata(root, "graph validate --path " + quote(path))
        var report = strata(root, "graph validate --json --path " + quote(path))
        self.code = human.code
        self.human = human.stdout
        self.stderr = String(human.stderr.strip())
        self.has_json = report.stdout.strip().byte_length() > 0
        self.json = parse_json(
            report.stdout
        ) if self.has_json else JsonDocument()

    def count(self, key: String) raises -> Int:
        if not self.has_json:
            return -1
        return self.json.int(self.json.get(self.json.root, key))

    def codes(self, name: String) raises -> List[String]:
        """The error codes the CLI reported for `name.json`."""
        var graphs = self.json.get(self.json.root, "graphs")
        for i in range(self.json.len(graphs)):
            var entry = self.json.item(graphs, i)
            var path = self.json.string(self.json.get(entry, "path"))
            if path == name + ".json" or path.endswith("/" + name + ".json"):
                var codes = List[String]()
                var errors = self.json.find(entry, "errors")
                if errors >= 0 and not self.json.is_null(errors):
                    for j in range(self.json.len(errors)):
                        var e = self.json.item(errors, j)
                        codes.append(self.json.string(self.json.get(e, "code")))
                return codes^
        fail("the CLI report has no entry for " + name)
        return List[String]()


def main() raises:
    var args = argv()
    var keep = String()
    for i in range(len(args) - 1):
        if args[i] == "--out":
            keep = String(args[i + 1])

    var pid = external_call["getpid", Int32]()
    var root = (
        getenv("TMPDIR", "/tmp").rstrip("/")
        + "/strata-graph-gate-"
        + String(pid)
    )
    _ = run("rm -rf " + quote(root))
    makedirs(root, exist_ok=True)
    var graphs = root + "/graphs"

    prepare_cli(root)

    # 1. A broken pull request ------------------------------------------------
    print(
        "== 1. A broken pull request: seven graphs exported, one CLI call ==\n"
    )
    export_all(graphs, False)
    print("$ strata graph validate --path graphs")
    var broken = Gate(root, "graphs")
    print(indent(broken.human), end="")
    print("  (exit code " + String(broken.code) + ")\n")
    check(broken.code == 1, "a PR with structural errors must fail the gate")
    check(
        broken.count("checked") == 7 and broken.count("invalid_count") == 3,
        "expected 3 of 7 invalid",
    )

    print(
        "The CLI runs the same check as compile() -- same diagnostics, every"
        " graph:\n"
    )
    print(
        "  "
        + pad("graph", 17)
        + " "
        + pad("compile()", 29)
        + " strata graph validate"
    )
    for name in materialize[GRAPHS]():
        var expected = List[String]()
        if broken_code(name).byte_length() > 0:
            expected.append(broken_code(name))
        var from_compile = compile_codes(name, False)
        var from_cli = broken.codes(name)
        check(
            from_compile == expected,
            name + ": compile() gave " + shown(from_compile),
        )
        check(
            from_cli == expected,
            name + ": strata graph validate gave " + shown(from_cli),
        )
        print(
            "  "
            + pad(name, 17)
            + " "
            + pad(shown(from_compile), 29)
            + " "
            + shown(from_cli)
        )

    # 2. A trap the export avoids ---------------------------------------------
    print(
        "\n== 2. Why export with to_definition(), not the routing edges alone"
        " ==\n"
    )
    print(
        "order-pipeline's ManualReview node is reachable only through Charge's"
    )
    print(
        "fallback. The edges the executor routes over don't include the"
        " fallback,"
    )
    print("so they have no edge into ManualReview:\n")
    var compiled = build("order-pipeline", True).compile()
    var trap = root + "/trap"
    makedirs(trap, exist_ok=True)
    var exported = compiled.to_definition()
    # The routing edges alone: the export without its guarded on_failure edge.
    var routing_edges_only = exported.copy()
    var kept = List[GraphEdgeDefinition]()
    for edge in exported.levels[0].edges:
        if not edge.condition or edge.condition.value() != FAILURE_CONDITION:
            kept.append(edge.copy())
    routing_edges_only.levels[0].edges = kept^
    write_file(trap + "/routing-edges-only.json", to_json(routing_edges_only))
    write_file(trap + "/to-definition.json", to_json(exported))
    var trap_report = Gate(root, "trap")
    print(indent(trap_report.human), end="")
    check(
        trap_report.codes("routing-edges-only") == ["STRATA_ERR_ORPHAN"],
        "routing edges alone should look orphaned",
    )
    check(
        len(trap_report.codes("to-definition")) == 0,
        "to_definition() should be clean",
    )
    print(
        "\n  a false alarm on a graph compile() accepted; to_definition() adds"
        " the"
    )
    print("  fallback as a guarded `on_failure` edge, so both agree.")

    # 3. An interrupt boundary in the file ------------------------------------
    print(
        "\n== 3. An interrupt boundary is in the file, with its reject route"
        " ==\n"
    )
    var payout = read_json_file(graphs + "/payout-approval.json")
    var approve = -1
    var nodes = payout.get(payout.root, "nodes")
    for i in range(payout.len(nodes)):
        var n = payout.item(nodes, i)
        if payout.string(payout.get(n, "name")) == "Approve":
            approve = n
    if approve < 0:
        fail("payout-approval has no Approve node")
    var reject_edge = -1
    var edges = payout.get(payout.root, "edges")
    for i in range(payout.len(edges)):
        var e = payout.item(edges, i)
        var condition = payout.get(e, "condition")
        if (
            not payout.is_null(condition)
            and payout.string(condition) == REJECT_CONDITION
        ):
            reject_edge = e
    if reject_edge < 0:
        fail("payout-approval has no on_reject edge")
    var schema_version = payout.string(
        payout.get(payout.root, "schema_version")
    )
    print(
        "payout-approval.json is schema_version "
        + schema_version
        + ": a level with a boundary."
    )
    print("The Approve node, and the route a rejection takes, as exported:\n")
    print("  " + json_text(payout, approve))
    print("  " + json_text(payout, reject_edge))
    check(
        schema_version == "1.6.0",
        "a level with an interrupt boundary is schema_version 1.6.0",
    )
    var interrupt = payout.find(approve, "interrupt")
    check(
        interrupt >= 0 and not payout.is_null(interrupt),
        "the boundary node carries `interrupt`",
    )
    check(
        payout.string(payout.get(reject_edge, "from")) == "Approve"
        and payout.string(payout.get(reject_edge, "to")) == "Refuse"
        and payout.boolean(payout.get(reject_edge, "guarded")),
        "the reject route is a guarded edge to Refuse",
    )

    print("\n$ strata graph view --path graphs/payout-approval.json")
    var view = strata(root, "graph view --path graphs/payout-approval.json")
    print(indent(view.stdout), end="")
    check(view.code == 0, "graph view should read the file")
    check(
        "Approve: interrupt boundary, rejects to Refuse" in view.stdout,
        "graph view should name the boundary and its route",
    )
    print(
        "\n  Refuse has no ordinary edge in. Like ManualReview, it is reachable"
        " only through"
    )
    print(
        "  a route, and the exported on_reject edge is what keeps it from"
        " looking orphaned."
    )

    # 4. The fix --------------------------------------------------------------
    print("\n== 4. The fix: three small changes, same seven files ==\n")
    export_all(graphs, True)
    print("$ strata graph validate --path graphs")
    var fixed = Gate(root, "graphs")
    print(indent(fixed.human), end="")
    print("  (exit code " + String(fixed.code) + ")")
    check(fixed.code == 0, "the fixed graphs should pass the gate")
    for name in materialize[GRAPHS]():
        check(
            len(compile_codes(name, True)) == 0,
            name + " should compile once fixed",
        )
    print(
        "\nAll seven also compile -- the gate said yes to graphs the runtime"
        " accepts."
    )

    # 5. When the gate can't check --------------------------------------------
    print("\n== 5. When the gate can't check something, it doesn't pass ==\n")
    write_file(graphs + "/notes.json", '{ "todo": "add more graphs" }')
    var unreadable = Gate(root, "graphs")
    print("a file in graphs/ that isn't a graph definition:")
    print(indent(unreadable.human), end="")
    print("  (exit code " + String(unreadable.code) + ")")
    check(
        unreadable.code == 2 and unreadable.count("unreadable_count") == 1,
        "a non-graph file must exit 2",
    )
    remove(graphs + "/notes.json")

    # Someone edits the file by hand and drops Approve's `interrupt`, but not its reject route.
    # At a 1.6.0 level that is a shape no engine writes, and the CLI refuses the file (exit 2).
    var edited = root + "/edited"
    makedirs(edited, exist_ok=True)
    var hand_edit = read_graph_definition(graphs + "/payout-approval.json")
    for ref n in hand_edit.levels[0].nodes:
        if n.name == "Approve":
            n.is_boundary = False
    write_file(edited + "/payout-approval.json", to_json(hand_edit))
    var shape = Gate(root, "edited")
    print(
        "\na hand edit that drops Approve's `interrupt` but keeps its on_reject"
        " edge:"
    )
    print(indent(shape.human), end="")
    print("  (exit code " + String(shape.code) + ")")
    check(
        shape.code == 2 and shape.count("unreadable_count") == 1,
        "a boundary-less on_reject edge must exit 2",
    )
    check(
        "node 'Approve' has an on_reject edge but is not an interrupt boundary"
        in shape.human,
        "the CLI should name the stray on_reject edge",
    )

    makedirs(root + "/empty", exist_ok=True)
    var empty = Gate(root, "empty")
    print(
        "\nan empty folder:\n  "
        + empty.stderr
        + "  (exit code "
        + String(empty.code)
        + ")"
    )
    check(empty.code == 2, "an empty folder must exit 2")

    var typo = Gate(root, "graphz")
    print(
        "\na mistyped path:\n  "
        + typo.stderr
        + "  (exit code "
        + String(typo.code)
        + ")"
    )
    check(typo.code == 2, "a mistyped path must exit 2")

    print(
        "\nExit codes: 0 every graph valid | 1 structural errors | 2 could not"
        " check."
    )

    if keep.byte_length() > 0:
        makedirs(keep, exist_ok=True)
        for name in materialize[GRAPHS]():
            var file = "/" + name + ".json"
            write_file(keep + file, read_file(graphs + file))
        print(
            "\nFixed export kept in "
            + keep
            + " for diffing against the other runtimes."
        )
    _ = run("rm -rf " + quote(root))


def shown(codes: List[String]) -> String:
    if len(codes) == 0:
        return "ok"
    return ",".join(codes)


def pad(text: String, width: Int) -> String:
    """`text`, left-aligned in `width` columns."""
    var n = text.byte_length()
    return text + " " * (width - n) if n < width else text


def indent(text: String) -> String:
    """Each non-blank line of the CLI's output, indented by two spaces."""
    var out = String()
    for line in text.split("\n"):
        if line.byte_length() > 0:
            out += "  " + String(line) + "\n"
    return out^


def check(ok: Bool, claim: String):
    """Exits with code 1 when a claim the demo makes turns out false."""
    if not ok:
        fail(claim)


def fail(what: String):
    print("check failed: " + what, file=stderr)
    exit(1)
