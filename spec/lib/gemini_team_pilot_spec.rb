# frozen_string_literal: true

require "spec_helper"
require "webmock/rspec"
require_relative "../../examples/gemini_team_pilot"

RSpec.describe GeminiTeamPilot do
  before do
    WebMock.enable!
    WebMock.disable_net_connect!
  end

  def stub_model(model, &reply)
    endpoint = "https://generativelanguage.googleapis.com/v1beta/models/#{model}:generateContent"
    stub_request(:post, endpoint).to_return do |request|
      payload = JSON.parse(request.body)
      prompt = JSON.parse(payload.fetch("contents").first.dig("parts", 0, "text"))
      output = reply.call(prompt)
      { status: 200, headers: { "Content-Type" => "application/json" },
        body: JSON.generate(candidates: [{ content: { parts: [{ text: JSON.generate(output) }] }, finishReason: "STOP" }],
          usageMetadata: { promptTokenCount: 100, candidatesTokenCount: 10, thoughtsTokenCount: 20 }) }
    end
  end

  def correct_claims(input)
    claims = input.fetch("questions").flat_map do |q|
      input.fetch("sources").filter_map do |source|
        if source.fetch("content").downcase.include?(q.fetch("needle").downcase)
          { question_id: q.fetch("id"), source_id: source.fetch("id"), quote: source.fetch("content") }
        end
      end
    end
    { claims: claims }
  end

  it "compares both arms and escalates only the branch whose evidence failed" do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("GOOGLE_API_KEY").and_return("gemini-pilot-test-only")
    neon = stub_model(described_class::NEON) do |input|
      if input.key?("sources")
        correct_claims(input)
      else
        ids = input.fetch("questions").map { |q| q.fetch("id") }
        { branches: ids.size == 3 ? [ids.first(2), ids.last(1)] : ids.map { |id| [id] } }
      end
    end
    hydrogen = stub_model(described_class::HYDROGEN) do |input|
      input.fetch("questions").any? { |q| q.fetch("id") == "window" } ? { claims: [] } : correct_claims(input)
    end

    report = described_class.run
    expect(report.fetch(:runs).size).to eq(24)
    expect(report.fetch(:runs)).to all(include("verified" => true, "tokens" => be_positive, "cost_microusd" => be_positive))
    candidate = report.fetch(:runs).find { |row| row.values_at("case_id", "arm") == %w[returns-r1 candidate] }
    expect(candidate.fetch("escalations")).to contain_exactly(
      "questions" => ["window"], "reasons" => ["false_unresolved"], "verified_after_escalation" => true
    )
    expect(candidate.fetch("provider_attempts")).to eq(4)
    expect(report.dig(:evaluation, "phases", "holdout", "arms", "candidate", "verified")).to eq(6)
    expect(neon).to have_been_requested.times(25)
    expect(hydrogen).to have_been_requested.times(23)
  end

  it "rejects an invalid partition before any worker is called" do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("GOOGLE_API_KEY").and_return("gemini-pilot-test-only")
    stub_model(described_class::NEON) do |input|
      input.key?("sources") ? correct_claims(input) : { branches: [["unassigned"]] }
    end
    hydrogen = stub_model(described_class::HYDROGEN) { |input| correct_claims(input) }

    report = described_class.run
    candidates = report.fetch(:runs).select { |row| row.fetch("arm") == "candidate" }
    expect(candidates).to all(include("verified" => false, "issues" => include("invalid_plan"), "provider_attempts" => 1))
    expect(hydrogen).not_to have_been_requested
  end
end
