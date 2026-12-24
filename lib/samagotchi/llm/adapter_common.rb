# frozen_string_literal: true

require "json"
require "uri"
require_relative "../config"
require_relative "api_key"
require_relative "errors"
require_relative "http"

module Samagotchi
  module LLM
    # What the chat adapters (OpenAIChat, AnthropicMessages) share: the HTTP
    # layer and its timeouts, the paged model list, the SSE line loop with
    # its plain-JSON-error check, and JSON parsing into ProtocolError. The
    # includer sets @host_name and @http (#build_http); the wire itself (the
    # body, the headers, the assembly) stays in each adapter.
    module AdapterCommon
      MAX_MODEL_PAGES = 20
      DEFAULT_MODELS_TTL = 60
      # How much of a 200's non-stream body is read as a possible JSON error.
      PLAIN_ERROR_LIMIT = 64 * 1024

      # Whether requests for a model declare tools deferred, and whether they
      # take a mid-conversation tool change: no, unless the adapter's wire
      # has them (AnthropicMessages).
      def loads_tools?(_model) = false
      def tool_changes?(_model) = false

      # What the adapter does with the control tokens a request holds in
      # plain text (:escape or :keep), nil when it holds none or the adapter
      # never swaps them (OpenAIChat does).
      def control_tokens_form(messages:, tools:, model:) = nil

      private

      # The adapter's LLM::HTTP: the timeouts (#timeouts), one attempt when
      # +retries+ is false and no +retry_policy+ is given.
      def build_http(timeout:, open_timeout:, retries:, retry_policy:, sleeper:, first_token_timeout:, api_key:,
                     stream_idle_timeout: nil, diagnosis_header: nil)
        open_timeout, read_timeout = timeouts(timeout, open_timeout)
        policy = retry_policy || (retries ? nil : HTTP::RetryPolicy.none)
        HTTP.new(label: @host_name, open_timeout: open_timeout, read_timeout: read_timeout, retry_policy: policy,
                 sleeper: sleeper, first_token_timeout: first_token_timeout, stream_idle_timeout: stream_idle_timeout,
                 api_key: api_key,
                 diagnosis_header: diagnosis_header)
      end

      # [open, read] seconds: server.open_timeout / server.read_timeout,
      # the open one capped by +open_limit+; a +timeout+ is the read timeout
      # and caps the open one.
      def timeouts(timeout, open_limit = nil)
        open_timeout = Samagotchi::Config.positive_seconds("server.open_timeout")
        read_timeout = Samagotchi::Config.positive_seconds("server.read_timeout")
        open_timeout = [open_timeout, open_limit].min if open_limit
        return [open_timeout, read_timeout] unless timeout

        [[open_timeout, timeout].min, timeout]
      end

      # Every page of the host's model list (MAX_MODEL_PAGES at most): the
      # block gives a page's URI for the last page's last_id (nil first).
      # One attempt per page (RetryPolicy.none): the list is a side lookup
      # a turn reads its window from, so a failing host must not hold the
      # turn with the chat request's back-off (ModelListing remembers the
      # failure and the turn goes on with the configured window).
      # @return [Array<ModelInfo>]
      # @param cancel_controller [CancellationController, nil] a Stop cuts the listing
      def list_model_pages(headers: {}, cancel_controller: nil)
        models = []
        after = nil
        MAX_MODEL_PAGES.times do
          uri = yield(after)
          request = Net::HTTP::Get.new(uri)
          headers.each { |name, value| request[name] = value }
          response = @http.fetch(uri, request, cancel_controller: cancel_controller, log_fields: { purpose: "models" },
                                               retry_policy: HTTP::RetryPolicy.none)
          body = parse_json(response.body, "model list")
          models.concat(model_entries(body).map { |raw| model_info(raw) })
          break unless body.is_a?(Hash) && body["has_more"] && body["last_id"]

          after = body["last_id"].to_s
        end
        models
      end

      # The streamed answer: each `data:` line's parsed payload goes to the
      # block with the assembly (a fresh one from +new_assembly+ per attempt: a
      # retry streams the answer from the start again) and the stream's
      # shown callback; the assembly's response at the end. +what+ names a
      # payload in a malformed-JSON error.
      def stream_assembled(request, cancel_controller, on_retry, log_fields, new_assembly:, what:)
        assembly = new_assembly.call
        events = 0
        other = +""
        plain = +""
        restart = lambda do |**event|
          assembly = new_assembly.call
          plain = +""
          on_retry&.call(**event)
        end
        @http.stream_lines(URI(request.uri.to_s), request, cancel_controller: cancel_controller, on_retry: restart,
                                                           log_fields: log_fields) do |line, shown|
          events += 1 if line.start_with?("data:")
          other << line[0, 200] if !line.start_with?("data:") && other.length < 200
          raise_plain_error(plain, line) if events.zero?
          payload = parse_line(line, what)
          next unless payload

          yield assembly, payload, shown
        end
        # A server that ignores stream: true, or answers with something else
        # entirely, would otherwise end the turn with no answer and no error.
        raise ProtocolError.new("#{@host_name}: the response had no stream events: #{other}", host: @host_name) if events.zero?

        assembly.response
      end

      # A 200 whose body is a plain JSON error instead of a stream (OpenRouter
      # sends an upstream 503 so): raised, from inside the stream so it is
      # retried by its kind, once the lines so far parse as an error object.
      def raise_plain_error(plain, line)
        return if line.empty? || line.start_with?(":") || (plain.empty? && !line.start_with?("{"))
        return if plain.bytesize > PLAIN_ERROR_LIMIT

        plain << line << "\n"
        error = ProviderErrors.from_error_body(plain, host: @host_name)
        raise error if error
      end

      # The parsed payload of a `data:` line; nil for `event:` lines, blank
      # lines, comments and [DONE]. An error event raises its ProviderError.
      def parse_line(line, what)
        error = HTTP.sse_error(line, host: @host_name)
        raise error if error
        return nil unless line.start_with?("data:")

        data = line.delete_prefix("data:").strip
        return nil if data.empty? || data == "[DONE]"

        payload = parse_json(data, what)
        payload.is_a?(Hash) ? payload : nil
      end

      def parse_json(text, what)
        JSON.parse(text.to_s)
      rescue JSON::ParserError => e
        raise ProtocolError.new("#{@host_name}: malformed #{what}: #{e.message[0, 200]}", host: @host_name)
      end

      # A JSON POST to +url+: Content-Type, then +headers+ in order, the
      # body generated from +body+.
      def json_post(url, body, headers = {})
        Net::HTTP::Post.new(URI(url)).tap do |request|
          request["Content-Type"] = "application/json"
          headers.each { |name, value| request[name] = value }
          request.body = JSON.generate(body)
        end
      end
    end
  end
end
