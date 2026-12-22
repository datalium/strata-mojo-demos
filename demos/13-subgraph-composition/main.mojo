"""Subgraph composition (`design/15-Subgraph-Composition.md`).

A support desk. A supervisor node (`Triage`) reads a customer ticket and routes it -- with ordinary
conditional edges -- to one of two specialist agents. Each agent is a *compiled graph of its own*,
with its own state type, added to the desk graph as a single node with `add_subgraph(...)`:

- `BillingAgent` -- `BillingCase` state; looks up the invoice, refunds a duplicate charge (a
  routing decision *inside* the child), drafts a reply.
- `TechAgent` -- `TechCase` state; runs diagnostics, then a guarded apply-fix loop until the
  problem is gone. The diagnostics are themselves a subgraph (`Probe` state), so the tech agent
  nests one level deeper.

The desk's `Ticket` knows nothing about `BillingCase`, `TechCase` or `Probe`. The only interface
between a graph and its child is two mapper functions: one builds the child's starting state from
the parent's, the other folds the child's finished state back in.

What the scenarios show:

1. **Composition** -- a billing ticket, routed to a child graph with its own state and its own
   conditional edge.
2. **Nesting** -- a tech ticket, whose agent loops internally and runs a subgraph of its own.
3. **A child recovers itself** -- a flaky API is retried by the child's own recovery policy; the
   desk never sees the failure.
4. **The parent's policy applies to the whole child** -- when the child's retries run out on a
   transient error, the desk's `retry` re-runs the *entire* child, and its fallback routes to
   `Escalate` on the state from *before* the agent ran.
5. **Failures keep their kind, their path and their place** -- a fatal error two levels down is
   not retried at any level, and the error names every level. With no fallback, the desk persists
   a `failed` checkpoint of its own state that nests each child's own `failed` checkpoint, so once
   the cause is fixed a resume re-enters the innermost child at the node that failed.
6. **A human in the loop, inside a child** (`design/16-Nested-Interrupts.md`) -- a refund needs
   approval, so `BillingAgent` has an interrupt boundary of its own. It freezes the *whole* run:
   the desk's checkpoint nests the agent's, and a later `resume` re-enters the agent exactly where
   it stopped. The human's typed override goes to the agent's own state, and the recorded decision
   belongs to the agent's level: the desk's nodes don't see it.
7. **The desk's exported definition carries each child's whole graph**
   (`design/22-Graph-Structure-In-Definitions.md`).

Handlers can't capture in Mojo 1.3, so the billing API (its outage, its calls), the count of
network checks and what each recording node saw in its context are files in the demo's working
directory, where the twins keep them in memory. No live service and no LLM -- the "agents" are
deterministic stand-ins, so the demo runs offline and prints the same thing every time.
"""

from std.os import getenv, listdir, makedirs, remove, rmdir
from std.os.path import exists
from std.sys import exit, stderr

from strata import (
    EXECUTION_ABORTED,
    KIND_SUBGRAPH,
    NESTED_CHECKPOINT_SCHEMA_VERSION,
    NODE_FAILED,
    STATUS_FAILED,
    Checkpoint,
    CompiledGraph,
    GraphDefinition,
    GraphExecutionResult,
    HumanSignal,
    InMemoryCheckpointStore,
    NodeContext,
    NodeError,
    RecoveryPolicy,
    StateGraph,
    json_string,
    parse_state,
)

# --- The desk's state, and the children's.


@fieldwise_init
struct Ticket(Copyable, Defaultable):
    """The parent graph's state."""

    var message: String
    var category: Optional[String]
    var reply: Optional[String]
    var log: List[String]

    def __init__(out self):
        self = Self(String(), None, None, List[String]())

    @staticmethod
    def new(message: String) -> Self:
        return Self(message, None, None, List[String]())


@fieldwise_init
struct BillingCase(Copyable, Defaultable):
    """`BillingAgent`'s state. `credit_cents` is a goodwill credit; only a reviewer's override sets
    it (scenario 6)."""

    var charge_cents: Int
    var duplicate: Bool
    var reply: String
    var steps: List[String]
    var credit_cents: Int

    def __init__(out self):
        self = Self(0, False, String(), List[String](), 0)


@fieldwise_init
struct TechCase(Copyable, Defaultable):
    """`TechAgent`'s state."""

    var attempts: Int
    var fixed: Bool
    var reply: String
    var steps: List[String]

    def __init__(out self):
        self = Self(0, False, String(), List[String]())


@fieldwise_init
struct Probe(Copyable, Defaultable):
    """The diagnostics subgraph's state, nested inside `TechAgent`."""

    var findings: List[String]

    def __init__(out self):
        self = Self(List[String]())


def dollars(cents: Int) -> String:
    var fraction = String(cents % 100)
    return (
        "$"
        + String(cents // 100)
        + "."
        + "0" * (2 - fraction.byte_length())
        + fraction
    )


# --- The demo's working directory: the billing API, the network checks, the decisions seen.


def work_dir() -> String:
    """Under the temp dir (`$TMPDIR`, else `/tmp`). Deleted at the start and the end of a run.
    """
    return getenv("TMPDIR", "/tmp").rstrip("/") + "/strata-demo-13-subgraphs"


def outage_path() -> String:
    return work_dir() + "/billing-outage.txt"


def calls_path() -> String:
    return work_dir() + "/billing-calls.txt"


def network_checks_path() -> String:
    return work_dir() + "/network-checks.txt"


def decisions_path() -> String:
    return work_dir() + "/decisions.txt"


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


def clear(path: String) raises:
    if exists(path):
        remove(path)


# --- Simulated back ends, and what the demo counts.

comptime BILLING_DOWN = Int.max
"""A billing API that times out on every call."""


def new_billing_api(fail_first: Int) raises:
    """A fresh billing API, its call count at 0, that times out for its first `fail_first` calls.
    """
    with open(outage_path(), "w") as f:
        f.write(String(fail_first))
    clear(calls_path())


def billing_calls() raises -> Int:
    return len(read_lines(calls_path()))


def latest_invoice() raises -> Optional[NodeError]:
    """One call for the customer's latest invoice: None when it answers (with $49.99, charged
    twice), else the timeout."""
    append_line(calls_path(), "call")
    var call = billing_calls()
    var fail_first: Int
    with open(outage_path(), "r") as f:
        fail_first = Int(f.read())
    if call <= fail_first:
        print("    billing API call " + String(call) + ": timed out")
        return NodeError.transient("billing API timed out")
    print("    billing API call " + String(call) + ": ok")
    return None


def network_checks() raises -> Int:
    return len(read_lines(network_checks_path()))


def record(ctx: NodeContext) raises:
    """What a recording node saw in `NodeContext.decision()`, by node path, in the order they ran:
    `path`, or `path<TAB>reviewer<TAB>boundary<TAB>overrides`."""
    var line = ctx.node_path()
    var decision = ctx.decision()
    if decision:
        ref d = decision.value()
        line += "\t" + d.reviewer + "\t" + d.boundary + "\t" + d.overrides
    append_line(decisions_path(), line)


# --- The children.


def lookup_invoice(var bill: BillingCase) raises NodeError -> BillingCase:
    var failure: Optional[NodeError]
    try:
        failure = latest_invoice()
    except e:
        raise NodeError.fatal(
            "the simulated billing API is broken: " + String(e)
        )
    if failure:
        raise failure.value().copy()
    bill.charge_cents = 4999
    bill.duplicate = True
    bill.steps.append(
        "found invoice for "
        + dollars(bill.charge_cents)
        + (" (charged twice)" if bill.duplicate else "")
    )
    return bill^


def is_duplicate(bill: BillingCase) -> Bool:
    """A routing decision inside the child: refund only a duplicate charge."""
    return bill.duplicate


def await_approval(var bill: BillingCase) -> BillingCase:
    bill.steps.append(
        "refund of " + dollars(bill.charge_cents) + " awaits approval"
    )
    return bill^


def issue_refund(var bill: BillingCase, ctx: NodeContext) raises -> BillingCase:
    # It takes its `NodeContext`: after an approval, the agent's level has a decision -- who
    # approved, at which boundary.
    record(ctx)
    var credit = String()
    if bill.credit_cents > 0:
        credit = " and credited " + dollars(bill.credit_cents)
    var approved_by = String()
    var decision = ctx.decision()
    if decision:
        approved_by = " (approved by " + decision.value().reviewer + ")"
    bill.steps.append(
        "refunded " + dollars(bill.charge_cents) + credit + approved_by
    )
    return bill^


def billing_draft_reply(var bill: BillingCase) -> BillingCase:
    if bill.duplicate:
        var reply = (
            "We charged you twice and have refunded "
            + dollars(bill.charge_cents)
            + "."
        )
        if bill.credit_cents > 0:
            reply += (
                " We have also added a "
                + dollars(bill.credit_cents)
                + " credit."
            )
        bill.reply = reply
    else:
        bill.reply = "Your invoice is correct as issued."
    bill.steps.append("drafted reply")
    return bill^


def billing_agent(
    own_retries: Int, needs_approval: Bool
) raises -> CompiledGraph[BillingCase]:
    """`LookupInvoice` -> (`IssueRefund` if it was a duplicate) -> `DraftReply`.

    With `needs_approval` (scenario 6) a human has to sign off first: `LookupInvoice` ->
    (`AwaitApproval` -> `IssueRefund` if it was a duplicate) -> `DraftReply`, where
    `AwaitApproval` is an interrupt boundary.
    """
    var graph = StateGraph[BillingCase]()
    graph.add_fallible_node("LookupInvoice", lookup_invoice)
    graph.set_recovery_policy(
        "LookupInvoice", RecoveryPolicy.retry(own_retries)
    )
    graph.add_node("IssueRefund", issue_refund)
    graph.add_node("DraftReply", billing_draft_reply)

    # The refund step is `AwaitApproval` when a human has to sign off first. It gets an ordinary
    # edge to `IssueRefund`; the interrupt boundary is what stops the run there, once the node has
    # finished.
    var refund_step = String("IssueRefund")
    if needs_approval:
        graph.add_node("AwaitApproval", await_approval)
        graph.add_interrupt_boundary("AwaitApproval")
        graph.add_edge("AwaitApproval", "IssueRefund")
        refund_step = "AwaitApproval"

    graph.add_conditional_edge("LookupInvoice", refund_step, is_duplicate)
    graph.add_edge("LookupInvoice", "DraftReply")
    graph.add_edge("IssueRefund", "DraftReply")
    return graph.compile()


def check_network(var probe: Probe) raises -> Probe:
    append_line(network_checks_path(), "check")
    probe.findings.append("network ok")
    return probe^


def firmware_ok(var probe: Probe) raises NodeError -> Probe:
    probe.findings.append("firmware 2.1 ok")
    return probe^


def firmware_too_old(var probe: Probe) raises NodeError -> Probe:
    # Its firmware is too old to diagnose remotely -- retrying can't help.
    raise NodeError.fatal("firmware 1.0 is too old to diagnose remotely")


def summarize(var probe: Probe) -> Probe:
    var checks = len(probe.findings)
    probe.findings.append(String(checks) + " checks passed")
    return probe^


def diagnostics(old_firmware: Bool) raises -> CompiledGraph[Probe]:
    """`CheckNetwork` -> `CheckFirmware` -> `Summarize`, over its own `Probe` state.
    """
    var graph = StateGraph[Probe]()
    graph.add_node("CheckNetwork", check_network)
    if old_firmware:
        graph.add_fallible_node("CheckFirmware", firmware_too_old)
    else:
        graph.add_fallible_node("CheckFirmware", firmware_ok)
    graph.add_node("Summarize", summarize)
    graph.add_edge("CheckNetwork", "CheckFirmware")
    graph.add_edge("CheckFirmware", "Summarize")
    return graph.compile()


def new_probe(job: TechCase) -> Probe:
    return Probe()


def fold_probe(job: TechCase, var probe: Probe) -> TechCase:
    var next = job.copy()
    for finding in probe.findings:
        next.steps.append("diagnostics: " + finding)
    return next^


def apply_fix(var job: TechCase) -> TechCase:
    job.attempts += 1
    # The simulated device only responds to the second attempt.
    job.fixed = job.attempts >= 2
    job.steps.append(
        "fix attempt "
        + String(job.attempts)
        + ": "
        + ("resolved" if job.fixed else "no change")
    )
    return job^


def not_fixed_yet(job: TechCase) -> Bool:
    return not job.fixed and job.attempts < 3


def tech_draft_reply(var job: TechCase) -> TechCase:
    job.reply = "Fixed after " + String(job.attempts) + " attempt(s)."
    job.steps.append("drafted reply")
    return job^


def tech_agent(old_firmware: Bool) raises -> CompiledGraph[TechCase]:
    """`Diagnose` (a subgraph) -> `ApplyFix` (loops until fixed, at most 3 times) -> `DraftReply`.
    The loop lives entirely inside the child: the desk never sees it."""
    var graph = StateGraph[TechCase]()
    graph.add_subgraph(
        "Diagnose", diagnostics(old_firmware), new_probe, fold_probe
    )
    graph.add_node("ApplyFix", apply_fix)
    graph.add_node("DraftReply", tech_draft_reply)
    graph.add_conditional_edge("ApplyFix", "ApplyFix", not_fixed_yet)
    graph.add_edge("ApplyFix", "DraftReply")
    graph.add_edge("Diagnose", "ApplyFix")
    return graph.compile()


# --- The desk.


def triage(var ticket: Ticket) -> Ticket:
    # The supervisor: classify the ticket. (Keyword matching stands in for an LLM call.)
    var text = ticket.message.lower()
    var category = String("general")
    if "charge" in text or "invoice" in text or "refund" in text:
        category = "billing"
    elif "router" in text or "wifi" in text or "crash" in text:
        category = "tech"
    ticket.log.append("triage: " + category)
    ticket.category = category
    return ticket^


def new_billing_case(ticket: Ticket) -> BillingCase:
    return BillingCase()


def fold_billing(ticket: Ticket, var bill: BillingCase) -> Ticket:
    var next = ticket.copy()
    next.reply = bill.reply
    for step in bill.steps:
        next.log.append("billing: " + step)
    return next^


def new_tech_case(ticket: Ticket) -> TechCase:
    return TechCase()


def fold_tech(ticket: Ticket, var job: TechCase) -> Ticket:
    var next = ticket.copy()
    next.reply = job.reply
    for step in job.steps:
        next.log.append("tech: " + step)
    return next^


def general_reply(var ticket: Ticket) -> Ticket:
    ticket.reply = String("Thanks for getting in touch.")
    return ticket^


def send_reply(var ticket: Ticket, ctx: NodeContext) raises -> Ticket:
    record(ctx)
    ticket.log.append("reply sent")
    return ticket^


def escalate(var ticket: Ticket) -> Ticket:
    ticket.reply = String("A human agent will contact you shortly.")
    ticket.log.append("escalated to a human")
    return ticket^


def is_billing(ticket: Ticket) -> Bool:
    return ticket.category.or_else(String()) == "billing"


def is_tech(ticket: Ticket) -> Bool:
    return ticket.category.or_else(String()) == "tech"


def support_desk(
    billing: CompiledGraph[BillingCase],
    tech: CompiledGraph[TechCase],
    retries: Int,
    fallback: Bool,
) raises -> CompiledGraph[Ticket]:
    """`Triage` -> `BillingAgent` | `TechAgent` | `GeneralReply` -> `SendReply`.

    Both agents share one recovery policy: `retries`, and with `fallback`, `Escalate` is added as
    the fallback node -- it gets no ordinary edge in, so the recovery policy is the only way there.
    """
    var graph = StateGraph[Ticket]()
    graph.add_node("Triage", triage)
    graph.add_subgraph("BillingAgent", billing, new_billing_case, fold_billing)
    graph.add_subgraph("TechAgent", tech, new_tech_case, fold_tech)
    graph.add_node("GeneralReply", general_reply)
    graph.add_node("SendReply", send_reply)
    graph.add_conditional_edge("Triage", "BillingAgent", is_billing)
    graph.add_conditional_edge("Triage", "TechAgent", is_tech)
    graph.add_edge("Triage", "GeneralReply")
    graph.add_edge("BillingAgent", "SendReply")
    graph.add_edge("TechAgent", "SendReply")
    graph.add_edge("GeneralReply", "SendReply")

    var recovery = RecoveryPolicy.retry(retries)
    if fallback:
        graph.add_node("Escalate", escalate)
        graph.add_edge("Escalate", "SendReply")
        recovery.fallback = String("Escalate")
    graph.set_recovery_policy("BillingAgent", recovery.copy())
    graph.set_recovery_policy("TechAgent", recovery^)
    return graph.compile()


def plain_desk() raises -> CompiledGraph[Ticket]:
    """A healthy billing agent with no retries of its own, a healthy tech agent, and a desk with
    no retries and no fallback."""
    return support_desk(billing_agent(0, False), tech_agent(False), 0, False)


# --- The scenarios.


def main() raises:
    # Start fresh so nothing from a previous run can leak in.
    remove_work_dir()
    makedirs(work_dir(), exist_ok=True)
    var store = InMemoryCheckpointStore()

    # --- Scenario 1: a child graph with its own state and routing. ---

    print("=== Scenario 1: a billing ticket -- BillingAgent is a subgraph ===")
    new_billing_api(0)
    var desk = plain_desk()
    var ticket = completed(
        desk.run(
            "ticket-1",
            Ticket.new("I was charged twice for invoice 1042"),
            store,
        )
    )
    print_ticket(ticket)
    print(
        "  The desk's Ticket has no invoice or refund fields -- the agent's own"
        " BillingCase did the work, and the output mapper folded its steps back"
        " in."
    )
    var billing_log: List[String] = [
        "triage: billing",
        "billing: found invoice for $49.99 (charged twice)",
        "billing: refunded $49.99",
        "billing: drafted reply",
        "reply sent",
    ]
    check(
        same(ticket.log, billing_log),
        "expected the billing agent's steps folded into the desk's log",
    )
    check(
        ticket.reply.or_else(String())
        == "We charged you twice and have refunded $49.99.",
        "expected the refund reply",
    )

    # --- Scenario 2: a child with a loop, and a grandchild. ---

    print()
    print(
        "=== Scenario 2: a tech ticket -- TechAgent loops, and nests a subgraph"
        " ==="
    )
    desk = plain_desk()
    ticket = completed(
        desk.run("ticket-2", Ticket.new("My router keeps crashing"), store)
    )
    print_ticket(ticket)
    print(
        "  Supervisor -> TechAgent -> Diagnose: three graphs deep, and the loop"
        " inside TechAgent is invisible to the desk."
    )
    check(
        same(ticket.log, fixed_tech_log()),
        "expected the nested diagnostics and the fix loop in the log",
    )

    # --- Scenario 3: the child recovers itself. ---

    print()
    print(
        "=== Scenario 3: the billing API times out twice -- the child's own"
        " retry(2) ==="
    )
    new_billing_api(2)
    desk = support_desk(billing_agent(2, False), tech_agent(False), 0, False)
    ticket = completed(
        desk.run("ticket-3", Ticket.new("Please refund my invoice"), store)
    )
    print(
        "  Completed after "
        + String(billing_calls())
        + " billing API calls. The desk's policy (retry 0) never fired: the"
        " child handled it."
    )
    print("  Reply: " + ticket.reply.or_else("(none)"))
    check(billing_calls() == 3, "expected the child to retry twice (3 calls)")
    check(
        not store.load("ticket-3"),
        "expected no checkpoint: nothing failed from the desk's point of view",
    )
    var leaked = False
    for line in ticket.log:
        if "timed out" in line:
            leaked = True
    check(not leaked, "expected the timeouts to stay inside the child")

    # --- Scenario 4: the parent's policy applies to the whole child. ---

    print()
    print(
        "=== Scenario 4: the billing API is down -- child retry(1), desk"
        " retry(1) + fallback 'Escalate' ==="
    )
    new_billing_api(BILLING_DOWN)
    desk = support_desk(billing_agent(1, False), tech_agent(False), 1, True)
    ticket = completed(
        desk.run("ticket-4", Ticket.new("Where is my refund?"), store)
    )
    print(
        "  "
        + String(billing_calls())
        + " billing API calls: the child makes 2 per run (1 + its retry), and"
        " the desk's retry re-ran the whole child once."
    )
    print_ticket(ticket)
    print(
        "  Escalate ran on the ticket from before BillingAgent started, so none"
        " of the child's steps are in the log."
    )
    check(billing_calls() == 4, "expected 2 child runs of 2 calls each")
    var escalated_log: List[String] = [
        "triage: billing",
        "escalated to a human",
        "reply sent",
    ]
    check(
        same(ticket.log, escalated_log),
        "expected the fallback to run on the pre-agent state",
    )

    # --- Scenario 5: a fatal error two levels down. ---

    print()
    print(
        "=== Scenario 5: the device firmware is too old -- fatal in Diagnose,"
        " desk retry(3), no fallback ==="
    )
    new_billing_api(0)
    desk = support_desk(billing_agent(0, False), tech_agent(True), 3, False)
    var result = desk.run("ticket-5", Ticket.new("My wifi is down"), store)
    if not result.is_failed() or result.error.value().kind != NODE_FAILED:
        fail("expected Failed(NodeFailed), got " + describe(result))
    ref error = result.error.value()
    print(
        "  Failed: '"
        + error.node
        + "' gave up after "
        + String(error.attempts)
        + " attempt(s):"
    )
    print("    " + error.message)
    print(
        "  The error names every level, and the fatal kind survived both"
        " hand-offs, so none of the 3 retries was used."
    )
    check(
        error.node == "TechAgent" and error.attempts == 1,
        "expected a single attempt at TechAgent",
    )
    check(
        error.message
        == "subgraph 'TechAgent' failed at 'Diagnose' after 1 attempt(s):"
        " subgraph 'Diagnose' failed at 'CheckFirmware' after 1 attempt(s):"
        " firmware 1.0 is too old to diagnose remotely",
        "expected the failure message to name every level",
    )

    var checkpoint = saved(store, "ticket-5")
    ref top = checkpoint.levels[0]
    var error_kind = (
        top.metadata.copy()
        .or_else(Dict[String, String]())
        .get("error_kind", String())
    )
    var frozen_log = parse_state[Ticket](top.frozen_state).log.copy()
    print(
        "  Persisted checkpoint: "
        + top.status
        + " at '"
        + top.suspended_node.or_else("?")
        + "', error_kind = "
        + error_kind
        + "."
    )
    print(
        "  Its frozen state is the desk's Ticket from before TechAgent ran: log"
        " = "
        + json_list(frozen_log)
    )
    check(top.status == STATUS_FAILED, "expected a failed checkpoint")
    check(error_kind == "fatal", "expected the fatal kind to survive")
    var pre_agent: List[String] = ["triage: tech"]
    check(
        same(frozen_log, pre_agent),
        "expected the pre-agent ticket in the checkpoint",
    )

    # Each failed subgraph node nests its child's own failed checkpoint, down to the node that
    # failed.
    print(
        "  It nests each child's own failed checkpoint (schema_version "
        + top.schema_version
        + "):"
    )
    for i in range(1, len(checkpoint.levels)):
        ref level = checkpoint.levels[i]
        print(
            "    thread '"
            + level.thread_id
            + "': "
            + level.status
            + " at '"
            + level.suspended_node.or_else("?")
            + "', state "
            + level.frozen_state
        )
    check(
        top.schema_version == NESTED_CHECKPOINT_SCHEMA_VERSION,
        "expected a nested checkpoint to be schema 1.1.0",
    )
    check(
        len(checkpoint.levels) == 3
        and is_level(
            checkpoint,
            1,
            "TechAgent",
            "Diagnose",
            '{"attempts":0,"fixed":false,"reply":"","steps":[]}',
        )
        and is_level(
            checkpoint,
            2,
            "Diagnose",
            "CheckFirmware",
            '{"findings":["network ok"]}',
        ),
        "expected TechAgent's and Diagnose's own failed checkpoints, nested",
    )

    var failed_at = waiting_at(checkpoint)
    print("  Failed at: " + "/".join(failed_at))
    var innermost: List[String] = ["TechAgent", "Diagnose", "CheckFirmware"]
    check(
        same(failed_at, innermost),
        "expected the failure to be recorded at the innermost node",
    )

    # Later -- the device's firmware has been updated. A new desk (and a new count of network
    # checks) resumes the failed thread.
    print(
        "  ... the device's firmware is updated, and the ticket is resumed ..."
    )
    clear(network_checks_path())
    desk = support_desk(billing_agent(0, False), tech_agent(False), 3, False)
    ticket = completed(
        desk.resume(
            "ticket-5", HumanSignal.approve("ops@support.example"), store
        )
    )
    print_ticket(ticket)
    var checks = network_checks()
    print(
        "  "
        + String(checks)
        + " network checks after the resume: it re-entered Diagnose at"
        " CheckFirmware, with the finding it had kept."
    )
    check(
        checks == 0,
        "expected the resume to skip the checks that had already passed",
    )
    check(
        same(ticket.log, fixed_tech_log()),
        "expected the resumed run to finish the tech ticket",
    )

    # --- Scenario 6: a human's approval, inside a child. ---

    print()
    print(
        "=== Scenario 6: a refund needs a human's approval -- an interrupt"
        " boundary inside BillingAgent ==="
    )
    new_billing_api(0)
    desk = support_desk(billing_agent(0, True), tech_agent(False), 0, False)
    result = desk.run(
        "ticket-6", Ticket.new("I was charged twice for invoice 1042"), store
    )
    if not result.is_interrupted():
        fail("expected Interrupted, got " + describe(result))
    ref interruption = result.interruption.value()
    var frozen_ticket_log = result.state.value().log.copy()
    print(
        "  The whole run froze: suspended at '"
        + interruption.suspended_node
        + "', and a resume will re-enter '"
        + interruption.next_node
        + "'."
    )
    print(
        "  The desk's frozen Ticket is the one from before BillingAgent"
        " started: log = "
        + json_list(frozen_ticket_log)
    )
    check(
        interruption.suspended_node == "BillingAgent"
        and interruption.next_node == "BillingAgent",
        "expected the run to freeze at the subgraph node",
    )
    var pre_billing: List[String] = ["triage: billing"]
    check(
        same(frozen_ticket_log, pre_billing),
        "expected the pre-agent ticket to be frozen",
    )
    check(
        billing_calls() == 1,
        "expected one billing API call before the freeze",
    )

    # What was persisted: the desk's checkpoint, with the agent's own inside it.
    var frozen = saved(store, "ticket-6")
    if len(frozen.levels) < 2:
        fail("expected the agent's checkpoint nested in the desk's")
    ref child = frozen.levels[1]
    var child_steps = parse_state[BillingCase](child.frozen_state).steps.copy()
    print(
        "  Persisted: schema_version "
        + frozen.levels[0].schema_version
        + ", with the agent's own checkpoint nested inside:"
    )
    print(
        "    thread '"
        + child.thread_id
        + "' waiting at '"
        + child.suspended_node.or_else("?")
        + "', its steps so far = "
        + json_list(child_steps)
    )
    check(
        frozen.levels[0].schema_version == NESTED_CHECKPOINT_SCHEMA_VERSION,
        "expected a nested checkpoint to be schema 1.1.0",
    )
    check(
        child.thread_id == "BillingAgent"
        and child.suspended_node.or_else(String()) == "AwaitApproval",
        "expected the agent to wait at AwaitApproval",
    )
    var steps_so_far: List[String] = [
        "found invoice for $49.99 (charged twice)",
        "refund of $49.99 awaits approval",
    ]
    check(
        same(child_steps, steps_so_far),
        "expected the agent's steps so far in its own checkpoint",
    )

    # Later -- a different process, so a new desk and a new billing API whose call count starts
    # at zero: any call the agent made to it would show.
    print("  ... a reviewer approves, and adds a $5.00 goodwill credit ...")
    new_billing_api(0)
    clear(decisions_path())
    desk = support_desk(billing_agent(0, True), tech_agent(False), 0, False)
    # A typed override: `credit_cents` is a number in `BillingCase`, the agent's state. The desk's
    # `Ticket` has no such field. A resume's signal answers the innermost level that froze.
    var approval = HumanSignal.approve("dana@support.example").with_override(
        "credit_cents", 500
    )
    ticket = completed(desk.resume("ticket-6", approval, store))
    print_ticket(ticket)
    print(
        "  "
        + String(billing_calls())
        + " billing API calls after the resume: the agent picked up at"
        " IssueRefund, right after its boundary, instead of starting over."
    )
    print(
        "  The override went to BillingAgent's own state ('credit_cents' is a"
        " BillingCase field) -- the desk's Ticket has no such field."
    )
    check(
        billing_calls() == 0,
        "expected the resumed agent not to call the billing API again",
    )
    var approved_log: List[String] = [
        "triage: billing",
        "billing: found invoice for $49.99 (charged twice)",
        "billing: refund of $49.99 awaits approval",
        (
            "billing: refunded $49.99 and credited $5.00 (approved by"
            " dana@support.example)"
        ),
        "billing: drafted reply",
        "reply sent",
    ]
    check(
        same(ticket.log, approved_log),
        (
            "expected the agent to resume after its boundary with the approval"
            " applied"
        ),
    )
    check(
        ticket.reply.or_else(String())
        == "We charged you twice and have refunded $49.99. We have also added"
        " a $5.00 credit.",
        "expected the credit in the reply",
    )

    # The decision is recorded at the level whose boundary was answered: the agent's.
    var seen = read_lines(decisions_path())
    for line in seen:
        var fields = line.split("\t")
        var saw = String("no decision")
        if len(fields) == 4:
            saw = (
                String(fields[1]) + "'s approval at '" + String(fields[2]) + "'"
            )
        print("  " + String(fields[0]) + " saw " + saw)
    var expected_seen: List[String] = [
        (
            "BillingAgent/IssueRefund\tdana@support.example\tAwaitApproval\t"
            + '{"credit_cents":500}'
        ),
        "SendReply",
    ]
    check(
        same(seen, expected_seen),
        "expected the decision inside the agent and none at the desk",
    )
    print(
        "  The decision belongs to BillingAgent's level. The desk's own nodes"
        " don't see it."
    )

    # A frozen checkpoint is resumed once.
    var again = desk.resume("ticket-6", HumanSignal.approve("x"), store)
    if not again.is_failed() or again.error.value().kind != EXECUTION_ABORTED:
        fail("expected Failed(ExecutionAborted), got " + describe(again))
    var refusal = again.error.value().message
    print("  Resuming the same checkpoint again is refused: " + refusal)
    check(
        refusal == "checkpoint for thread 'ticket-6' was already resumed",
        "expected the second resume to be refused",
    )

    # --- Step 7: the parent's definition carries its children. ---

    print()
    print(
        "=== Step 7: the desk's exported definition carries each child's whole"
        " graph ==="
    )
    var definition = support_desk(
        billing_agent(0, True), tech_agent(False), 1, True
    ).to_definition()
    print_definition(definition, 0, "SupportDesk", "  ")
    var tech = subgraph(definition, 0, "TechAgent")
    var diagnose = subgraph(definition, tech, "Diagnose") if tech >= 0 else -1
    var billing = subgraph(definition, 0, "BillingAgent")
    var diagnose_nodes: List[String] = [
        "CheckNetwork",
        "CheckFirmware",
        "Summarize",
    ]
    check(
        diagnose >= 0
        and same(node_names(definition, diagnose), diagnose_nodes),
        "expected the definition to nest the grandchild's graph",
    )
    var boundary_exported = False
    if billing >= 0:
        for node in definition.levels[billing].nodes:
            if node.name == "AwaitApproval" and node.is_boundary:
                boundary_exported = True
    check(
        billing >= 0
        and definition.levels[billing].schema_version == "1.6.0"
        and boundary_exported,
        (
            "expected BillingAgent's level to export its boundary at"
            " schema_version 1.6.0"
        ),
    )
    check(
        definition.levels[0].schema_version == "1.1.0"
        and definition.levels[tech].schema_version == "1.1.0"
        and definition.levels[diagnose].schema_version == "1.0.0",
        "expected each level's own schema_version",
    )
    print("  One definition describes all three levels, boundary included.")

    remove_work_dir()

    print()
    print(
        "=== Done: a supervisor routed to child graphs with their own state,"
        " failures kept their kind, their path and their place, the desk's"
        " policy governed each child as one node, and a human's approval froze"
        " the desk mid-agent and resumed inside it. ==="
    )


def fixed_tech_log() -> List[String]:
    """What a healthy tech ticket's log ends up as (scenarios 2 and 5)."""
    var log: List[String] = [
        "triage: tech",
        "tech: diagnostics: network ok",
        "tech: diagnostics: firmware 2.1 ok",
        "tech: diagnostics: 2 checks passed",
        "tech: fix attempt 1: no change",
        "tech: fix attempt 2: resolved",
        "tech: drafted reply",
        "reply sent",
    ]
    return log^


def print_ticket(ticket: Ticket):
    print("  Reply: " + ticket.reply.or_else("(none)"))
    print("  Log:")
    for line in ticket.log:
        print("    - " + line)


def print_definition(
    definition: GraphDefinition, level: Int, name: String, indent: String
):
    """One line per level: its nodes, a subgraph's child indented under it."""
    ref nodes = definition.levels[level].nodes
    var names = List[String]()
    for node in nodes:
        names.append(node.name + (" [boundary]" if node.is_boundary else ""))
    print(
        indent
        + name
        + " (schema_version "
        + definition.levels[level].schema_version
        + "): "
        + ", ".join(names)
    )
    for node in nodes:
        if node.kind == KIND_SUBGRAPH and node.child >= 0:
            print_definition(definition, node.child, node.name, indent + "  ")


def subgraph(definition: GraphDefinition, level: Int, name: String) -> Int:
    """The level of the subgraph node `name`'s child, if level `level` has one; else -1.
    """
    for node in definition.levels[level].nodes:
        if node.name == name and node.kind == KIND_SUBGRAPH:
            return node.child
    return -1


def node_names(definition: GraphDefinition, level: Int) -> List[String]:
    var names = List[String]()
    for node in definition.levels[level].nodes:
        names.append(node.name)
    return names^


def waiting_at(checkpoint: Checkpoint) -> List[String]:
    """Where a checkpoint stands at every level, from the outermost in, as Rust's `waiting_at`.
    """
    var path = List[String]()
    for level in checkpoint.levels:
        path.append(level.suspended_node.or_else(String()))
    return path^


def is_level(
    checkpoint: Checkpoint,
    index: Int,
    thread_id: String,
    node: String,
    state: String,
) -> Bool:
    """Whether level `index` is thread `thread_id`'s failed checkpoint at `node`, holding `state`.
    """
    ref level = checkpoint.levels[index]
    return (
        level.thread_id == thread_id
        and level.status == STATUS_FAILED
        and level.suspended_node.or_else(String()) == node
        and level.frozen_state == state
    )


def saved(
    store: InMemoryCheckpointStore, thread_id: String
) raises -> Checkpoint:
    var checkpoint = store.load(thread_id)
    if not checkpoint:
        fail("expected a checkpoint for '" + thread_id + "'")
    return checkpoint.value().copy()


def json_list(items: List[String]) -> String:
    var out = String("[")
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += json_string(items[i])
    return out + "]"


def same(a: List[String], b: List[String]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def completed(var result: GraphExecutionResult[Ticket]) -> Ticket:
    if not result.is_completed():
        fail("expected Completed, got " + describe(result))
    return result.state.take()


def describe(result: GraphExecutionResult[Ticket]) -> String:
    if result.is_completed():
        return "Completed"
    if result.is_interrupted():
        return "Interrupted"
    if result.is_cancelled():
        return "Cancelled"
    ref error = result.error.value()
    return "Failed(" + error.kind + ": " + error.message + ")"


def remove_work_dir() raises:
    if not exists(work_dir()):
        return
    for name in listdir(work_dir()):
        remove(work_dir() + "/" + name)
    rmdir(work_dir())


def check(ok: Bool, what: String):
    if not ok:
        fail(what)


def fail(what: String):
    print("check failed: " + what, file=stderr)
    exit(1)
