# frozen_string_literal: true

# Run with: bundle exec ruby -Ilib examples/guarded_evidence_read.rb
# A deterministic demonstration of one guarded dependency inside an AgentLoop
# batch. Leave parallel_safe unset: validation must execute before the read.
require "agentkit"
require "json"

module GuardedEvidenceRead
  REQUEST = { record_id: "return-17", version: 3 }.freeze
  SCHEMA = { type: "object", properties: {
    record_id: { type: "string" }, version: { type: "integer" }
  }, required: %w[record_id version], additionalProperties: false }.freeze

  def self.proposal(name)
    { id: "call-#{name}", name: name, arguments: REQUEST }
  end

  def self.run(current_version:, revoke:, batch:)
    checked = nil
    reads = []
    permission = true
    record = { id: "return-17", version: current_version, evidence: "receipt-743" }
    check = Agentkit::ToolContract.new(name: :check_version, input_schema: SCHEMA,
      callable: lambda do |record_id:, version:|
        matches = record_id == record[:id] && version == record[:version]
        checked = matches ? [record_id, version] : nil
        permission = false if revoke
        { matches: matches }
      end)
    read = Agentkit::ToolContract.new(name: :read_evidence, input_schema: SCHEMA,
      preconditions: lambda { |input|
        checked == [input.fetch(:record_id), input.fetch(:version)] &&
          checked == [record[:id], record[:version]]
      },
      callable: lambda do |record_id:, version:|
        reads << [record_id, version]
        record.fetch(:evidence)
      end)
    # Script the two model strategies. The tool results, authorization checks,
    # verifier, and measured number of model turns run through the real loop.
    fake = Agentkit::LLM::Adapters::Fake
    fake.reset!
    calls = [proposal("check_version")]
    calls << proposal("read_evidence") if batch
    fake.respond_with_turns({ tool_calls: calls })
    matches = current_version == REQUEST[:version]
    if !batch && matches
      fake.respond_with_turns({ tool_calls: [proposal("read_evidence")] })
    end
    expected = if !matches
                 "review_version"
               elsif revoke
                 "review_access"
               else
                 record.fetch(:evidence)
               end
    fake.respond_with_turns({ content: expected })
    should_read = matches && !revoke
    context = Agentkit::Context.new(tenant_key: "demo", principal: "reviewer")
    outcome = Agentkit::Agent.new(context: context).run_loop("Read evidence for return-17 version 3.",
      system: "Check the version before reading evidence.", model: :guarded_read_demo,
      tools: [check, read], eager_tools: %i[check_version read_evidence],
      authorize: ->(tool, _) { tool.name != :read_evidence || permission },
      verifier: ->(report, _) { report.fetch("answer") == expected &&
        reads == (should_read ? [[record[:id], current_version]] : []) })
    raise "Unexpected outcome: #{outcome.stop_reason}" unless outcome.answered?

    messages = fake.turn_calls.last.messages.select { |m| m["role"] == "tool" }
    errors = messages.filter_map { |m| JSON.parse(m.fetch("content")).dig("error", "code") }
    expected_errors = if revoke && matches
                        ["Agentkit::ToolExecutionDenied"]
                      elsif batch && !matches
                        ["Agentkit::ToolPreconditionFailed"]
                      else
                        []
                      end
    raise "Unexpected tool errors: #{errors.inspect}" unless errors == expected_errors
    { answer: outcome.content, calls: outcome.usage.calls, reads: reads.size, errors: errors }
  end
end

if $PROGRAM_NAME == __FILE__
  Agentkit::LLM.adapter = Agentkit::LLM::Adapters::Fake.new
  Agentkit::ModelRouter.register(:guarded_read_demo, model: "fixture", price_in: 0, price_out: 0)
  [["match", 3, false], ["version_changed", 4, false], ["access_revoked", 3, true]].each do |name, version, revoke|
    runs = [false, true].map { |batch| GuardedEvidenceRead.run(current_version: version, revoke: revoke, batch: batch) }
    puts JSON.generate(scenario: name, sequential: runs.first, guarded_batch: runs.last,
      omitted_calls: runs.first[:calls] - runs.last[:calls])
  end
end
