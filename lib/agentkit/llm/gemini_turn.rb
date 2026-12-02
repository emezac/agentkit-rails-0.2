# frozen_string_literal: true

module Agentkit
  module LLM
    module Adapters
      # Preserve signed GenerateContent parts and native call IDs across tool turns.
      # RubyLLM still handles the request, tool declarations and response usage.
      module GeminiTurn
        BLOCKED = %w[SAFETY RECITATION BLOCKLIST PROHIBITED_CONTENT SPII IMAGE_SAFETY IMAGE_PROHIBITED_CONTENT IMAGE_RECITATION].freeze
        PART_KEYS = %w[text thought thoughtSignature functionCall].freeze

        module_function

        def resolve(model, config)
          ::RubyLLM::Models.resolve(model, provider: "gemini", config: config)
        rescue ::RubyLLM::ModelNotFoundError
          ::RubyLLM::Models.resolve(model, provider: "gemini", assume_exists: true, config: config)
        end

        def request(messages, max_tokens)
          contents, instructions, calls = [], [], {}
          messages.chunk_while { |left, right| left["role"] == "tool" && right["role"] == "tool" }.each do |batch|
            message = batch.first
            case message.fetch("role")
            when "system", "developer"
              instructions << { text: message.fetch("content") }
            when "user"
              contents << { role: "user", parts: [{ text: message.fetch("content") }] }
            when "assistant"
              parts = assistant_parts(message)
              native_calls = parts.filter_map { |part| part["functionCall"] }
              local_calls = message.fetch("tool_calls", [])
              unless native_calls.size == local_calls.size
                raise AgentLoopProtocolError, "Gemini assistant parts contradict tool calls"
              end
              local_calls.zip(native_calls) { |call, native| calls[call.fetch("id")] = native }
              contents << { role: "model", parts: parts }
            when "tool"
              contents << { role: "user", parts: batch.map { |result| tool_result(result, calls) } }
            else
              raise AgentLoopProtocolError, "unsupported message role for Gemini"
            end
          end
          request = { contents: contents, generationConfig: { maxOutputTokens: max_tokens } }
          request[:systemInstruction] = { parts: instructions } unless instructions.empty?
          request
        end

        def assistant_parts(message)
          return message.fetch("gemini_parts") if message.key?("gemini_parts")

          parts = []
          parts << { "text" => message.fetch("content") } unless message.fetch("content").empty?
          message.fetch("tool_calls", []).each do |call|
            parts << { "functionCall" => { "name" => call.fetch("name"), "args" => call.fetch("arguments") },
                       "thoughtSignature" => call["thought_signature"] }.compact
          end
          parts
        end

        def tool_result(result, calls)
          native = calls.delete(result.fetch("tool_call_id"))
          raise AgentLoopProtocolError, "unmatched Gemini tool result" unless native

          { functionResponse: { id: native["id"], name: native.fetch("name"),
                                response: { output: result.fetch("content") } }.compact }
        end

        def stop_reason(data, calls)
          reason = data.dig("candidates", 0, "finishReason")
          return "refusal" if BLOCKED.include?(reason) ||
                              (reason.nil? && data.dig("promptFeedback", "blockReason"))

          case reason
          when "STOP" then calls.empty? ? "answered" : "tool_calls"
          when "MAX_TOKENS" then "max_tokens"
          else "unsupported_stop"
          end
        end

        def validate_parts!(parts, calls)
          unless parts.is_a?(Array) && parts.all? { |part|
            part.is_a?(Hash) && (part.keys - PART_KEYS).empty? &&
              [part["text"], part["thoughtSignature"]].all? { |value| value.nil? || value.is_a?(String) } &&
              [nil, true, false].include?(part["thought"]) &&
              (!part.key?("functionCall") || part["functionCall"].is_a?(Hash))
          }
            raise AgentLoopProtocolError, "unsupported Gemini content parts"
          end
          native = parts.filter_map { |part| part["functionCall"] }
          ids = native.map { |call| call["id"] }.compact
          unless ids.all? { |id| id.is_a?(String) && !id.empty? } && ids.uniq.size == ids.size
            raise AgentLoopProtocolError, "malformed or duplicate Gemini function call id"
          end
          unless native.map { |call| [call["name"], call.fetch("args", {})] } ==
              calls.map { |call| call.values_at("name", "arguments") }
            raise AgentLoopProtocolError, "Gemini function calls contradict provider parts"
          end
        end
      end
    end
  end
end
