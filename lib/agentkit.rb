# frozen_string_literal: true

require "securerandom"
require "digest"
require "json"

require_relative "agentkit/version"
require_relative "agentkit/errors"
require_relative "agentkit/settings"
require_relative "agentkit/configuration"
require_relative "agentkit/context"
require_relative "agentkit/task_mandate"
require_relative "agentkit/slack_events"
require_relative "agentkit/scope"
require_relative "agentkit/result"
require_relative "agentkit/schema"
require_relative "agentkit/principal"
require_relative "agentkit/recovery_policy"
require_relative "agentkit/tool_contract"
require_relative "agentkit/knowledge"
require_relative "agentkit/operations"

require_relative "agentkit/telemetry"
require_relative "agentkit/audit"
require_relative "agentkit/llm"
require_relative "agentkit/prompt"
require_relative "agentkit/model_router"
require_relative "agentkit/skill"

require_relative "agentkit/memory"
require_relative "agentkit/memory/continuity"
require_relative "agentkit/memory/knowledge_gaps"
require_relative "agentkit/memory/consolidation"
require_relative "agentkit/memory/evidence_lifecycle"
require_relative "agentkit/memory/evaluation"
require_relative "agentkit/harness"
require_relative "agentkit/harness/development_lifecycle"
require_relative "agentkit/harness/context_map"
require_relative "agentkit/harness/research_evidence"
require_relative "agentkit/harness/verifier"
require_relative "agentkit/harness/metrics"
require_relative "agentkit/harness/manifest"
require_relative "agentkit/harness/lifecycle_orchestration"
require_relative "agentkit/harness/lifecycle_adapters"
require_relative "agentkit/harness/experiment"
require_relative "agentkit/harness/experience_library"
require_relative "agentkit/hitl"
require_relative "agentkit/flow"
require_relative "agentkit/agent"
require_relative "agentkit/cognition"
require_relative "agentkit/capability"
require_relative "agentkit/capability_v2"
require_relative "agentkit/policy"
require_relative "agentkit/actions"
require_relative "agentkit/receipt"
require_relative "agentkit/evidence_assessment"
require_relative "agentkit/watchtower"
require_relative "agentkit/setup"
require_relative "agentkit/proposals"
require_relative "agentkit/a2a"
require_relative "agentkit/a2a/v1"
require_relative "agentkit/factory"
require_relative "agentkit/exploration"
require_relative "agentkit/exploration/quota"
require_relative "agentkit/exploration/governance"
require_relative "agentkit/exploration/operations"
require_relative "agentkit/harness/architecture_evaluation"
require_relative "agentkit/harness/ablation_evaluation"
require_relative "agentkit/harness/compositional_generalization_evaluation"
require_relative "agentkit/harness/architecture_reports"
require_relative "agentkit/harness/delegation_diagnostics"
require_relative "agentkit/harness/organization"
require_relative "agentkit/harness/team_blueprint"
require_relative "agentkit/harness/organization_study"
require_relative "agentkit/harness/organization_pilot"
require_relative "agentkit/harness/organization_governance"
require_relative "agentkit/harness/governed_study"
require_relative "agentkit/harness/unattended_run"
require_relative "agentkit/execution_budget"
require_relative "agentkit/shared_budget"
require_relative "agentkit/harness/operational_projection"
require_relative "agentkit/harness/business_value_evaluation"
require_relative "agentkit/harness/readiness_report"
require_relative "agentkit/skill_catalog"
require_relative "agentkit/tool_catalog"
require_relative "agentkit/llm/turn"
require_relative "agentkit/agent_loop"
require_relative "agentkit/agent_tool"
require_relative "agentkit/memory/layers"
require_relative "agentkit/memory/cold_start"
require_relative "agentkit/memory/custom_prompts"
require_relative "agentkit/skill_export"
require_relative "agentkit/team_memory"

# AgentKit Rails v2 — agent kernel for domain applications.
#
# The core (everything under lib/) is plain Ruby with no Rails dependency, so it
# can be unit-tested without a database and reused outside Rails. The Rails
# engine (app/, db/) plugs ActiveRecord-backed stores into the same ports.
#
#   Agentkit.configure do |config|
#     config.domain_name  = "Astra"
#     config.memory.level = :hybrid
#     config.memory.embedding.policy = :on_promotion
#   end
module Agentkit
  class << self
    def config
      @config ||= Configuration.new
    end

    def configure
      yield(config) if block_given?
      validate!
      config
    end

    # Replace the whole configuration (tests, multi-app hosts).
    attr_writer :config

    def reset!
      @config = Configuration.new
      Telemetry.reset!
      Audit.reset!
      Prompt.reset!
      SkillRegistry.reset!
      Capability.reset!
      Actions.reset!
      Watchtower.reset!
      MCP.reset! if defined?(MCP) && MCP.respond_to?(:reset!)
      Memory.reset!
      Memory::CustomPrompts.reset! if defined?(Memory::CustomPrompts)
      HITL.reset!
      A2A::V1.reset! if defined?(A2A::V1)
      Flow::Registry.reset!
      TaskMandate.authorizer = nil
      TeamMemory.reset! if defined?(TeamMemory)
      Exploration.reset! if defined?(Exploration)
      self
    end

    def validate!
      problems = config.validate
      raise ConfigurationError, "Invalid AgentKit configuration:\n  - #{problems.join("\n  - ")}" if problems.any?

      true
    end

    # ─── Context ─────────────────────────────────────────────────────────────

    def context = Context.resolve

    def with_context(ctx_or_attrs, &block)
      ctx = ctx_or_attrs.is_a?(Context) ? ctx_or_attrs : Context.new(**ctx_or_attrs)
      Context.with(ctx, &block)
    end

    # ─── Telemetry shortcuts ─────────────────────────────────────────────────

    # Domain probe. Everything the kernel does is already instrumented; this is
    # for business measures the kernel cannot know about.
    #
    #   Agentkit.probe(:lead_qualified, value: 1, dims: { source: "outreach" })
    def probe(name, value: 1, dims: {}, **measures)
      Telemetry.emit(name, dims: dims, measures: measures.merge(value: value))
    end

    # Late-arriving business outcome attached to a decision/proposal. Without
    # this the factory can only optimise proxies, never real value.
    def outcome(name, for:, value: nil, within: nil, **dims)
      subject    = binding.local_variable_get(:for)
      subject_id = subject.respond_to?(:id) ? subject.id : nil
      resolved_value = value.respond_to?(:call) ? value.call : value
      if subject_id && (subject.is_a?(HITL::Suggestion) ||
                        (defined?(Agentkit::SuggestionRecord) && subject.is_a?(Agentkit::SuggestionRecord)))
        HITL.ledger.record_outcome(subject_id, name: name, value: resolved_value)
      end
      Telemetry.emit(
        "outcome.#{name}",
        dims: dims.merge(subject_type: subject.class.name, subject_id: subject_id),
        measures: { value: resolved_value, within: within }
      )
    end

    def logger
      @logger ||= defined?(::Rails) && ::Rails.respond_to?(:logger) ? ::Rails.logger : default_logger
    end

    attr_writer :logger

    private

    def default_logger
      require "logger"
      ::Logger.new($stdout, level: ::Logger::WARN)
    end
  end
end

# Checking for ::Rails, not ::Rails::Engine. `Rails::Engine` is only defined
# once rails/engine has been required, which depends on the host's boot order —
# an app that requires agentkit before it would silently get no engine at all.
require_relative "agentkit/engine" if defined?(::Rails)
