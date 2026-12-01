# frozen_string_literal: true

class CreateAgentkitFlowDispatches < ActiveRecord::Migration[7.1]
  def change
    create_table :agentkit_flow_dispatches do |t|
      t.references :run, null: false, index: { unique: true },
                         foreign_key: { to_table: :agentkit_runs, on_delete: :cascade }
      t.datetime :available_at, null: false
      t.string :claim_token
      t.integer :attempt_count, null: false, default: 0
      t.string :last_error_class
      t.timestamps
    end
    add_index :agentkit_flow_dispatches, %i[available_at id]
  end
end
