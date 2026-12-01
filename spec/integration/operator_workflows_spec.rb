# frozen_string_literal: true

require "rails_helper"

class OperatorWorkflowFlow < Agentkit::Flow
  input :message
  step(:complete) { |ctx| ctx.input[:message] }
end

class MandatedToolFlow < Agentkit::Flow
  step(:call_tool) do |ctx|
    Agentkit::ToolContract.new(name: :private_lookup, callable: -> { "sensitive" }).invoke(context: ctx.context).result
  end
end

class AcceptedWorkflowFlow < Agentkit::Flow
  input :number
  step(:normalize, accept: ->(value, _ctx) { value.even? },
    repair: ->(value, _ctx, _attempt, _reason) { value + 1 }, max_repairs: 1) { |ctx| ctx.input[:number] }
  step(:finish) { |ctx| ctx[:normalize].value * 2 }
end

RSpec.describe "Operator workflows", :integration do
  let(:account) { account! }
  let(:context) do
    Agentkit::Context.new(account: account, tenant_key: account.tenant_key,
                          principal: "operator:1")
  end

  before do
    Agentkit::Flow::Registry.register(OperatorWorkflowFlow)
    Agentkit.config.flow.dispatcher = :test
    Agentkit::Flow.dispatcher = nil
  end

  after do
    Agentkit.config.flow.dispatcher = :active_job
    Agentkit::Flow.dispatcher = nil
    Agentkit::TaskMandate.authorizer = nil
  end

  it "claims each scheduled occurrence once and keeps its Flow receipt" do
    due = 2.minutes.from_now
    routine = Agentkit::Routines.create!(
      name: "Daily brief", flow_name: "OperatorWorkflowFlow", schedule_kind: "once",
      time_zone: "America/Mexico_City", at: due, input: { message: "hello" }, context: context
    )

    expect(Agentkit::Routines.tick!(at: due + 1.second)).to eq(1)
    expect(Agentkit::Routines.tick!(at: due + 1.second)).to eq(0)
    occurrence = routine.occurrences.first
    expect(routine.reload.status).to eq("paused")

    expect(Agentkit::Routines.dispatch!(occurrence.id)).to be_nil
    expect(occurrence.reload.status).to eq("dispatched")
    expect(occurrence.flow_run_id).to be_present
    expect(Agentkit::RunRecord.where(run_id: occurrence.flow_run_id).count).to eq(1)
  end

  it "skips a nonexistent daylight-saving wall time" do
    after = Time.utc(2026, 3, 8, 6, 30) # 01:30 in New York before the spring jump
    next_at = Agentkit::Routines.next_daily(after, "America/New_York", 2, 30)
    expect(next_at.strftime("%Y-%m-%d %H:%M")).to eq("2026-03-09 02:30")
  end

  it "isolates memory proposals, records decisions, and archives an undo" do
    proposal = Agentkit::MemoryReviews.propose!(
      content: "Acme prefers concise reports", tags: %w[acme preference],
      source_agent: "ResearchAgent", context: context
    )
    expect(Agentkit::MemoryRecord.where(content: proposal.content)).to be_empty

    Agentkit::MemoryReviews.approve!(proposal.id, actor: "operator:1", context: context)
    expect(proposal.reload.status).to eq("approved")
    expect(Agentkit::MemoryRecord.find(proposal.memory_id).status).not_to eq("archived")

    other = account!
    other_context = Agentkit::Context.new(account: other, tenant_key: other.tenant_key,
                                          principal: "operator:2")
    expect { Agentkit::MemoryReviews.undo!(proposal.id, actor: "operator:2", context: other_context) }
      .to raise_error(ActiveRecord::RecordNotFound)

    Agentkit::MemoryReviews.undo!(proposal.id, actor: "operator:1", context: context)
    expect(Agentkit::MemoryRecord.find(proposal.memory_id).status).to eq("archived")
    expect(proposal.review_events.order(:id).pluck(:event)).to eq(%w[proposed approved undone])
    expect { proposal.review_events.first.update!(actor: "tampered") }
      .to raise_error(ActiveRecord::ReadOnlyRecord)
  end

  it "does not embed an archived review proposal during a later batch flush", :pgvector do
    Agentkit.config.memory.embedding.policy = :batched
    Agentkit.config.memory.embedding.batch_size = 100
    proposal = Agentkit::MemoryReviews.propose!(content: "temporary fact", context: context)
    Agentkit::MemoryReviews.approve!(proposal.id, actor: "operator:1", context: context)
    proposal.reload
    expect(Agentkit::MemoryRecord.find(proposal.memory_id).embedding_status).to eq("pending")

    Agentkit::MemoryReviews.undo!(proposal.id, actor: "operator:1", context: context)
    expect(Agentkit.with_context(context) { Agentkit::Memory.embedder.flush! }).to eq(0)
  end

  it "returns a tenant-scoped receipt for an asynchronous Flow delegation" do
    receipt = Agentkit::Delegations.dispatch!(
      flow: OperatorWorkflowFlow, input: { message: "research" }, context: context
    )
    expect(Agentkit::Delegations.receipt(receipt.run_id, context: context).status).to eq("pending")

    other = account!
    other_context = Agentkit::Context.new(account: other, tenant_key: other.tenant_key,
                                          principal: "operator:2")
    expect(Agentkit::Delegations.receipt(receipt.run_id, context: other_context)).to be_nil
  end

  it "persists acceptance evidence and rejected fingerprints across an async Flow" do
    Agentkit::Flow::Registry.register(AcceptedWorkflowFlow)
    receipt = Agentkit::Delegations.dispatch!(flow: AcceptedWorkflowFlow,
      input: { number: 3 }, context: context)
    Agentkit::Flow.dispatcher.drain

    row = Agentkit::RunRecord.find_by!(run_id: receipt.run_id)
    step = row.steps.find_by!(step_name: "normalize")
    expect(row.status).to eq("completed")
    expect(step.output.dig("acceptance", "verdict")).to eq("accepted")
    expect(step.attempts.count { |item| item["kind"] == "acceptance_rejected" }).to eq(1)
    expect(row.steps.find_by!(step_name: "finish").output.dig("result", "value")).to eq(8)
  end

  it "holds a mandated run when its policy changes and resumes after authorization returns" do
    allowed = true
    Agentkit::TaskMandate.authorizer = ->(data, _phase, _ctx) { allowed && data["policy_version"] == "v1" }
    mandate = Agentkit::TaskMandate.issue(flow: "OperatorWorkflowFlow", source: "github",
      resource: "org/repo", thread: "issue:42", policy_version: "v1", context: context)
    receipt = Agentkit::Delegations.dispatch!(flow: OperatorWorkflowFlow,
      input: { message: "review" }, context: context, mandate: mandate)
    expect(Agentkit::RunRecord.find_by!(run_id: receipt.run_id).context.dig("metadata", "task_mandate", "digest")).to be_present
    expect { Agentkit::TaskMandate.guard_run!(Agentkit::Flow.shared_store.find_run_by_uuid(receipt.run_id,
      scope: { tenant_key: context.tenant_key, account_id: account.id })) }.not_to raise_error

    allowed = false
    expect { OperatorWorkflowFlow.resume(receipt.run_id, context: context, mode: :sync) }
      .to raise_error(Agentkit::PolicyDenied)
    Agentkit::Flow::Worker.advance(receipt.run_id, { tenant_key: context.tenant_key, account_id: account.id })
    expect(Agentkit::RunRecord.find_by!(run_id: receipt.run_id).status).to eq("waiting_human")
    expect(Agentkit::RunStepRecord.where(run_id: Agentkit::RunRecord.find_by!(run_id: receipt.run_id).id)).to be_empty

    allowed = true
    expect { Agentkit::TaskMandate.guard_run!(Agentkit::Flow.shared_store.find_run_by_uuid(receipt.run_id,
      scope: { tenant_key: context.tenant_key, account_id: account.id })) }.not_to raise_error
    Agentkit::Flow::Worker.advance(receipt.run_id, { tenant_key: context.tenant_key, account_id: account.id })
    expect(Agentkit::RunRecord.find_by!(run_id: receipt.run_id).status).to eq("completed")
  end

  it "stops an already queued fan-out branch when its mandate is revoked" do
    Agentkit::Flow::Registry.register(DummyFlow)
    allowed = true
    Agentkit::TaskMandate.authorizer = ->(_data, _phase, _ctx) { allowed }
    widget = Widget.create!(account: account, name: "mandated")
    mandate = Agentkit::TaskMandate.issue(flow: "DummyFlow", source: "github",
      resource: "org/repo", thread: "issue:77", policy_version: "v1", context: context)
    receipt = Agentkit::Delegations.dispatch!(flow: DummyFlow, input: { widget: widget },
      context: context, mandate: mandate)
    queue = Agentkit::Flow.dispatcher
    queue.drain(limit: 1)
    expect(Agentkit::RunRecord.find_by!(run_id: receipt.run_id).status).to eq("waiting_join")

    allowed = false
    queue.drain(limit: 1)
    expect(Agentkit::RunRecord.find_by!(run_id: receipt.run_id).status).to eq("waiting_human")
    expect(Agentkit::RunStepRecord.where(kind: "branch", status: "completed").count).to eq(0)

    allowed = true
    branch = Agentkit::RunStepRecord.where(kind: "branch", status: "pending").first
    Agentkit::Flow::Worker.run_branch(receipt.run_id, branch.id,
      { tenant_key: context.tenant_key, account_id: account.id })
    queue.drain
    expect(Agentkit::RunRecord.find_by!(run_id: receipt.run_id).status).to eq("completed")
  end

  it "preserves tool restrictions when manually resuming a task" do
    Agentkit::Flow::Registry.register(MandatedToolFlow)
    Agentkit::TaskMandate.authorizer = ->(*) { true }
    mandate = Agentkit::TaskMandate.issue(flow: "MandatedToolFlow", source: "github",
      resource: "org/repo", thread: "issue:88", policy_version: "v1", context: context)
    receipt = Agentkit::Delegations.dispatch!(flow: MandatedToolFlow, input: {},
      context: context, mandate: mandate)
    expect { MandatedToolFlow.resume(receipt.run_id, context: context, mode: :sync) }
      .not_to raise_error
    expect(Agentkit::RunRecord.find_by!(run_id: receipt.run_id).status).to eq("failed")
  end

  it "deduplicates source events and routes only to the subscribed task" do
    Agentkit::TaskMandate.authorizer = ->(_data, _phase, _ctx) { true }
    mandate = Agentkit::TaskMandate.issue(flow: "OperatorWorkflowFlow", source: "github",
      resource: "org/repo", thread: "issue:42", policy_version: "v1", context: context)
    receipt = Agentkit::Delegations.dispatch!(flow: OperatorWorkflowFlow,
      input: { message: "review" }, context: context, mandate: mandate)
    Agentkit::TaskEvents.subscribe!(run_id: receipt.run_id, context: context)
    auth = ->(_source, _resource, _thread, _event, _ctx) { true }
    event = { "kind" => "comment", "text" => "CI failed" }
    first = Agentkit::TaskEvents.ingest!(source: "github", resource: "org/repo", thread: "issue:42",
      event_id: "comment:9", payload: event, context: context, authorize: auth)
    second = Agentkit::TaskEvents.ingest!(source: "github", resource: "org/repo", thread: "issue:42",
      event_id: "comment:9", payload: event, context: context, authorize: auth)
    expect(first).to eq(second)
    expect(first[:run_id]).to eq(receipt.run_id)
    expect(Agentkit::TaskEvents.pending(run_id: receipt.run_id, context: context).size).to eq(1)
    expect(Agentkit::TaskEvents.metrics(run_id: receipt.run_id, context: context)[:events_received]).to eq(1)
    expect { Agentkit::TaskEvents.ingest!(source: "github", resource: "org/repo", thread: "issue:42",
      event_id: "comment:9", payload: { "text" => "changed" }, context: context, authorize: auth) }
      .to raise_error(Agentkit::IdempotencyConflict)

    Agentkit::TaskEvents.mark_consumed!(run_id: receipt.run_id, event_key: first[:event_key], context: context)
    expect(Agentkit::TaskEvents.pending(run_id: receipt.run_id, context: context)).to be_empty
    expect(Agentkit::TaskEvents.prune_consumed!(before: 1.minute.from_now, context: context,
      authorize: ->(_action, _ctx) { true })).to eq(1)
    expect(Agentkit::TaskEventRecord.find_by!(event_key: first[:event_key]).payload).to eq({})
    expect(Agentkit::TaskEvents.ingest!(source: "github", resource: "org/repo", thread: "issue:42",
      event_id: "comment:9", payload: event, context: context, authorize: auth)).to eq(first)
    expect(Agentkit::TaskEvents.ingest!(source: "github", resource: "org/repo", thread: "issue:43",
      event_id: "comment:10", payload: event, context: context, authorize: auth)).to be_nil
  end

  it "refuses an event from an unauthenticated source or another tenant" do
    Agentkit::TaskMandate.authorizer = ->(_data, _phase, _ctx) { true }
    mandate = Agentkit::TaskMandate.issue(flow: "OperatorWorkflowFlow", source: "github",
      resource: "org/repo", thread: "issue:42", policy_version: "v1", context: context)
    receipt = Agentkit::Delegations.dispatch!(flow: OperatorWorkflowFlow,
      input: { message: "review" }, context: context, mandate: mandate)
    Agentkit::TaskEvents.subscribe!(run_id: receipt.run_id, context: context)
    expect { Agentkit::TaskEvents.ingest!(source: "github", resource: "org/repo", thread: "issue:42",
      event_id: "comment:9", payload: { "text" => "x" }, context: context,
      authorize: ->(*) { false }) }.to raise_error(Agentkit::PolicyDenied)
    other = account!(name: "Other")
    other_context = Agentkit::Context.new(account: other, principal: "operator:2")
    expect(Agentkit::TaskEvents.ingest!(source: "github", resource: "org/repo", thread: "issue:42",
      event_id: "comment:9", payload: { "text" => "x" }, context: other_context,
      authorize: ->(*) { true })).to be_nil
    expect { Agentkit::TaskEvents.pending(run_id: receipt.run_id, context: other_context) }
      .to raise_error(ActiveRecord::RecordNotFound)
  end

  it "exchanges a question and reply between authorized runs with durable inboxes" do
    Agentkit::TaskMandate.authorizer = ->(*) { true }
    reviewer = Agentkit::Context.new(account: account, principal: "reviewer:1")
    runs = [context, reviewer].map do |owner|
      mandate = Agentkit::TaskMandate.issue(flow: "OperatorWorkflowFlow", source: "agentkit_peer",
        resource: "contract-review:42", thread: owner.principal, policy_version: "v1", context: owner)
      receipt = Agentkit::Delegations.dispatch!(flow: OperatorWorkflowFlow, input: { message: "review" },
        context: owner, mandate: mandate)
      Agentkit::TaskEvents.subscribe!(run_id: receipt.run_id, context: owner)
      receipt.run_id
    end
    allowed = ->(from, to, _) { [from, to].sort == runs.sort }
    question = { "request_id" => "field:1", "question" => "Which identifier belongs in the contract?" }
    send_question = lambda do |actor, payload = question|
      Agentkit::TaskEvents.send_peer!(from_run_id: runs.first, to_run_id: runs.last,
        message_id: "ask:1", payload: payload, context: actor, authorize: allowed)
    end
    expect { send_question.call(reviewer) }.to raise_error(Agentkit::PolicyDenied)
    expect { send_question.call(Agentkit::Context.new(account: account!(name: "Other"), principal: context.principal)) }
      .to raise_error(ActiveRecord::RecordNotFound)
    receipt = send_question.call(context)
    expect(send_question.call(context)).to eq(receipt)
    expect { send_question.call(context, question.merge("question" => "Different question")) }
      .to raise_error(Agentkit::IdempotencyConflict)
    expect { Agentkit::TaskEvents.pending(run_id: runs.last, context: context) }.to raise_error(Agentkit::PolicyDenied)
    inbox = Agentkit::TaskEvents.pending(run_id: runs.last, context: reviewer)
    expect(inbox.one?).to be(true)
    expect(inbox.first[:payload]).to eq("from_run_id" => runs.first, "body" => question)

    Agentkit::TaskEvents.send_peer!(from_run_id: runs.last, to_run_id: runs.first,
      message_id: "reply:1", payload: { "request_id" => "field:1", "answer" => "account_id" },
      context: reviewer, authorize: allowed)
    Agentkit::TaskEvents.mark_consumed!(run_id: runs.last, event_key: receipt.fetch(:event_key), context: reviewer)
    expect(Agentkit::TaskEvents.pending(run_id: runs.last, context: reviewer)).to be_empty
    reply = Agentkit::TaskEvents.pending(run_id: runs.first, context: context).sole
    expect(reply[:payload]).to eq("from_run_id" => runs.last, "body" => { "request_id" => "field:1", "answer" => "account_id" })
    expect(Agentkit::RunRecord.where(run_id: runs).count).to eq(2)
  end

  it "keeps the attention inbox behind the existing console guard" do
    status, = Rails.application.call(Rack::MockRequest.env_for("/agentkit/attention"))
    expect(status).to eq(404)

    Agentkit.config.console.enabled = true
    Agentkit.config.console.principal_resolver = -> { "operator:1" }
    Agentkit.config.console.guard = ->(_principal) { true }
    status, = Rails.application.call(Rack::MockRequest.env_for("/agentkit/attention"))
    expect(status).to eq(200)
  end

  it "shows versioned decisions and active work for the console account" do
    current = account
    allow_any_instance_of(Agentkit::ApplicationController).to receive(:current_account).and_return(current)
    Agentkit.config.console.enabled = true
    Agentkit.config.console.principal_resolver = -> { "operator:1" }
    Agentkit.config.console.guard = ->(principal) { principal == "operator:1" }
    other = account!(name: "Different account")
    outside = Agentkit::Context.new(account: other, principal: "operator:2")
    flow = Agentkit::RunRecord.create!(flow_name: "My review flow", run_id: SecureRandom.uuid,
                                       tenant_key: account.tenant_key, account_id: account.id, status: "waiting_human")
    Agentkit::RunRecord.create!(flow_name: "Hidden flow", run_id: SecureRandom.uuid,
                                tenant_key: other.tenant_key, account_id: other.id, status: "running")
    suggestion = Agentkit::HITL.suggest!(type: "review", title: "Visible review", payload: { "password" => "secret-data" },
                                         gate_key: "#{flow.run_id}:review", context: context.derive(run_id: flow.run_id))
    Agentkit::HITL.suggest!(type: "review", title: "Hidden review", context: outside)
    memory = Agentkit::MemoryReviews.propose!(content: "Visible fact", context: context)
    Agentkit::MemoryReviews.propose!(content: "Hidden fact", context: outside)

    client = Rack::MockRequest.new(Rails.application)
    attention = client.get("/agentkit/attention")
    expect(attention.status).to eq(200)
    expect(attention.body).to include("Visible review", "Visible fact", "review_version", "review_revision")
    expect(attention.body).not_to include("Hidden review", "Hidden fact", "secret-data")
    work = client.get("/agentkit/attention/work")
    expect(work.status).to eq(200)
    expect(work.body).to include("My review flow", "Esperando una decisión humana", "Visible review")
    expect(work.body).not_to include("Hidden flow")

    row = Agentkit::SuggestionRecord.find(suggestion.id)
    stale = row.lock_version
    row.update!(description: "Revised proposal")
    response = client.post("/agentkit/suggestions/#{row.id}/approve",
                           params: { from: "attention", review_version: stale.to_s })
    expect(response.status).to eq(302)
    expect(row.reload.status).to eq("pending")
    response = client.post("/agentkit/suggestions/#{row.id}/approve",
                           params: { from: "attention", review_version: row.lock_version.to_s })
    expect(response.status).to eq(302)
    expect(row.reload.status).to be_in(%w[approved executed])

    revision = Agentkit::MemoryReviews.revision(memory)
    memory.update!(content: "Revised fact")
    response = client.post("/agentkit/memory_proposals/#{memory.id}/approve",
                           params: { from: "attention", review_revision: revision })
    expect(response.status).to eq(302)
    expect(memory.reload.status).to eq("pending")
  end

  it "ingests only authenticated Slack replies to an existing mandated Flow" do
    Agentkit::TaskMandate.authorizer = ->(*) { true }
    thread = "1701234567.000100"
    mandate = Agentkit::TaskMandate.issue(flow: "OperatorWorkflowFlow", source: "slack", resource: "T123/C456",
                                          thread: thread, policy_version: "v1", context: context)
    receipt = Agentkit::Delegations.dispatch!(flow: OperatorWorkflowFlow, input: { message: "review" },
                                               context: context, mandate: mandate)
    Agentkit::TaskEvents.subscribe!(run_id: receipt.run_id, context: context)
    now = Time.utc(2026, 11, 30, 12)
    adapter = Agentkit::SlackEvents.new(signing_secret: "test", workspace_id: "T123", channel_id: "C456",
                                        clock: -> { now }, authorize: ->(*args) { args[4] == "U789" })
    reply = { "type" => "message", "channel" => "C456", "thread_ts" => thread,
              "ts" => "1701234568.000100", "user" => "U789", "text" => "Latest context" }
    envelope = { "type" => "event_callback", "team_id" => "T123", "event_id" => "Ev1", "event" => reply }
    receive = lambda do |event, at = now|
      raw = JSON.generate(event)
      signature = "v0=#{OpenSSL::HMAC.hexdigest("SHA256", "test", "v0:#{at.to_i}:#{raw}")}"
      adapter.receive(body: raw, timestamp: at.to_i.to_s, signature: signature, context: context)
    end
    expect(receive.call({ "type" => "url_verification", "challenge" => "test" })).to eq(challenge: "test")
    expect { receive.call(envelope, now - 301) }.to raise_error(Agentkit::PolicyDenied)
    expect { adapter.receive(body: "{}", timestamp: now.to_i.to_s, signature: "v0=#{"0" * 64}", context: context) }
      .to raise_error(Agentkit::PolicyDenied)
    expect(receive.call(envelope.merge("event" => reply.merge("channel" => "C999")))).to be_nil
    expect(receive.call(envelope.merge("event" => reply.except("thread_ts")))).to be_nil
    expect { receive.call(envelope.merge("event" => reply.merge("user" => "U000"))) }.to raise_error(Agentkit::PolicyDenied)
    accepted = receive.call(envelope)
    expect(accepted.fetch(:run_id)).to eq(receipt.run_id)
    expect(receive.call(envelope)).to eq(accepted)
    expect(Agentkit::TaskEvents.pending(run_id: receipt.run_id, context: context).map { |r| r[:payload]["text"] })
      .to eq(["Latest context"])
    expect(Agentkit::RunRecord.where(flow_name: "OperatorWorkflowFlow").count).to eq(1)
  end

  it "checks the host action guard and reviewed version before recording a decision" do
    current = account
    allow_any_instance_of(Agentkit::ApplicationController).to receive(:current_account).and_return(current)
    reviewer = Agentkit::Principal.new(id: "operator:1", tenant_key: current.tenant_key, permissions: ["review"])
    Agentkit.config.console.enabled = true
    Agentkit.config.console.principal_resolver = -> { reviewer }
    Agentkit.config.console.guard = ->(_principal) { true }
    attrs = { tenant_key: current.tenant_key, requester_principal_id: "requester:1", required_permission: "review",
              risk: "low", effect: "internal", status: "open", arguments_digest: "digest",
              contract_version: "v1", policy_version: "v1", operation_namespace: "test" }
    visible = Agentkit::ActionProposalRecord.create!(**attrs, public_id: "visible-action", action_type: "Visible action")
    hidden = Agentkit::ActionProposalRecord.create!(**attrs, public_id: "hidden-action", action_type: "Hidden action")
    client = Rack::MockRequest.new(Rails.application)
    decision = { decision: "rejected", review_version: visible.lock_version.to_s }
    expect(client.get("/agentkit/attention").body).not_to include("Visible action")
    expect(client.post("/agentkit/attention/actions/#{visible.public_id}", params: decision).status).to eq(404)
    Agentkit.config.console.action_guard = ->(_principal, proposal, ctx) { ctx.account == current && proposal.id == visible.id }
    expect(client.get("/agentkit/attention").body).to include("Visible action")
    expect(client.get("/agentkit/attention").body).not_to include("Hidden action")
    expect(client.post("/agentkit/attention/actions/#{hidden.public_id}", params: decision).status).to eq(404)
    visible.update!(policy_version: "v2")
    expect(client.post("/agentkit/attention/actions/#{visible.public_id}", params: decision).status).to eq(302)
    expect(visible.reload.status).to eq("open")
    decision[:review_version] = visible.lock_version.to_s
    expect(client.post("/agentkit/attention/actions/#{visible.public_id}", params: decision).status).to eq(302)
    expect(visible.reload.status).to eq("rejected")
    expect(visible.decision.actor_principal_id).to eq("operator:1")
  end

  it "measures durable human decisions by review surface within the current account" do
    current = account
    allow_any_instance_of(Agentkit::ApplicationController).to receive(:current_account).and_return(current)
    Agentkit.config.console.enabled = true
    Agentkit.config.console.principal_resolver = -> { "operator:1" }
    Agentkit.config.console.guard = ->(_principal) { true }
    client = Rack::MockRequest.new(Rails.application)
    direct = Agentkit::HITL.suggest!(type: "review", title: "Direct review", context: context)
    detailed = Agentkit::HITL.suggest!(type: "review", title: "Detailed review", context: context)
    standalone = Agentkit::HITL.suggest!(type: "review", title: "Standalone review", context: context)
    [direct, detailed, standalone].each do |suggestion|
      Agentkit::SuggestionRecord.find(suggestion.id).update!(created_at: 30.seconds.ago)
    end

    attention = Nokogiri::HTML(client.get("/agentkit/attention").body)
    detail_link = attention.at_css("a[href='/agentkit/suggestions/#{detailed.id}?from=attention']")
    detail = Nokogiri::HTML(client.get(detail_link["href"]).body)
    suggestions = Nokogiri::HTML(client.get("/agentkit/suggestions").body)
    [[direct, attention, "attention"], [detailed, detail, "attention_detail"],
     [standalone, suggestions, "suggestions"]].each do |suggestion, page, surface|
      form = page.at_css("form[action='/agentkit/suggestions/#{suggestion.id}/reject']")
      fields = form.css("input[type=hidden][name]").to_h { |field| [field["name"], field["value"]] }
      response = client.post(form["action"], params: fields.merge("code" => "wrong_target"))
      expect(response.status).to eq(302)
      expect(Agentkit::SuggestionRecord.find(suggestion.id).metadata["review_surface"]).to eq(surface)
    end

    automatic = Agentkit::HITL.suggest!(type: "review", title: "Automatic review", context: context)
    Agentkit.with_context(context) do
      Agentkit::HITL.reject(automatic.id, actor: "agent", mode: "auto", code: :wrong_target, review_surface: "attention")
    end
    other_context = Agentkit::Context.new(account: account!(name: "Other account"), principal: "operator:2")
    outside = Agentkit::HITL.suggest!(type: "review", title: "Other review", context: other_context)
    Agentkit.with_context(other_context) do
      Agentkit::HITL.reject(outside.id, actor: "operator:2", code: :wrong_target, review_surface: "attention")
    end
    response = client.get("/agentkit/attention/metrics")
    expect(response.status).to eq(200)
    rows = Nokogiri::HTML(response.body).css("tbody tr").map { |row| row.css("td").map(&:text) }
    expect(rows.map(&:first)).to eq(%w[1 1 1])
    expect(rows.flat_map { |row| row.drop(1) }).to all(match(/\A\d+s\z/))
  end
end
