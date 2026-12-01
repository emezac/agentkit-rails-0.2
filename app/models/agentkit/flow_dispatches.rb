# frozen_string_literal: true

module Agentkit
  # Retries publication of the initial advance job. The queue may accept a job
  # before the publisher can acknowledge it, so workers must tolerate duplicates.
  module FlowDispatches
    CLAIM_SECONDS = 60
    module_function

    def deliver_due!(limit: 100)
      raise ArgumentError, "limit must be 1..1000" unless limit.is_a?(Integer) && limit.between?(1, 1_000)

      FlowDispatchRecord.due(Time.current).order(:available_at, :id).limit(limit).pluck(:id).count { |id| deliver(id) }
    end

    def deliver(id)
      return false if FlowDispatchRecord.connection.transaction_open? || !Flow.dispatcher.async?

      now = Time.current
      token = SecureRandom.uuid
      claim = FlowDispatchRecord.due(now).where(id: id)
      updated = claim.update_all(["claim_token = ?, available_at = ?, attempt_count = attempt_count + 1, updated_at = ?",
                                  token, now + CLAIM_SECONDS, now])
      return false if updated.zero?

      owned = FlowDispatchRecord.where(id: id, claim_token: token)
      intent = owned.includes(:run).first
      return false unless intent

      run = intent.run
      unless Flow::Run::FINISHED_STATUSES.include?(run.status)
        begin
          publication = Flow.dispatcher.advance(run.run_id, { tenant_key: run.tenant_key, account_id: run.account_id })
          if publication == false || (publication.respond_to?(:successfully_enqueued?) && !publication.successfully_enqueued?)
            raise FlowError, "flow advance was not accepted by the queue"
          end
        rescue StandardError => error
          delay = 2**[intent.attempt_count, 8].min
          owned.update_all(claim_token: nil, available_at: Time.current + delay,
                           last_error_class: error.class.name, updated_at: Time.current)
          return false
        end
      end
      owned.delete_all.positive?
    end
  end
end
