# frozen_string_literal: true

require "json"
require "openssl"

module Agentkit
  # Optional Slack Events API adapter. The host owns its endpoint, credentials,
  # tenant mapping and authorization. This adapter delivers data to existing tasks.
  class SlackEvents
    MAX_BODY_BYTES = 65_536
    MAX_AGE_SECONDS = 300

    def initialize(signing_secret:, workspace_id:, channel_id:, authorize:, clock: -> { Time.now })
      unless signing_secret.is_a?(String) && !signing_secret.empty? && workspace_id.to_s.match?(/\AT[A-Z0-9]{1,63}\z/) &&
             channel_id.to_s.match?(/\A[CG][A-Z0-9]{1,63}\z/) && authorize.respond_to?(:call) && clock.respond_to?(:call)
        raise ConfigurationError, "Slack requires a signing secret, one workspace and channel, and an authorizer"
      end

      @signing_secret = signing_secret.dup.freeze
      @workspace_id = workspace_id.to_s.dup.freeze
      @channel_id = channel_id.to_s.dup.freeze
      @authorize = authorize
      @clock = clock
    end

    def receive(body:, timestamp:, signature:, context:)
      verify!(body, timestamp, signature)
      envelope = JSON.parse(body, max_nesting: 32)
      raise ArgumentError, "Slack event must be an object" unless envelope.is_a?(Hash)

      if envelope["type"] == "url_verification"
        challenge = envelope["challenge"]
        raise ArgumentError, "invalid Slack challenge" unless challenge.is_a?(String) && challenge.bytesize.between?(1, 256)

        return { challenge: challenge }
      end

      event = envelope["event"]
      return nil unless envelope["type"] == "event_callback" && envelope["team_id"] == @workspace_id &&
                        event.is_a?(Hash) && event["type"] == "message" && event["channel"] == @channel_id
      return nil if event["subtype"] || event["bot_id"] || event["app_id"] || event["hidden"]

      thread = event["thread_ts"]
      message = event["ts"]
      user = event["user"]
      event_id = envelope["event_id"]
      return nil unless [thread, message].all? { |id| id.is_a?(String) && id.match?(/\A\d{1,16}\.\d{1,16}\z/) } &&
                        thread != message && user.is_a?(String) && user.match?(/\A[UW][A-Z0-9]{1,63}\z/) &&
                        event_id.is_a?(String) && event_id.match?(/\AEv[A-Z0-9]{1,62}\z/)

      text = event["text"]
      return nil unless text.is_a?(String) && !text.strip.empty?

      payload = { "kind" => "thread_reply", "text" => text, "slack_user" => user, "message_ts" => message }
      return nil if JSON.generate(payload).bytesize > TaskEvents::MAX_PAYLOAD_BYTES

      TaskEvents.ingest!(
        source: "slack", resource: "#{@workspace_id}/#{@channel_id}", thread: thread, event_id: event_id,
        payload: payload, context: context,
        authorize: ->(source, resource, thread_id, id, ctx) { @authorize.call(source, resource, thread_id, id, user, ctx) }
      )
    rescue JSON::ParserError
      raise ArgumentError, "invalid Slack event JSON"
    end

    private

    def verify!(body, timestamp, signature)
      valid = body.is_a?(String) && body.bytesize.between?(1, MAX_BODY_BYTES) &&
              timestamp.is_a?(String) && timestamp.match?(/\A\d{1,16}\z/) &&
              (@clock.call.to_i - timestamp.to_i).abs <= MAX_AGE_SECONDS &&
              signature.is_a?(String) && signature.match?(/\Av0=[0-9a-f]{64}\z/)
      raise PolicyDenied, "invalid Slack request" unless valid

      expected = "v0=#{OpenSSL::HMAC.hexdigest("SHA256", @signing_secret, "v0:#{timestamp}:#{body}")}"
      raise PolicyDenied, "invalid Slack signature" unless OpenSSL.fixed_length_secure_compare(expected, signature)
    end
  end
end
