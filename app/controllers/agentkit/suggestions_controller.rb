# frozen_string_literal: true

module Agentkit
  # The HITL inbox. Two things v0.1's version could not do:
  #   * approving actually runs the registered handler and resumes a suspended
  #     flow, instead of only flipping a status column;
  #   * rejecting requires a code from the closed taxonomy, which is what turns
  #     a rejection into an improvement signal instead of a dead string.
  class SuggestionsController < ApplicationController
    ATTENTION_SURFACES = %w[attention attention_detail].freeze

    def index
      @scope       = { tenant_key: agentkit_context.tenant_key }.compact
      @suggestions = Agentkit::HITL.pending(@scope)
      @ledger      = Agentkit::HITL.ledger.summary(since: Time.now - window, scope: suggestion_scope)
      @codes       = Agentkit.config.hitl.rejection_codes
    end

    def show
      @suggestion = Agentkit::HITL.fetch!(params[:id].to_i, scope: @scope || suggestion_scope)
      @provenance = provenance_for(@suggestion)
      @from_attention = params[:from] == "attention"
    end

    def approve
      final = params[:payload].to_unsafe_h if !attention_review? && params[:payload].present?
      @suggestion = Agentkit::HITL.approve(params[:id].to_i, actor: actor, final_payload: final,
                                           scope: suggestion_scope, expected_version: review_version,
                                           review_surface: review_surface)
      respond_with_suggestion("Aprobada")
    rescue Agentkit::DecisionConflict
      redirect_to review_return_path, alert: "La sugerencia cambió. Revísala antes de decidir."
    end

    def reject
      @suggestion = Agentkit::HITL.reject(params[:id].to_i, actor: actor,
                                          code: params.require(:code),
                                          note: params[:note], scope: suggestion_scope, expected_version: review_version,
                                          review_surface: review_surface)
      respond_with_suggestion("Rechazada")
    rescue Agentkit::UnknownRejectionCode => e
      redirect_to review_return_path, alert: e.message
    rescue Agentkit::DecisionConflict
      redirect_to review_return_path, alert: "La sugerencia cambió. Revísala antes de decidir."
    end

    def snooze
      @suggestion = Agentkit::HITL.snooze(params[:id].to_i, actor: actor,
                                           scope: suggestion_scope, expected_version: review_version)
      respond_with_suggestion("Pospuesta")
    rescue Agentkit::DecisionConflict
      redirect_to review_return_path, alert: "La sugerencia cambió. Vuelve a abrirla."
    end

    private

    def suggestion_scope = Agentkit::Scope.resolve(context: agentkit_context)
    def attention_review? = ATTENTION_SURFACES.include?(params[:from])
    def review_return_path = attention_review? ? attention_path : suggestions_path
    def review_version = (params.require(:review_version) if attention_review?)
    def review_surface = attention_review? ? params[:from] : "suggestions"

    def respond_with_suggestion(message)
      return redirect_to attention_path, notice: message if attention_review?

      respond_to do |format|
        if Mime::Type.lookup_by_extension(:turbo_stream)
          format.turbo_stream do
            render turbo_stream: [
              turbo_stream.remove("suggestion_#{@suggestion.id}"),
              turbo_stream.replace("agentkit-flash", partial: "agentkit/shared/flash",
                                                     locals: { message: message })
            ]
          end
        end
        format.html { redirect_to suggestions_path, notice: message }
      end
    end

    # Where did this proposal come from? Joins the audit trail and, for an
    # imagined scenario, the XAI trace of the three phases that produced it.
    def provenance_for(suggestion)
      memory_id = suggestion.payload["memory_id"]
      memory    = memory_id && Agentkit::Memory.find(memory_id)
      {
        audit: suggestion.run_id.present? ? Agentkit::Audit.entries(run_id: suggestion.run_id, scope: suggestion_scope).last(20) : [],
        memory: memory && Agentkit::Audit.provenance(memory)
      }
    end
  end
end
