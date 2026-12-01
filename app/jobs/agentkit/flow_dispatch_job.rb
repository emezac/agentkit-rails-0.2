# frozen_string_literal: true

module Agentkit
  class FlowDispatchJob < ApplicationJob
    queue_as :agentkit_flows

    def perform
      FlowDispatches.deliver_due! if Flow.durable_dispatch?
    end
  end
end
