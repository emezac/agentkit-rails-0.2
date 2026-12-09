# frozen_string_literal: true
require_relative "returns_reference"

module ReturnsReference
  # One reference to an existing authorized row. Re-read only the reviewed
  # projection, and refuse to substitute a newer observation for the original.
  class RefundObservation
    attr_reader :reference

    def initialize(request_id:, context:, authorize:)
      @id = request_id
      @owner = K::Boundary.identity(context)
      @trace = context.trace_id
      @authorize = authorize
      @digest = K.digest(project(context))
      @reference = SecureRandom.uuid.freeze
    end

    def read(reference:, context:)
      raise K::AccessDenied unless reference == @reference
      fragment = project(context)
      raise K::IntegrityError, "observation changed" unless K.digest(fragment) == @digest
      fragment
    end

    def tool
      Agentkit::ToolContract.new(name: :read_observation,
        description: "Retrieve the original refund amount for this observation reference.",
        params: { reference: :string }, metadata: { untrusted_output: true },
        callable: ->(reference:) { read(reference: reference, context: Agentkit::Context.resolve) })
    end

    private

    def project(context)
      identity = K::Boundary.identity(context)
      raise K::AccessDenied unless identity == @owner && context.trace_id == @trace
      raise K::AccessDenied if identity.fetch("account").empty?
      row = Request.where(tenant_key: identity.fetch("tenant"), account_id: identity.fetch("account"))
        .find_by(id: @id)
      raise K::AccessDenied unless row && @authorize.call(row, context) == true
      { "source" => "return/#{row.id}", "version" => row.updated_at.utc.iso8601(6),
        "amount_cents" => row.amount_cents, "currency" => row.currency }
    end
  end
end
