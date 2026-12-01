# Operator workflows

Migration `027_create_agentkit_operator_workflows` adds four optional pieces to
the Rails engine. They reuse the existing Flow, HITL and Memory engines; no
computer-use tools, generic connectors or implicit approvals are added.

## Routines

Configure `console.enabled`, `console.guard` and `console.principal_resolver`
before opening `/agentkit/routines`. The form accepts a **registered Flow**,
JSON input and one of: one-time ISO 8601 execution, interval of at least 60
seconds, or daily local time in an IANA time zone. Programmatic creation uses
the same scoped API:

```ruby
Agentkit::Routines.create!(
  name: "Morning brief", flow_name: "MorningBriefFlow",
  schedule_kind: "daily", time_zone: "America/Mexico_City",
  hour: 8, minute: 0, input: { team_id: 7 }, context: operator_context
)
```

The engine registers one `RoutineTickJob` per minute when `sidekiq-cron` is
available. Otherwise schedule that job in the host. Each due time has a unique
occurrence receipt; duplicate ticks and duplicate dispatch jobs do not create
another Flow run. Missed intervals/days coalesce to one occurrence and the
next future time. A spring-forward nonexistent wall time is skipped; a
fall-back repeated wall time fires once. The Flow's own human gates still
govern sensitive steps.

If a worker dies after claiming an occurrence but before recording the Flow
run ID, it remains `dispatching` and appears in `/agentkit/attention` after
five minutes. Do **not** blindly retry it: a Flow might already have been
enqueued. Reconcile the run first. Failed dispatches also appear in the
attention inbox. This favors no duplicate side effects over automatic retry
of an ambiguous dispatch in the legacy path. Durable initial dispatch below
keeps new routine claims and their Flow receipts in the same transaction.

## Attention inbox

`/agentkit/attention` combines scoped pending suggestions, failed or
human-waiting runs, routine issues, memory proposals and operations
escalations. Suggestions and memory proposals can be reviewed on the same page.
Each form submits the revision the operator saw and uses the original guarded
decision path. A changed record must be opened again. Recent decisions show
the recorded status. The console is off by default.

To include governed actions, configure `console.action_guard` with a callback
receiving the authenticated principal, proposal and context. It must return
`true` only for actions the operator may see and review in the current
account. Action records carry a tenant key, so the host supplies the account
boundary here. The engine also checks the tenant, the principal's capability
permission and separation of duties. Supply an `Agentkit::Principal` or a
principal with `agentkit_permissions` from the console's principal resolver.
Argument previews follow `console.payload_guard`.

## Work in progress

`/agentkit/attention/work` shows active Flows, links to the suggestions
blocking a human gate, and upcoming routines. To include supervised runs,
set `console.unattended_run_resolver` to a callable that takes a context
and returns the host's configured `Harness::UnattendedRun` instance.
The service enforces its read policy and returns status, reason, deadline and
attempt count. Terminal escalations remain in the attention inbox.

When `console.operational_view` is enabled, supervised run IDs link to the
read-only run view and its existing access policy.

## Review metrics

`/agentkit/attention/metrics` shows the count, median and 90th percentile
of time from suggestion creation to human decision in the current account.
The report compares decisions made directly in Attention, those made in a
detail view opened from Attention, and those made in Suggestions. It uses up
to 1,000 recent decisions from the past seven days. Each sample is a completed
decision, so it measures elapsed time for completed reviews and includes any
time the suggestion spent waiting for review.

For a pilot, use comparable suggestions and reviewers in the same account
and alternate the starting page between Attention and Suggestions during the
same week. Keep a record of each assigned starting page and whether the review
was completed. Compare completion rates alongside the elapsed times. Record
whether Attention reviewers needed to open the detail view. The dashboard
groups completed reviews by where the decision was submitted and omits
unfinished reviews, so the assignment record is needed to evaluate the pilot.

## Async delegation

`Agentkit::Delegations.dispatch!(flow: MyFlow, input: { ... }, context: ctx)`
returns a durable Flow run receipt. `Delegations.receipt(run_id, context: ctx)`
reads status/output/error only within the same tenant/account. The target must
be a registered Flow. For a coordinator that must resume automatically after
multiple delegates, use Flow's existing `parallel` and `join` nodes; this
receipt API is for out-of-band hand-offs and does not invent a second agent
execution or approval path.

### Durable initial dispatch

Install engine migration `034_create_agentkit_flow_dispatches` and enable
`config.flow.durable_dispatch = true` for Rails with the ActiveRecord Flow
store and an asynchronous dispatcher. `perform_later` writes the run and its
dispatch intent in one transaction. It attempts publication immediately when
the caller is outside a transaction. Runs submitted inside another transaction,
including routine occurrences, become eligible after the transaction commits.

Sidekiq Cron schedules `Agentkit::FlowDispatchJob` every minute when available.
With another scheduler, run that job periodically or schedule
`bin/rails agentkit:dispatch_flows`. The task prints the number of intents
processed. Pending intents keep the attempt count, next delivery time and last
error class. Failed publication backs off. Expired claims become eligible again
and successful publication removes the intent. Queue delivery can repeat if a
publisher crash precedes acknowledgement. Existing Flow checkpoints deduplicate
advance jobs. This covers the initial advance and leaves subsequent Flow
transitions on their existing dispatch paths.

### Authorized retry of a stale branch

In a `parallel` declaration, opt in with `branch_effect: :read_only` and
`retry_stale_after: 30` (seconds). Declare read-only only for branches whose
execution is safe to repeat. Deploy the new code to every worker before
enabling retry in a flow definition. A branch claimed by an older worker has
no attempt identity and is ineligible for reassignment.

```ruby
Agentkit::Flow::Worker.retry_stale_branch!(run_id, step_id, context: operator_context,
  authorize: ->(run_id, step_id, ctx) { FlowPolicy.retry_branch?(run_id, step_id, ctx) })
```

Call this from a trusted worker outside a caller transaction. It runs the
replacement in that worker only when the original attempt is still running
past the configured age. At most one replacement can take over. The current
attempt alone can publish a result or release the join. The original process
may still be executing, so budget for overlapping work when choosing an age.

## Reviewable memory

`Agentkit::MemoryReviews.propose!(content: ..., tags: ..., context: ctx)`
persists a proposal but **does not** make it recallable. A guarded operator
approves or rejects it at `/agentkit/memory_proposals`. Approval writes through
the existing Memory policy. Undo archives the resulting memory instead of
deleting it. Proposed, approved/rejected and undone transitions are recorded
in an append-only review journal. Every lookup is tenant/account scoped.
