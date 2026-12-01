# frozen_string_literal: true

module Agentkit
  class FlowDispatchRecord < ApplicationRecord
    self.table_name = "agentkit_flow_dispatches"

    belongs_to :run, class_name: "Agentkit::RunRecord"
    scope :due, ->(at) { where(available_at: ..at) }
  end
end
