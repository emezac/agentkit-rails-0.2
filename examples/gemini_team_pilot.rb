# frozen_string_literal: true

require_relative "research_workflow_live"

module GeminiTeamPilot
  R = ResearchWorkflowExample
  K = Agentkit::Knowledge
  ARMS = %w[baseline candidate].freeze
  LIMITS = { max_turns: 5, max_tokens: 24_000, max_cost_usd: 0.20 }.freeze
  OUTPUT_TOKENS = 2_048
  NEON = "gemini-4-neon"
  HYDROGEN = "gemini-4-hydrogen"
  class MissingKey < ArgumentError; end

  class Planner
    def initialize(context:)
      @context = context
    end

    def call(test_case)
      questions = test_case.fetch("questions")
      ids = questions.map { |question| question.fetch("id") }
      group_count = [2, ids.size].min
      messages = [
        { "role" => "system", "content" => "Partition the question IDs into #{group_count} nonempty worker groups. " \
          "Each question ID must appear exactly once. Return only JSON with a branches array of arrays of IDs." },
        { "role" => "user", "content" => JSON.generate(questions: questions) }
      ]
      turn = Agentkit.with_context(@context) do
        Agentkit::LLM.turn(messages: messages, tools: [], model: :pilot_neon, max_tokens: OUTPUT_TOKENS,
          agent: "GeminiTeamPlanner")
      end
      return { "issues" => ["planner_#{turn.stop_reason}"], "branches" => [] } unless turn.stop_reason == "answered"

      data = JSON.parse(turn.message.fetch("content"))
      groups = data["branches"] if data.is_a?(Hash)
      unless groups.is_a?(Array) && groups.size == group_count &&
             groups.all? { |group| group.is_a?(Array) && group.any? && group.all?(String) } &&
             groups.flatten.sort == ids.sort
        return { "issues" => ["invalid_plan"], "branches" => [] }
      end

      branches = groups.map do |group|
        test_case.merge("questions" => questions.select { |question| group.include?(question.fetch("id")) })
      end
      { "issues" => [], "branches" => branches }
    rescue JSON::ParserError
      { "issues" => ["invalid_plan_json"], "branches" => [] }
    end
  end

  class Branch
    def initialize(context:)
      @context = context
    end

    def call(contract)
      first = GeminiTeamPilot.extract(contract, context: @context, model: :pilot_hydrogen)
      return first.merge("escalations" => []) if first.fetch("issues").empty?

      issues = first.fetch("issues")
      second = GeminiTeamPilot.extract(contract, context: @context, model: :pilot_neon, feedback: issues)
      second.merge("escalations" => [{ "questions" => contract.fetch("questions").map { |q| q.fetch("id") },
                                     "reasons" => issues, "verified_after_escalation" => second.fetch("issues").empty? }])
    end
  end

  class Coordinated < Agentkit::Flow
    input :test_case
    step(:plan) { |ctx| Planner.new(context: ctx.context).call(ctx.input.fetch(:test_case)) }
    map :extract, over: ->(ctx) { ctx[:plan].value.fetch("branches") }, agent: Branch
    join :extract, on: :all_complete
    step(:gather) do |ctx|
      outputs = ctx[:extract].values
      { "claims" => outputs.flat_map { |row| row.fetch("claims") },
        "issues" => (ctx[:plan].value.fetch("issues") + outputs.flat_map { |row| row.fetch("issues") }).uniq,
        "escalations" => outputs.flat_map { |row| row.fetch("escalations") } }
    end
  end

  def self.extract(contract, context:, model:, feedback: [])
    work = LiveResearchComparison::Track.new(context: context, model: model, max_tokens: OUTPUT_TOKENS,
      temperature: nil).call(contract, feedback: feedback)
    claims = work.fetch("claims")
    allowed_questions = contract.fetch("questions").map { |q| q.fetch("id") }
    issues = work.fetch("protocol_errors")
    issues = issues + ["unassigned_question"] unless claims.all? { |claim| allowed_questions.include?(claim.fetch("question_id")) }
    { "claims" => claims, "issues" => (issues + verify(contract, claims, context)).uniq }
  rescue Agentkit::AgentLoopProtocolError, Agentkit::AgentLoopLimitExceeded
    { "claims" => [], "issues" => ["invalid_model_response"] }
  rescue RubyLLM::ServerError, RubyLLM::ServiceUnavailableError, RubyLLM::OverloadedError, Faraday::ConnectionFailed,
         Faraday::TimeoutError
    { "claims" => [], "issues" => ["provider_unavailable"] }
  end

  def self.verify(contract, claims, context)
    R::ReportVerifier.new.verify(report: R.assemble(contract, claims), case_contract: contract,
      context: context.derive(principal: "verifier")).fetch("issues")
  end

  def self.measure(arm, test_case)
    budget = Agentkit::ExecutionBudget.new(**LIMITS)
    context = Agentkit::Context.new(tenant_key: "demo", principal: "researcher", budget: budget)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    output = if arm == "baseline"
               extract(test_case, context: context, model: :pilot_neon).merge("escalations" => [])
             else
               result = Coordinated.call(test_case: test_case, context: context)
               result.ok? ? result.value : { "claims" => [], "issues" => ["flow_failed"], "escalations" => [] }
             end
    issues = (output.fetch("issues") + verify(test_case, output.fetch("claims"), context)).uniq
    {
      "case_id" => test_case.fetch("id"), "arm" => arm, "verified" => issues.empty?, "issues" => issues,
      "escalations" => output.fetch("escalations"), "report_digest" => K.digest(R.assemble(test_case, output.fetch("claims"))),
      "latency_ms" => ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1_000).round,
      "cost_microusd" => (budget.usage.cost_usd * 1_000_000).ceil, "tokens" => budget.usage.total_tokens,
      "provider_attempts" => budget.snapshot.fetch(:admitted_calls),
      "unmeasured_attempts" => budget.snapshot.fetch(:unmeasured_calls)
    }
  end

  def self.compare(repetitions: 1)
    raise ArgumentError, "repetitions must be 1..3" unless repetitions.is_a?(Integer) && repetitions.between?(1, 3)

    researcher = Agentkit::Context.new(tenant_key: "demo", principal: "researcher")
    cases = R::CASES.flat_map do |fixture|
      repetitions.times.map do |index|
        R.bind_sources(fixture.merge("id" => "#{fixture.fetch('id')}-r#{index + 1}"), context: researcher)
      end
    end
    runs = cases.each_with_index.flat_map do |test_case, index|
      arms = index.even? ? ARMS : ARMS.reverse
      arms.map { |arm| measure(arm, test_case) }
    end
    input_digests = cases.to_h { |test_case| [test_case.fetch("id"), K.digest(test_case)] }
    fixtures = cases.map do |test_case|
      test_case.slice("id", "phase").merge("input_digest" => input_digests.fetch(test_case.fetch("id")),
        "category" => "literal_policy_research")
    end
    observations = runs.map do |run|
      run.slice("case_id", "arm", "verified", "latency_ms", "cost_microusd", "tokens").merge(
        "input_digest" => input_digests.fetch(run.fetch("case_id")), "evidence_digest" => K.digest(run),
        "human_seconds" => 0, "safety_failures" => [])
    end
    evaluation = Agentkit::Harness::BusinessValueEvaluation.new(id: "gemini-team-pilot", version: "1",
      cases: fixtures, observations: observations)
    { models: { baseline: NEON, planner: NEON, worker: HYDROGEN }, repetitions: repetitions, limits: LIMITS,
      runs: runs, evaluation: evaluation.to_h }
  end

  def self.run(repetitions: 1)
    key = ENV["GOOGLE_API_KEY"] || ENV["GEMINI_API_KEY"]
    raise MissingKey, "Set GOOGLE_API_KEY or GEMINI_API_KEY to run the live pilot" if key.to_s.strip.empty?

    Agentkit::Flow.test_mode!
    Agentkit.config.flow.sync_threads = true
    Agentkit.config.llm.adapter = :ruby_llm
    Agentkit.config.llm.google_api_key = key
    Agentkit::LLM.reset!
    # Standard paid-tier USD per million tokens. Charge all input at the full rate for comparison.
    Agentkit::ModelRouter.register(:pilot_neon, model: NEON, thinking: { effort: "low" },
      price_in: 3.0, price_out: 15.0, timeout: 25)
    Agentkit::ModelRouter.register(:pilot_hydrogen, model: HYDROGEN, thinking: { effort: "low" },
      price_in: 1.5, price_out: 7.5, timeout: 25)
    compare(repetitions: repetitions)
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    puts JSON.pretty_generate(GeminiTeamPilot.run(repetitions: Integer(ENV.fetch("GEMINI_PILOT_REPETITIONS", "1"))))
  rescue GeminiTeamPilot::MissingKey => error
    warn error.message
    exit 1
  rescue StandardError => error
    warn "gemini_team_pilot_error=#{error.class}"
    exit 1
  end
end
