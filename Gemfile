# frozen_string_literal: true

source "https://rubygems.org"
gemspec name: "agentkit-rails"

gem "rake"
gem "rspec", "~> 3.13"

group :development, :test do
  # The dummy app under spec/dummy exercises the ActiveRecord-backed adapters
  # against a real Postgres. None of this is a runtime dependency of the gem:
  # the core is plain Ruby and each adapter degrades when its gem is absent.
  gem "rails", ENV.fetch("RAILS_VERSION", ">= 7.1")
  # ActiveSupport 7.1–8.0 still passes quirks_mode to the JSON generator.
  gem "json", "< 3"
  gem "pg", ">= 1.5"
  gem "pgvector", ">= 0.2" unless ENV["AGENTKIT_PGVECTOR"] == "absent"
  gem "pdf-reader"
  gem "rubyzip"
  # Conformance tests exercise the optional adapter against the official SDK.
  gem "mcp", "~> 1.5"
  # Exercise the single-turn adapter against the real SDK with HTTP stubs.
  gem "ruby_llm", "~> 1.15"
  gem "webmock", "~> 3.26"
end
