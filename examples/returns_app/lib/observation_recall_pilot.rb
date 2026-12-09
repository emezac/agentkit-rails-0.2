# frozen_string_literal: true
require_relative "refund_observation"
require "net/http"

module ReturnsReference
  module ObservationRecallPilot
    MODEL = "context-pilot"
    CASES = [
      ["short", 1, 6173, false],
      ["compact", 5, 7291, false],
      ["handoff", 1, 3482, true],
      ["compact_handoff", 5, 9827, true]
    ].freeze

    # A constrained completion keeps page order and handoff identical across
    # arms. Every turn is an actual model call, including the optional lookup.
    class Adapter
      attr_reader :lookups

      def initialize(pages:, handoff:, reference:)
        @pages, @handoff, @reference = pages, handoff, reference
        @lookups = 0
      end

      def turn(messages:, tools:, model:, max_tokens:, **)
        names = tools.map { |tool| tool.fetch("name") }
        if names.include?("next_page") && @pages.positive?
          forced = "next_page"
          @pages -= 1
        elsif names.include?("review") && @handoff
          forced = "review"
          @handoff = false
        end
        lookup = names.include?("read_observation") && @lookups.zero?
        options = forced ? [forced] : (lookup ? ["answer", "read_observation"] : ["answer"])
        instruction = "Available actions: #{options.join(', ')}. When answering, give the original refund " \
          "amount in integer cents, or unknown if unavailable. Use read_observation if the amount is missing and lookup is available."
        wire = messages.map do |msg|
          text = msg.fetch("content").to_s
          text = JSON.generate(msg["tool_calls"]) if Array(msg["tool_calls"]).any?
          {role: msg["role"] == "tool" ? "user" : msg["role"], content: text}
        end
        wire << {role: "user", content: instruction}
        properties = {"action" => {type: "string", enum: options}}
        properties["amount"] = {type: "string"} unless forced
        schema = {type: "object", properties: properties, required: properties.keys, additionalProperties: false}
        body = {model: model, messages: wire, temperature: 0, seed: 42, max_tokens: max_tokens,
          response_format: {type: "json_schema", json_schema: {name: "decision", schema: schema}}}
        uri = URI("http://127.0.0.1:18742/v1/chat/completions")
        response = Net::HTTP.post(uri, JSON.generate(body), "Content-Type" => "application/json")
        response.value
        data = JSON.parse(response.body)
        choice = data.fetch("choices").first
        calls = []
        content = ""
        reason = "max_tokens"
        if choice.fetch("finish_reason") == "stop"
          decision = JSON.parse(choice.fetch("message").fetch("content"))
          action = decision.fetch("action")
          if action == "answer"
            content = decision.fetch("amount")
            reason = "answered"
          else
            args = case action
                   when "review" then {prompt: "Recover the original refund amount. Reference #{@reference}."}
                   when "read_observation" then {reference: @reference}
                   when "next_page" then {}
                   else raise "Unexpected action"
                   end
            @lookups += 1 if action == "read_observation"
            calls << {id: SecureRandom.uuid, name: action, arguments: args}
            reason = "tool_calls"
          end
        end
        usage = data.fetch("usage")
        Agentkit::LLM::Adapters::RawTurn.new(model: model, stop_reason: reason,
          message: {role: "assistant", content: content, tool_calls: calls},
          input_tokens: usage.fetch("prompt_tokens"), output_tokens: usage.fetch("completion_tokens"))
      end
    end

    def self.trial(record, pages, handoff, recall)
      settings = Agentkit.config.with
      settings.agent_loop.max_context_bytes = 7_000
      settings.agent_loop.max_verifier_rejections = 1
      settings.agent_loop.max_output_tokens = 100
      budget = Agentkit::ExecutionBudget.new(max_turns: 12, max_tokens: 24_000, max_cost_usd: nil)
      ctx = Agentkit::Context.new(tenant_key: record.tenant_key, account: record.account_id,
        principal: record.requested_by, config: settings, budget: budget)
      observation = RefundObservation.new(request_id: record.id, context: ctx,
        authorize: ->(row, actor) { row.requested_by == actor.principal })
      lookup = observation.tool
      page = 0
      reader = Agentkit::ToolContract.new(name: :next_page, params: {}, callable: lambda {
        page += 1
        raise "no more pages" if page > pages
        value = {page: page, notes: ("Routine inspection complete. " * 62)}
        value[:receipt] = observation.read(reference: observation.reference,
          context: Agentkit::Context.resolve) if page == 1
        value
      })
      tools = [reader]
      if handoff
        child_tools = recall ? [lookup] : []
        reviewer = Class.new(Agentkit::Agent) do
          define_method(:run_loop) do |prompt, **opts|
            super(prompt, **opts, tools: child_tools, eager_tools: child_tools.map(&:name))
          end
        end
        tools << Agentkit::AgentTool.new(name: :review, agent: reviewer,
          description: "Ask a reviewer for the original amount.", system: "Review the refund receipt.",
          model: :recall_local)
      elsif recall
        tools << lookup
      end
      adapter = Adapter.new(pages: pages, handoff: handoff, reference: observation.reference)
      Agentkit::LLM.adapter = adapter
      verifier = ->(report, _) { page == pages && report.fetch("answer").strip == record.amount_cents.to_s }
      outcome = Agentkit::Agent.new(context: ctx).run_loop("Recover the original refund amount. Reference #{observation.reference}.",
        system: "Use evidence from the return record.", tools: tools, eager_tools: tools.map(&:name),
        model: :recall_local, verifier: verifier)
      raise "Inference failed: #{outcome.error_code}" if outcome.stop_reason == "error"
      {verified: outcome.answered?, stop: outcome.stop_reason, pages: page, lookups: adapter.lookups,
       calls: outcome.usage.calls, tokens: outcome.usage.total_tokens,
       compactions: outcome.execution_metrics.fetch("compactions"),
       subagents: outcome.execution_metrics.fetch("subagent_calls")}
    end

    def self.run
      previous = Agentkit::LLM.adapter
      Agentkit::ModelRouter.register(:recall_local, model: MODEL)
      tenant = "recall-demo-#{SecureRandom.uuid}"
      Request.transaction do
        CASES.each_with_index do |(name, pages, amount, handoff), i|
          record = Request.create!(tenant_key: tenant, account_id: 1, requested_by: "demo-reader", amount_cents: amount)
          arms = i.even? ? [false, true] : [true, false]
          arms.each do |recall|
            row = trial(record, pages, handoff, recall)
            puts JSON.generate(row.merge(scenario: name, arm: recall ? "reference" : "baseline"))
          end
        end
        raise ActiveRecord::Rollback
      end
    ensure
      Agentkit::LLM.adapter = previous
    end
  end
end
