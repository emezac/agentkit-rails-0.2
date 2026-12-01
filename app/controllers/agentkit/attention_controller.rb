# frozen_string_literal: true

module Agentkit
  class AttentionController < ApplicationController
    def index
      suggestions = Agentkit::SuggestionRecord.where(scope_filters)
      @suggestions = suggestions.pending.order(created_at: :desc, id: :desc).limit(20)
      @recent_decisions = suggestions.resolved.order(updated_at: :desc, id: :desc).limit(5)
      @action_proposals = action_rows.where(status: %w[open approved executing executed execution_failed execution_unknown])
                                     .order(updated_at: :desc, id: :desc).limit(20).select { |proposal| action_visible?(proposal) }
      @runs = Agentkit::RunRecord.where(scope_filters, status: %w[failed waiting_human timed_out])
                                .order(updated_at: :desc).limit(20)
      @routine_occurrences = Agentkit::RoutineOccurrenceRecord
                             .includes(:routine).where(scope_filters)
                             .where("status = 'failed' OR (status = 'dispatching' AND updated_at < ?)", 5.minutes.ago)
                             .order(updated_at: :desc).limit(20)
      @memory_proposals = Agentkit::MemoryProposalRecord.where(scope_filters, status: "pending")
                                                        .order(created_at: :desc).limit(20)
      @escalations = if operator_scope.tenant_key
                       key = Agentkit::Knowledge::Boundary.scope(agentkit_context)
                       Agentkit::OperationsEscalationRecord.where(scope_key: key, status: %w[open exhausted])
                                                           .order(updated_at: :desc).limit(20)
                     else
                       Agentkit::OperationsEscalationRecord.none
                     end
      render template: "agentkit/attention_index"
    end

    def work
      @flows = Agentkit::RunRecord.active.where(scope_filters).order(updated_at: :desc, id: :desc).limit(50)
      @gates = Agentkit::SuggestionRecord.pending.where(scope_filters, run_id: @flows.map(&:run_id))
                                        .where.not(gate_key: nil).order(:id).group_by(&:run_id)
      @routines = Agentkit::RoutineRecord.where(scope_filters, status: "active")
                                        .where.not(next_run_at: nil).order(:next_run_at, :id).limit(20)
      @supervised = supervised_work
      render template: "agentkit/attention_work"
    end

    def metrics
      surface = Arel.sql("agentkit_suggestions.metadata->>'review_surface'")
      decisions = Agentkit::DecisionRecord.human.since(7.days.ago).joins(:suggestion)
                                           .where(agentkit_suggestions: scope_filters)
                                           .where(decision: %w[accepted edited rejected])
                                           .where(surface.in(%w[attention attention_detail suggestions]))
                                           .where.not(time_to_decision_s: nil)
                                           .order(created_at: :desc, id: :desc).limit(1_000)
                                           .pluck(surface, :time_to_decision_s)
      @review_metrics = decisions.group_by(&:first)
                                 .transform_values { |rows| Agentkit::Telemetry::Stats.from(rows.map(&:last)) }
      render template: "agentkit/attention_metrics"
    end

    def decide_action
      proposal = action_rows.find_by(public_id: params[:id])
      return head(:not_found) unless proposal && action_visible?(proposal)
      if proposal.expires_at && proposal.expires_at <= Time.current
        return redirect_to attention_path, alert: "La propuesta venció. Revísala antes de decidir."
      end

      Agentkit::Actions.decide!(proposal.public_id, decision: params.require(:decision), actor: action_principal,
                               scope: { tenant_key: proposal.tenant_key },
                               expected_version: params.require(:review_version))
      redirect_to attention_path, notice: "Decisión registrada"
    rescue Agentkit::ActionTransitionConflict
      redirect_to attention_path, alert: "La propuesta cambió. Revísala antes de decidir."
    rescue Agentkit::PolicyDenied, Agentkit::SeparationOfDutiesViolation
      head :forbidden
    end

    private

    def operator_scope = @operator_scope ||= Agentkit::Scope.resolve(context: agentkit_context)

    def scope_filters
      { tenant_key: operator_scope.tenant_key || "__global__", account_id: operator_scope.account_id }
    end

    def supervised_work
      resolver = Agentkit.config.console.unattended_run_resolver
      return unless resolver.respond_to?(:call)

      resolver.call(agentkit_context)&.active(context: agentkit_context, limit: 50)
    rescue Agentkit::Knowledge::AccessDenied
      nil
    end

    def action_rows
      return Agentkit::ActionProposalRecord.none unless Agentkit.config.console.action_guard.respond_to?(:call) &&
        Agentkit.config.actions.store == :active_record && Agentkit::ActionProposalRecord.table_exists?

      Agentkit::ActionProposalRecord.where(tenant_key: scope_filters.fetch(:tenant_key))
    end

    def action_principal
      @action_principal ||= Agentkit::Principal.coerce(@agentkit_principal, tenant_key: scope_filters.fetch(:tenant_key))
    end

    def action_visible?(proposal)
      action_principal.tenant_key.to_s == proposal.tenant_key && action_principal.allowed?(proposal.required_permission) &&
        Agentkit.config.console.action_guard.call(action_principal, proposal, agentkit_context) == true
    end
  end
end
