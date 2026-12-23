"""Dynamic fan-out: the map (`design/27-Map-Fan-Out.md`).

An accounts-payable check. An invoice arrives with however many lines it has, and every line runs
the same small audit graph -- `Classify` -> `CheckPrice` -> `Score` -- before `Decide` approves the
invoice or holds it for review:

    AuditLines (map: one LineAudit child per invoice line) -> Decide

Demo 10's parallel group has branches fixed when the graph is built. Demo 13's subgraph runs one
child graph inside one node. A map runs a compiled child graph once per item of a list it reads
from the state when the node starts, so how many children run is only known at run time. This demo
shows:

1. The fan-out    -- 12 lines, at most 8 at a time by default (the limit is never unbounded),
   taken and reduced in list order, each item's nodes at `AuditLines/<line id>/<node>`.
2. Bad lists      -- a duplicate key, a key with '/', an empty key, or more lines than
   `max_items` fail the map fatally before any line is looked at.
3. A failing line -- the child's failure kind becomes the item's and then the map's: a fatal one
   is never retried, a transient one carries its retry hint, and a retry of the map re-runs every
   line.
4. keep_succeeded -- an outcomes reducer that sees every line, and flags the one that failed.
5. `compile()`    -- refuses a child graph with an interrupt boundary, and a `max_concurrency` of
   0.

Where concurrency matters, a gate holds price lookups until the expected number are in flight at
once, so the peak is exact rather than dependent on timing. Items run on threads and handlers
can't capture in Mojo 1.3, so the price service keeps its state in files, one per lookup (making,
listing and removing files is safe across threads), and each child node writes its path to its
item's file. The price list itself is a table in the code, so the demo runs offline.
"""

from std.os import getenv, listdir, makedirs, remove, rmdir
from std.os.path import exists
from std.sys import exit, stderr
from std.time import perf_counter_ns, sleep

from strata import (
    NODE_FAILED,
    RETRY_AFTER_KEY,
    BranchOutcomes,
    BranchStatus,
    CompiledGraph,
    GraphExecutionResult,
    InMemoryCheckpointStore,
    JsonDocument,
    JsonField,
    MapOptions,
    NodeContext,
    NodeError,
    RecoveryPolicy,
    StateGraph,
    StreamChunkType,
    state_from_json,
    state_to_json,
)

comptime PATIENCE_NS = 10_000_000_000
"""A guard against a hang if the expected wave of lookups never forms; it never fires here."""

# --- State. Amounts are integer cents.


@fieldwise_init
struct InvoiceLine(Copyable, Defaultable):
    var id: String
    var sku: String
    var quantity: Int
    var unit_price: Int
    """Cents."""

    def __init__(out self):
        self = Self(String(), String(), 0, 0)


def line(
    id: String, sku: String, quantity: Int, unit_price: Int
) -> InvoiceLine:
    return InvoiceLine(id, sku, quantity, unit_price)


@fieldwise_init
struct LineAudit(Copyable, Defaultable):
    """One item's child state: the line, and what Classify, CheckPrice and Score found.
    """

    var line: InvoiceLine
    var category: Optional[String]
    var list_price: Optional[Int]
    """Cents."""
    var score: Optional[Int]
    var note: Optional[String]

    def __init__(out self):
        self = Self(InvoiceLine(), None, None, None, None)

    @staticmethod
    def for_line(var line: InvoiceLine) -> Self:
        return Self(line^, None, None, None, None)

    def text(self) -> String:
        var out = (
            self.line.id
            + " "
            + padded(self.line.sku, 8)
            + " "
            + padded(self.category.or_else(String()), 10)
            + " score "
            + right(String(self.score.or_else(0)), 3)
        )
        if self.note:
            out += "  " + self.note.value()
        return out^


struct JsonList[T: Copyable & Defaultable & Deinitable](
    Copyable, Defaultable, JsonField
):
    """A list of structs in a state: `strata.state` writes a list of plain values only, so this
    writes and reads its items itself, each as the state writer writes a struct.
    """

    var items: List[Self.T]

    def __init__(out self):
        self.items = List[Self.T]()

    def __init__(out self, var items: List[Self.T]):
        self.items = items^

    def write_json(self, mut out: String) raises:
        out += "["
        for i in range(len(self.items)):
            if i > 0:
                out += ","
            out += state_to_json(self.items[i])
        out += "]"

    def read_json(mut self, doc: JsonDocument, node: Int) raises:
        self.items = List[Self.T]()
        for i in range(doc.len(node)):
            self.items.append(state_from_json[Self.T](doc, doc.item(node, i)))


@fieldwise_init
struct Invoice(Copyable, Defaultable):
    """The parent's state: the lines to audit, the audits that came back, and the decision.
    Scenario 4's outcomes reducer also writes down what it was handed (`seen`, `failures`,
    `join_met`, `deciding`): a reducer can't capture, so its state is where the demo reads that back.
    """

    var number: String
    var lines: JsonList[InvoiceLine]
    var audits: JsonList[LineAudit]
    var review: List[String]
    var decision: Optional[String]
    var seen: List[String]
    var failures: List[String]
    var join_met: Bool
    var deciding: List[String]

    def __init__(out self):
        self = Self.of(String(), List[InvoiceLine]())

    @staticmethod
    def of(number: String, var lines: List[InvoiceLine]) -> Self:
        return Self(
            number,
            JsonList[InvoiceLine](lines^),
            JsonList[LineAudit](),
            [],
            None,
            [],
            [],
            False,
            [],
        )

    def ids(self) -> List[String]:
        var ids = List[String]()
        for line in self.lines.items:
            ids.append(line.id)
        return ids^

    def decision_text(self) -> String:
        return self.decision.or_else("(none)")


# --- The demo's working directory: the price service's lookups, and each item's node paths.


def work_dir() -> String:
    """Under the temp dir (`$TMPDIR`, else `/tmp`). Emptied for each run, deleted at the end.
    """
    return getenv("TMPDIR", "/tmp").rstrip("/") + "/strata-demo-18-map"


def settings_path() -> String:
    return work_dir() + "/prices.txt"


def gate_path() -> String:
    return work_dir() + "/gate-open"


def remove_work_dir() raises:
    """Removes the price service's files, once every lookup has finished. A map that gives up on
    its items stops each at its current node, and the engine stops waiting for that node's lookup
    without stopping it: a fatal item (scenario 3a) can leave a sibling's lookup still running
    after the run returned."""
    if not exists(work_dir()):
        return
    var started = perf_counter_ns()
    while len(files("inflight-")) > 0:
        if perf_counter_ns() - started > PATIENCE_NS:
            fail("expected every price lookup to finish")
        sleep(0.001)
    for name in listdir(work_dir()):
        remove(work_dir() + "/" + name)
    rmdir(work_dir())


def open_prices(
    hold_until_in_flight: Int, busy_sku: String = "", busy_for: Int = 0
) raises:
    """A fresh price service, before a run. It holds each lookup until `hold_until_in_flight` are
    in flight at once (0: doesn't hold), and answers "busy" to the first `busy_for` lookups of
    `busy_sku`."""
    remove_work_dir()
    makedirs(work_dir(), exist_ok=True)
    with open(settings_path(), "w") as f:
        f.write(
            String(hold_until_in_flight)
            + "\n"
            + busy_sku
            + "\n"
            + String(busy_for)
            + "\n"
        )


def files(prefix: String) raises -> List[String]:
    """The names in the working directory that start with `prefix`, sorted."""
    var names = List[String]()
    for name in listdir(work_dir()):
        if String(name).startswith(prefix):
            names.append(String(name))
    sort(names)
    return names^


def stamp() -> String:
    """Now, zero-padded so names sort in time order."""
    var ns = String(perf_counter_ns())
    return "0" * (20 - ns.byte_length()) + ns


def lookups() raises -> List[String]:
    """The line id of every lookup, in the order they arrived: each is a file
    `lookup-<stamp>-<line id>-<sku>` holding how many were in flight when it arrived.
    """
    var ids = List[String]()
    for name in files("lookup-"):
        ids.append(String(name.split("-")[2]))
    return ids^


def peak() raises -> Int:
    var most = 0
    for name in files("lookup-"):
        with open(work_dir() + "/" + name, "r") as f:
            most = max(most, Int(f.read()))
    return most


def first_wave(size: Int) raises -> List[String]:
    """The first `size` lookups' line ids, sorted: the ones that waited at the gate together.
    """
    var all = lookups()
    var wave = List[String]()
    for i in range(min(size, len(all))):
        wave.append(all[i])
    sort(wave)
    return wave^


def price_of(line: InvoiceLine) raises -> Tuple[Int, Optional[NodeError]]:
    """One lookup: the list price, or the error the service answered with."""
    var settings = List[String]()
    with open(settings_path(), "r") as f:
        for part in f.read().split("\n"):
            settings.append(String(part))
    var hold = Int(settings[0])
    var busy_sku = settings[1]
    var busy_for = Int(settings[2])

    var call = 1
    for name in files("lookup-"):
        if name.endswith("-" + line.sku):
            call += 1
    var me = stamp() + "-" + line.id + "-" + line.sku
    var in_flight_file = work_dir() + "/inflight-" + me
    with open(in_flight_file, "w") as f:
        f.write("")
    var now = len(files("inflight-"))
    with open(work_dir() + "/lookup-" + me, "w") as f:
        f.write(String(now))

    var result = Tuple[Int, Optional[NodeError]](0, None)
    # Once the first wave is in flight together, the gate stays open for every later lookup.
    if hold > 0:
        if now >= hold:
            with open(gate_path(), "w") as f:
                f.write("open")
        var started = perf_counter_ns()
        while not exists(gate_path()):
            if perf_counter_ns() - started > PATIENCE_NS:
                result = (
                    0,
                    Optional[NodeError](
                        NodeError.fatal(
                            "the gate never opened: fewer than "
                            + String(hold)
                            + " lookups in flight"
                        )
                    ),
                )
                break
            sleep(0.001)
    if not result[1]:
        if line.sku == busy_sku and call <= busy_for:
            result = (
                0,
                Optional[NodeError](
                    NodeError.transient_after("price service busy (429)", 2000)
                ),
            )
        else:
            var price = list_price(line.sku)
            if price:
                result = (price.value(), Optional[NodeError]())
            else:
                result = (
                    0,
                    Optional[NodeError](
                        NodeError.fatal("unknown SKU '" + line.sku + "'")
                    ),
                )
    remove(in_flight_file)
    return result^


def list_price(sku: String) -> Optional[Int]:
    """List prices in cents."""
    if sku == "PAP-A4":
        return 420
    if sku == "PAP-A3":
        return 810
    if sku == "PAD-A5":
        return 240
    if sku == "INK-K":
        return 6200
    if sku == "INK-C" or sku == "INK-M":
        return 7100
    if sku == "PEN-BLU" or sku == "PEN-RED":
        return 90
    if sku == "FLD-GRN":
        return 35
    if sku == "SVC-INST":
        return 4500
    if sku == "SVC-DLV":
        return 1200
    return None


def record_path(ctx: NodeContext) raises:
    """Appends the node's path to its item's own file: one thread per item writes it.
    """
    var path = ctx.node_path()
    var key = String(path.split("/")[1])
    with open(work_dir() + "/paths-" + key, "a") as f:
        f.write(path + "\n")


def item_paths(key: String) raises -> List[String]:
    var path = work_dir() + "/paths-" + key
    var paths = List[String]()
    if not exists(path):
        return paths^
    with open(path, "r") as f:
        for line in f.read().splitlines():
            if line:
                paths.append(String(line))
    return paths^


def child_nodes_run() raises -> Int:
    var count = 0
    for name in files("paths-"):
        count += len(item_paths(String(name[byte=6:])))
    return count


# --- The child, run once per line: Classify -> CheckPrice -> Score.


def category(sku: String) -> String:
    var prefix = String(sku.split("-")[0])
    if prefix == "PAP" or prefix == "PAD":
        return "paper"
    if prefix == "INK":
        return "toner"
    if prefix == "PEN" or prefix == "FLD":
        return "stationery"
    if prefix == "SVC":
        return "service"
    return "other"


def classify(var audit: LineAudit, ctx: NodeContext) raises -> LineAudit:
    record_path(ctx)
    audit.category = category(audit.line.sku)
    return audit^


def check_price(
    var audit: LineAudit, ctx: NodeContext
) raises NodeError -> LineAudit:
    var answer: Tuple[Int, Optional[NodeError]]
    try:
        record_path(ctx)
        answer = price_of(audit.line)
    except e:
        raise NodeError.fatal(
            "the simulated price service is broken: " + String(e)
        )
    if answer[1]:
        raise answer[1].value().copy()
    audit.list_price = answer[0]
    return audit^


def score(var audit: LineAudit, ctx: NodeContext) raises -> LineAudit:
    """100 at or below list price, 4 points off per percent over it."""
    record_path(ctx)
    var list = audit.list_price.value()
    var billed = audit.line.unit_price
    var over = Int(round(Float64(billed - list) / Float64(list) * 100))
    if over <= 0:
        audit.score = 100
        return audit^
    audit.score = max(100 - 4 * over, 0)
    audit.note = (
        "billed "
        + money(billed)
        + ", list "
        + money(list)
        + " (+"
        + String(over)
        + "%)"
    )
    return audit^


def line_audit_graph() raises -> CompiledGraph[LineAudit]:
    """`CheckPrice` retries a transient failure once on its own, inside the item, before the item
    fails."""
    var graph = StateGraph[LineAudit]()
    graph.add_node("Classify", classify)
    graph.add_fallible_node("CheckPrice", check_price)
    graph.add_node("Score", score)
    graph.add_edge("Classify", "CheckPrice")
    graph.add_edge("CheckPrice", "Score")
    graph.set_recovery_policy("CheckPrice", RecoveryPolicy.retry(1))
    return graph.compile()


# --- The parent: AuditLines (a map over the invoice's lines, keyed by line id) -> Decide.


def lines_of(invoice: Invoice) -> List[InvoiceLine]:
    return invoice.lines.items.copy()


def line_id(line: InvoiceLine) -> String:
    return line.id


def audit_for(invoice: Invoice, var line: InvoiceLine) -> LineAudit:
    return LineAudit.for_line(line^)


def keep_audits(invoice: Invoice, var audits: List[LineAudit]) -> Invoice:
    var next = invoice.copy()
    next.audits = JsonList[LineAudit](audits^)
    return next^


def decide(var invoice: Invoice) -> Invoice:
    """Any line scoring under 80 (or not audited at all) holds the invoice."""
    var flagged = len(invoice.review)
    for audit in invoice.audits.items:
        if audit.score.or_else(0) < 80:
            invoice.review.append(
                audit.line.id + " " + audit.note.or_else(String())
            )
    if len(invoice.review) == 0:
        invoice.decision = String("approve")
    elif len(invoice.review) == 1 and flagged == 0:
        invoice.decision = "hold: " + invoice.review[0]
    else:
        invoice.decision = (
            "hold: " + String(len(invoice.review)) + " line(s) need review"
        )
    return invoice^


def invoice_graph(
    var options: MapOptions[LineAudit],
) raises -> StateGraph[Invoice]:
    """Returned uncompiled so a scenario can add a recovery policy first."""
    var graph = StateGraph[Invoice]()
    graph.add_map_with(
        "AuditLines",
        lines_of,
        line_id,
        line_audit_graph(),
        audit_for,
        keep_audits,
        options^,
    )
    graph.add_node("Decide", decide)
    graph.add_edge("AuditLines", "Decide")
    return graph^


def flag_failures(
    invoice: Invoice, var results: BranchOutcomes[LineAudit]
) -> Invoice:
    """Scenario 4's outcomes reducer: audit what can be audited, flag the rest.
    """
    var next = invoice.copy()
    next.audits = JsonList[LineAudit](results.succeeded())
    for outcome in results.outcomes:
        next.seen.append(outcome.name + " " + outcome.status)
        if outcome.status != BranchStatus.SUCCEEDED:
            var why = String("?")
            var kind = String("?")
            if outcome.error:
                why = outcome.error.value().message()
                kind = outcome.error.value().kind()
            next.review.append(outcome.name + " not audited: " + why)
            next.failures.append(
                outcome.name + "'s error: " + kind + ', "' + why + '"'
            )
    next.join_met = results.join_met
    next.deciding = results.deciding.copy()
    return next^


# --- The scenarios.


def main() raises:
    var store = InMemoryCheckpointStore()

    # --- Scenario 1: the fan-out. ---

    print(
        "=== Scenario 1: a 12-line invoice -- one child graph per line, default"
        " options ==="
    )
    var lines: List[InvoiceLine] = [
        line("L01", "PAP-A4", 40, 420),
        line("L02", "PAP-A3", 10, 810),
        line("L03", "INK-K", 4, 6200),
        line("L04", "INK-C", 2, 7100),
        line("L05", "PEN-BLU", 200, 90),
        line("L06", "PEN-RED", 50, 90),
        line("L07", "PAD-A5", 60, 240),
        line("L08", "FLD-GRN", 100, 35),
        line("L09", "INK-M", 2, 7950),
        line("L10", "SVC-INST", 1, 4500),
        line("L11", "PAP-A4", 20, 420),
        line("L12", "SVC-DLV", 1, 1200),
    ]
    var invoice = Invoice.of("INV-2207", lines^)
    var ids = invoice.ids()
    var default_limit = MapOptions[LineAudit].DEFAULT_MAX_CONCURRENCY
    open_prices(default_limit)
    var graph = invoice_graph(MapOptions[LineAudit]()).compile()
    var audited = completed(graph.run("inv-1", invoice.copy(), store))
    var wave = first_wave(default_limit)
    var most = peak()
    var l07 = item_paths("L07")
    var child_nodes = child_nodes_run()
    var after_wave = lookups()[default_limit:]
    print(
        "  First wave at the price service, held until "
        + String(default_limit)
        + " were in flight: "
        + ", ".join(wave)
        + " -- the limit takes lines in list order."
    )
    print(
        "  Peak price lookups in flight: "
        + String(most)
        + " (MapOptions.DEFAULT_MAX_CONCURRENCY = "
        + String(default_limit)
        + "); the other "
        + String(len(ids) - most)
        + " lines waited for a slot."
    )
    print("  One item's child nodes: " + " -> ".join(l07))
    print("  Child nodes run: " + String(child_nodes) + " (12 lines x 3 nodes)")
    print("  Reducer got the audits in list order:")
    var audit_ids = List[String]()
    for audit in audited.audits.items:
        print("    " + audit.text())
        audit_ids.append(audit.line.id)
    print("  Decision: " + audited.decision_text())

    check(
        same(wave, ["L01", "L02", "L03", "L04", "L05", "L06", "L07", "L08"])
        and len(after_wave) == 4,
        "expected the first 8 lines in list order to make the first wave",
    )
    check(
        most == 8 and MapOptions[LineAudit]().max_concurrency == 8,
        "expected the default limit of 8",
    )
    check(same(audit_ids, ids), "expected the reducer to get list order")
    check(
        same(
            l07,
            [
                "AuditLines/L07/Classify",
                "AuditLines/L07/CheckPrice",
                "AuditLines/L07/Score",
            ],
        ),
        "expected <map>/<key>/<node> paths",
    )
    check(child_nodes == 36, "expected 36 child nodes (12 x 3)")
    check(
        audited.decision_text() == "hold: L09 billed 79.50, list 71.00 (+12%)",
        "expected L09's overcharge to hold the invoice",
    )

    print()
    print(
        "=== Scenario 1b: the same invoice with max_concurrency = 3 (the price"
        " API's own limit) ==="
    )
    open_prices(3)
    graph = invoice_graph(
        MapOptions[LineAudit]().with_max_concurrency(3)
    ).compile()
    _ = completed(graph.run("inv-1b", invoice.copy(), store))
    wave = first_wave(3)
    print(
        "  Peak price lookups in flight: "
        + String(peak())
        + "; the first wave was "
        + ", ".join(wave)
        + "."
    )
    check(peak() == 3, "expected at most 3 items in flight")
    check(
        same(wave, ["L01", "L02", "L03"]), "expected lines taken in list order"
    )

    # --- Scenario 2: bad lists fail the map before anything starts. ---

    print()
    print(
        "=== Scenario 2: bad lists fail before any line is looked at -- even"
        " with retry(3) on the map ==="
    )
    var sixty = List[InvoiceLine]()
    for i in range(1, 61):
        sixty.append(
            line("L" + ("0" if i < 10 else "") + String(i), "PEN-BLU", 1, 90)
        )
    var problems: List[String] = [
        "an exported row repeated",
        "a split line",
        "a line with no id",
        "60 lines, limit 50",
    ]
    var bad_lists = List[Invoice]()
    bad_lists.append(
        Invoice.of(
            "INV-2208",
            [
                line("L01", "PAP-A4", 1, 420),
                line("L02", "INK-K", 1, 6200),
                line("L02", "INK-K", 1, 6200),
            ],
        )
    )
    bad_lists.append(
        Invoice.of(
            "INV-2209",
            [line("L01", "PAP-A4", 1, 420), line("L02/1", "INK-K", 1, 6200)],
        )
    )
    bad_lists.append(
        Invoice.of(
            "INV-2210",
            [line("L01", "PAP-A4", 1, 420), line("", "INK-K", 1, 6200)],
        )
    )
    bad_lists.append(Invoice.of("INV-2211", sixty^))
    for i in range(len(bad_lists)):
        open_prices(0)
        var bounded = invoice_graph(MapOptions[LineAudit]().with_max_items(50))
        bounded.set_recovery_policy("AuditLines", RecoveryPolicy.retry(3))
        graph = bounded.compile()
        var number = bad_lists[i].number
        var failure = node_failed(graph.run(number, bad_lists[i].copy(), store))
        var kind = metadata_of(store, number).get("error_kind", String())
        var looked_up = len(lookups())
        print(
            "  "
            + padded(problems[i], 26)
            + " -> "
            + kind
            + ", attempts "
            + String(failure.attempts)
            + ", lookups "
            + String(looked_up)
            + ": "
            + failure.message
        )
        check(
            failure.attempts == 1 and kind == "fatal",
            "expected a fatal failure, not retried",
        )
        check(
            looked_up == 0 and len(files("paths-")) == 0,
            "expected no line to be looked at, and no item to start",
        )

    # --- Scenario 3: a failing line -- the child's kind becomes the map's. ---

    print()
    print(
        "=== Scenario 3a: an unknown SKU (fatal) -- retry(2) on the map,"
        " retry(1) on CheckPrice inside the child ==="
    )
    var with_unknown_sku = Invoice.of(
        "INV-2212",
        [
            line("L01", "PAP-A4", 10, 420),
            line("L02", "INK-K", 1, 6200),
            line("L03", "INK-X9", 1, 5800),
            line("L04", "PEN-BLU", 20, 90),
        ],
    )
    open_prices(0)
    var retried = invoice_graph(MapOptions[LineAudit]())
    retried.set_recovery_policy("AuditLines", RecoveryPolicy.retry(2))
    graph = retried.compile()
    var failure = node_failed(graph.run("inv-3a", with_unknown_sku^, store))
    var kind = metadata_of(store, "inv-3a").get("error_kind", String())
    print(
        "  Failed at '"
        + failure.node
        + "' after "
        + String(failure.attempts)
        + " attempt(s), "
        + kind
        + ":"
    )
    print("    " + failure.message)
    print(
        "  Fatal in the child, fatal for the item, fatal for the map: neither"
        " retry policy ran."
    )
    check(
        failure.message
        == "item 'L03': failed at 'CheckPrice' after 1 attempt(s): unknown SKU"
        " 'INK-X9'",
        "expected the item's message",
    )
    check(
        failure.node == "AuditLines"
        and failure.attempts == 1
        and kind == "fatal",
        "expected a fatal map failure with no retry",
    )
    check(count(lookups(), "L03") == 1, "expected L03 to be looked up once")

    print()
    print(
        "=== Scenario 3b: the price API is busy (transient, retry in 2 s) --"
        " one request at a time ==="
    )
    var small = Invoice.of(
        "INV-2213",
        [
            line("L01", "PAP-A4", 10, 420),
            line("L02", "INK-K", 1, 6200),
            line("L03", "PEN-BLU", 20, 90),
        ],
    )
    open_prices(0, "INK-K", 2)
    graph = invoice_graph(
        MapOptions[LineAudit]().with_max_concurrency(1)
    ).compile()
    failure = node_failed(graph.run("inv-3b", small.copy(), store))
    var metadata = metadata_of(store, "inv-3b")
    kind = metadata.get("error_kind", String())
    var hint = metadata.get(RETRY_AFTER_KEY, "(none)")
    var looked_up = lookups()
    print(
        "  No retry on the map: failed, "
        + kind
        + ", strata.retry_after_ms = "
        + hint
        + ":"
    )
    print("    " + failure.message)
    print("  Lookups: " + ", ".join(looked_up) + " -- L03 never started.")
    check(
        failure.message
        == "item 'L02': failed at 'CheckPrice' after 2 attempt(s): price"
        " service busy (429)",
        "expected the child's retries to have run out",
    )
    check(
        kind == "transient" and hint == "2000",
        "expected the item's kind and hint on the map",
    )
    check(same(looked_up, ["L01", "L02", "L02"]), "expected L03 never to start")

    open_prices(0, "INK-K", 2)
    var once = invoice_graph(MapOptions[LineAudit]().with_max_concurrency(1))
    once.set_recovery_policy("AuditLines", RecoveryPolicy.retry(1))
    # The engine has no run events yet, but a streaming run tells its reader before each retry.
    var run = once.compile().run_streaming("inv-3c", small^, store)
    var retries = 0
    while True:
        var chunk = run.recv()
        if not chunk:
            break
        if (
            chunk.value().chunk_type == StreamChunkType.RETRY
            and chunk.value().node_name == "AuditLines"
        ):
            retries += 1
    var done = completed(run^.result())
    looked_up = lookups()
    print(
        "  With retry(1) on the map: "
        + done.decision_text()
        + ", after "
        + String(retries)
        + " retry of the whole map."
    )
    print(
        "  Lookups: "
        + ", ".join(looked_up)
        + " -- the retry re-ran L01, which had succeeded."
    )
    check(
        same(looked_up, ["L01", "L02", "L02", "L01", "L02", "L03"]),
        "expected the retry to re-run every line",
    )
    check(retries == 1, "expected one retry of the map")
    check(
        done.decision_text() == "approve",
        "expected the retried invoice to be approved",
    )

    # --- Scenario 4: keep_succeeded with an outcomes reducer. ---

    print()
    print(
        "=== Scenario 4: PartialResults.KEEP_SUCCEEDED -- audit what can be"
        " audited, flag the rest ==="
    )
    var mixed = Invoice.of(
        "INV-2214",
        [
            line("L01", "PAP-A4", 10, 420),
            line("L02", "INK-K", 1, 6200),
            line("L03", "INK-X9", 1, 5800),
            line("L04", "PEN-BLU", 20, 90),
            line("L05", "SVC-INST", 1, 5200),
        ],
    )
    open_prices(0)
    var keeping = StateGraph[Invoice]()
    keeping.add_map_with_outcomes(
        "AuditLines",
        lines_of,
        line_id,
        line_audit_graph(),
        audit_for,
        flag_failures,
        MapOptions[LineAudit]().keep_succeeded(),
    )
    keeping.add_node("Decide", decide)
    keeping.add_edge("AuditLines", "Decide")
    var kept = completed(keeping.compile().run("inv-4", mixed^, store))
    print(
        "  Reducer saw (list order): "
        + ", ".join(kept.seen)
        + "; join_met: "
        + ("true" if kept.join_met else "false")
    )
    for note in kept.failures:
        print("  " + note)
    print("  Decision: " + kept.decision_text())
    for line in kept.review:
        print("    - " + line)
    check(
        same(
            kept.seen,
            [
                "L01 succeeded",
                "L02 succeeded",
                "L03 failed",
                "L04 succeeded",
                "L05 succeeded",
            ],
        ),
        (
            "expected every line's outcome, named by its key, in list order,"
            " and no line cancelled for L03's failure"
        ),
    )
    check(
        same(
            kept.failures,
            [
                "L03's error: fatal, \"failed at 'CheckPrice' after 1"
                " attempt(s): unknown SKU 'INK-X9'\""
            ],
        ),
        "expected L03's own error",
    )
    check(
        not kept.join_met and len(kept.deciding) == 0,
        "expected an unmet all join",
    )
    check(
        len(kept.review) == 2
        and kept.decision_text() == "hold: 2 line(s) need review",
        "expected L03 and L05 to need review",
    )

    # --- Step 5: what compile() refuses. ---

    print()
    print(
        "=== Step 5: a child graph that could pause for a human is refused at"
        " compile() ==="
    )
    var sign_off = StateGraph[LineAudit]()
    sign_off.add_node("Classify", unchanged)
    sign_off.add_node("Score", unchanged)
    sign_off.add_edge("Classify", "Score")
    sign_off.add_interrupt_boundary("Score")
    var sign_off_graph = sign_off.compile()
    # The same boundary one level down, inside a subgraph of the child, is found too.
    var with_review = StateGraph[LineAudit]()
    with_review.add_node("CheckPrice", unchanged)
    with_review.add_subgraph("Review", sign_off_graph, same_audit, reviewed)
    with_review.add_edge("CheckPrice", "Review")
    var with_review_graph = with_review.compile()

    var message = compile_error(
        plain_map(sign_off_graph, MapOptions[LineAudit]())
    )
    print("  Refused: " + message)
    check(
        message
        == "map 'AuditLines' runs a graph with an interrupt boundary at"
        " 'Score';"
        " a map item can't freeze",
        "expected the boundary to be named by its path",
    )
    message = compile_error(
        plain_map(with_review_graph, MapOptions[LineAudit]())
    )
    print("  Refused: " + message)
    check(
        message
        == "map 'AuditLines' runs a graph with an interrupt boundary at"
        " 'Review/Score'; a map item can't freeze",
        "expected the nested boundary to be named by its path",
    )
    message = compile_error(
        plain_map(
            line_audit_graph(), MapOptions[LineAudit]().with_max_concurrency(0)
        )
    )
    print("  Refused: " + message)
    print(
        "  (max_concurrency is an Int, not an Optional: a map is never"
        " unbounded.)"
    )
    check(
        message
        == "map 'AuditLines' has a max_concurrency of 0; it must be at least 1",
        "expected max_concurrency = 0 to be refused",
    )

    remove_work_dir()

    print()
    print(
        "=== Done: one child graph per line, bounded, keyed, and failing the"
        " way its children failed. ==="
    )


# --- Step 5's graphs.


def unchanged(var audit: LineAudit) -> LineAudit:
    return audit^


def same_audit(audit: LineAudit) -> LineAudit:
    return audit.copy()


def reviewed(audit: LineAudit, var result: LineAudit) -> LineAudit:
    return result^


def keep_invoice(invoice: Invoice, var audits: List[LineAudit]) -> Invoice:
    return invoice.copy()


def plain_map(
    child: CompiledGraph[LineAudit], var options: MapOptions[LineAudit]
) -> StateGraph[Invoice]:
    """A one-node parent over `child`, for the compile-time refusals."""
    var graph = StateGraph[Invoice]()
    graph.add_map_with(
        "AuditLines",
        lines_of,
        line_id,
        child,
        audit_for,
        keep_invoice,
        options^,
    )
    return graph^


# --- Helpers.


@fieldwise_init
struct Failure(Copyable):
    """A `NodeFailed`'s node, attempts and message."""

    var node: String
    var attempts: Int
    var message: String


def node_failed(result: GraphExecutionResult[Invoice]) -> Failure:
    if not result.is_failed() or result.error.value().kind != NODE_FAILED:
        fail("expected NodeFailed")
    ref error = result.error.value()
    return Failure(error.node, error.attempts, error.message)


def metadata_of(
    store: InMemoryCheckpointStore, thread_id: String
) raises -> Dict[String, String]:
    """The metadata of the thread's failed checkpoint."""
    var checkpoint = store.load(thread_id)
    if not checkpoint or not checkpoint.value().levels[0].metadata:
        fail("expected a failed checkpoint for '" + thread_id + "'")
    return checkpoint.value().levels[0].metadata.value().copy()


def compile_error(graph: StateGraph[Invoice]) -> String:
    try:
        _ = graph.compile()
    except e:
        return String(e)
    fail("expected compile() to refuse the graph")
    return String()


def completed(var result: GraphExecutionResult[Invoice]) -> Invoice:
    if not result.is_completed():
        if result.error:
            fail("expected Completed, got " + String(result.error.value()))
        fail("expected Completed")
    return result.state.take()


def money(cents: Int) -> String:
    var fraction = String(cents % 100)
    return (
        String(cents // 100)
        + "."
        + "0" * (2 - fraction.byte_length())
        + fraction
    )


def padded(text: String, width: Int) -> String:
    return text + " " * max(width - text.byte_length(), 0)


def right(text: String, width: Int) -> String:
    return " " * max(width - text.byte_length(), 0) + text


def count(items: List[String], item: String) -> Int:
    var found = 0
    for each in items:
        if each == item:
            found += 1
    return found


def same(a: List[String], b: List[String]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def check(ok: Bool, what: String):
    if not ok:
        fail(what)


def fail(what: String):
    print("check failed: " + what, file=stderr)
    exit(1)
