# frozen_string_literal: true

require "json"
require "uri"
require_relative "../config"
require_relative "../sampling_settings"
require_relative "../thinking"
require_relative "adapter_common"
require_relative "control_tokens"
require_relative "errors"
require_relative "http"
require_relative "llama_server"
require_relative "model_listing"
require_relative "prompt_cache"
require_relative "usage"
require_relative "utf8_scrub"

module Samagotchi
  module LLM
    # A tool call the model made. arguments: the parsed Hash, or the raw
    # String when it isn't valid JSON (the tool then reports the error).
    ToolCall = Data.define(:id, :name, :arguments)

    # One chat completion: text and reasoning ("" when none), tool calls
    # ([] when none), usage (never nil) and the finish reason.
    # +model+ is the model the server says answered (the body's `model`),
    # which can differ from the one asked for; nil when it says nothing.
    # +provider+ is the provider that served it (the body's `provider`,
    # OpenRouter's routing name); nil when the server says nothing.
    # +cut+ is set on the empty response the chat loop makes for a
    # generation a plugin cut (stop_generation): the Cut.
    # +top_logprobs+: the first answer token's likeliest alternatives
    # (TokenLogprob) when the request asked for logprobs and the server
    # sent them (a non-streamed answer only); [] otherwise.
    # +provider_content+: the response's content blocks in order, as the
    # server sent them (string keys), for a wire that sends them back
    # verbatim (AnthropicMessages: thinking blocks with their signatures);
    # nil on the OpenAI wire.
    # +stop_details+: why the provider stopped, when it says more than the
    # finish reason (Messages' stop_details on a refusal: type, category,
    # explanation; string keys); nil otherwise.
    # +thinking_drop+: the replayed thinking blocks the provider dropped (or
    # the adapter stripped) to answer a request whose history it had
    # refused (ThinkingDrop, AnthropicMessages' binding recovery); nil
    # otherwise.
    # +window_exceeded+: the provider said the context window cut the reply
    # (Messages' model_context_window_exceeded; finish_reason is length, as
    # for an output cap); false otherwise.
    ChatResponse = Data.define(:text, :reasoning, :tool_calls, :usage, :finish_reason, :model, :provider, :cut,
                               :top_logprobs, :provider_content, :stop_details, :thinking_drop, :window_exceeded) do
      def initialize(model: nil, provider: nil, cut: nil, top_logprobs: [].freeze, provider_content: nil, stop_details: nil,
                     thinking_drop: nil, window_exceeded: false, **fields) = super
    end

    # Replayed thinking blocks a request went through without: their
    # identities (AnthropicWire.block_identity, a frozen Array) and +how+:
    # :drop_block (the provider dropped them, prefix_binding_mismatch) or
    # :strip (the adapter removed them from the body).
    ThinkingDrop = Data.define(:identities, :how)

    # One alternative for an answer token: its text and log probability.
    TokenLogprob = Data.define(:token, :logprob) do
      # The first token's alternatives in a chat completion body's
      # choices[0].logprobs (OpenAI's shape); [] when there are none or the
      # body has another shape (it runs on every non-streamed answer: it
      # never raises).
      def self.first_of(body)
        top = [%w[choices], [0], %w[logprobs], %w[content], [0], %w[top_logprobs]].reduce(body) do |node, (key)|
          break nil unless key.is_a?(Integer) ? node.is_a?(Array) : node.is_a?(Hash)

          node[key]
        end
        return [].freeze unless top.is_a?(Array)

        top.filter_map do |entry|
          next unless entry.is_a?(Hash) && entry["token"].is_a?(String) && entry["logprob"].is_a?(Numeric)

          new(token: entry["token"], logprob: entry["logprob"].to_f)
        end.freeze
      end
    end

    # The OpenAI Chat Completions API (llama.cpp's /v1, and any compatible
    # provider) on our own HTTP layer: one request per #chat, streamed by
    # default, with errors mapped to ProviderError. It speaks the wire format
    # only; the chat loop owns the conversation and the tools.
    class OpenAIChat
      include ModelListing
      include AdapterCommon

      # OpenRouter holds a paid request's estimated cost against the balance
      # while it runs: the input plus the output max_tokens allows (a fixed
      # per-request cap when it is unset), and refuses a request with a 402
      # once the running ones fill the budget. A request that names a sane
      # limit holds less. 32k leaves room for any one step's answer.
      OPENROUTER_MAX_TOKENS = 32_768

      attr_reader :base_url, :host_name, :api_key_env, :models_ttl, :first_token_timeout, :stream_idle_timeout,
                  :default_max_tokens

      # @param entry [HostRegistry::HostEntry]
      def self.for(entry, **)
        new(base_url: entry.api_base_url, host_name: entry.name, api_key_env: entry.api_key_env, auth: entry.auth,
            remote: entry.remote?, default_max_tokens: (OPENROUTER_MAX_TOKENS if openrouter?(entry.api_base_url)),
            control_tokens: entry.control_tokens_mode,
            props: ->(model) { entry.client.server_props(model: model) if entry.client.respond_to?(:server_props) },
            **)
      end

      # true when +url+ is OpenRouter's API (openrouter.ai or a subdomain).
      def self.openrouter?(url)
        host = URI(url.to_s).host.to_s.downcase
        host == "openrouter.ai" || host.end_with?(".openrouter.ai")
      rescue URI::Error
        false
      end

      # true when +url+ is OpenAI's own API (api.openai.com).
      def self.openai?(url)
        URI(url.to_s).host.to_s.downcase == "api.openai.com"
      rescue URI::Error
        false
      end

      # Whether cache.key asks for the session id as `prompt_cache_key`
      # (session; off, the default, or anything else sends none).
      def self.cache_key? = Samagotchi::Config.get("cache.key").to_s.strip.downcase == "session"

      # Tool arguments as a Hash; "" is {}, invalid JSON stays a String.
      def self.parse_arguments(raw)
        return raw if raw.is_a?(Hash)

        text = raw.to_s
        return {} if text.strip.empty?

        parsed = JSON.parse(text)
        parsed.is_a?(Hash) ? parsed : text
      rescue JSON::ParserError
        text
      end

      # A call's arguments as the tool gets them: parsed, then, with
      # +restore+, every stand-in (ControlTokens) as the word it stands for.
      # A half or changed one stays, and is counted in the log (as is real
      # text that holds one, in chi's own files).
      def self.call_arguments(raw, restore:)
        arguments = parse_arguments(raw)
        return arguments unless restore

        arguments = ControlTokens.restore_deep(arguments)
        left = arguments.to_s.scan(ControlTokens::OPEN).size
        Log.info(:model, "control_tokens_left", count: left) if left.positive?
        arguments
      end

      # @param base_url [String] the API base, e.g. http://host:8081/v1
      # @param host_name [String] names the host in errors
      # @param api_key_env [String, nil] the variable holding the API key;
      #   nil sends no Authorization header (a local server)
      # @param auth [Symbol, nil] the header the key goes in
      #   (ApiKey::SCHEMES); nil: Authorization: Bearer
      # @param stream [Boolean] stream the reply (false: one JSON body)
      # @param retries [Boolean] false: one attempt
      # @param timeout [Numeric, nil] read timeout in seconds (default
      #   server.read_timeout); the connect timeout is capped by it
      # @param open_timeout [Numeric, nil] connect timeout in seconds, when
      #   shorter than that (a reachability probe's)
      # @param models_ttl [Numeric] how long #context_window reuses the list
      # @param remote [Boolean] a provider on the network, not a local server
      # @param first_token_timeout [Numeric, nil] seconds a streamed answer
      #   may take to show something (LLM::HTTP); nil: no limit
      # @param stream_idle_timeout [Numeric, nil] seconds a streamed answer
      #   that showed something may go without more (LLM::HTTP); nil: no limit
      # @param default_max_tokens [Integer, nil] max_tokens for a request
      #   whose options name none (OPENROUTER_MAX_TOKENS); nil sends none
      # @param control_tokens [Symbol] what to do with control tokens in
      #   plain text (ControlTokens): :keep sends them as they are, :escape
      #   sends stand-ins and restores them in the answer, :ask does that
      #   when the server is a llama.cpp (LlamaServer)
      # @param props [#call, nil] the model's name → the server's /props
      #   (Client::ServerProps or nil), for :ask
      def initialize(base_url:, host_name:, api_key_env: nil, auth: nil, stream: true, retries: true, timeout: nil,
                     env: ENV, sleeper: nil, retry_policy: nil, models_ttl: DEFAULT_MODELS_TTL, remote: false,
                     first_token_timeout: nil, stream_idle_timeout: nil, purpose: "chat", default_max_tokens: nil,
                     open_timeout: nil, control_tokens: :keep, props: nil)
        @remote = remote
        @control_tokens = control_tokens
        @props = props
        @default_max_tokens = default_max_tokens
        # What its requests are for, in the log (LLM::HTTP::LOGGED_PURPOSES).
        @purpose = purpose
        @first_token_timeout = first_token_timeout
        @stream_idle_timeout = stream_idle_timeout
        @base_url = base_url.to_s.chomp("/")
        @host_name = host_name.to_s
        @api_key_env = api_key_env
        @stream = stream
        init_model_listing(models_ttl)
        @http = build_http(timeout: timeout, open_timeout: open_timeout, retries: retries, retry_policy: retry_policy,
                           sleeper: sleeper, first_token_timeout: first_token_timeout,
                           stream_idle_timeout: stream_idle_timeout,
                           api_key: ApiKey.for(api_key_env, host: @host_name, env: env, scheme: auth))
      end

      # @param messages [Array<Hash>] wire messages (role, content, tool_calls,
      #   tool_call_id); content is a String or an Array of parts
      # @param tools [Array<Hash>] function definitions ({type:, function:})
      # @param options [Hash] extra request fields (max_tokens, ...)
      # @param on_delta [Proc, nil] called per streamed chunk with content:,
      #   reasoning: and payload: (the parsed chunk)
      # @param on_retry [Proc, nil] see LLM::HTTP#stream_lines
      # @param session_id [String, nil] sent as a Session-Id header so a
      #   gateway that spreads requests over providers keeps one
      #   conversation on one of them (prompt caches, one served model)
      # @return [ChatResponse]
      def chat(messages:, model:, tools: [], cancel_controller: nil, on_delta: nil, on_retry: nil, options: {},
               session_id: nil)
        body = request_body(messages, tools, model, options, session_id)
        # Last: cache_split counts characters of the real text.
        escaped = escape_control_tokens(body, model)
        request = post_request("#{@base_url}/chat/completions", body, session_id: session_id)
        log_fields = { model: model, purpose: @purpose, sampling: sampling_summary(body),
                       cache: cache_summary(body[:messages]), cache_by: ("session" if body.key?(:prompt_cache_key)) }
        return chat_once(request, cancel_controller, log_fields, escaped) unless @stream

        last = nil
        new_assembly = -> { last = Assembly.new(restore: escaped) }
        response = stream_assembled(request, cancel_controller, on_retry, log_fields, new_assembly: new_assembly,
                                                                                      what: "stream chunk") do |assembly, payload, shown|
          content, reasoning = assembly.add(payload)
          if !content.empty? || !reasoning.empty? || Assembly.tool_call_delta?(payload)
            shown.call
          elsif Assembly.ending?(payload)
            shown.call(ending: true)
          end
          on_delta&.call(content: content, reasoning: reasoning, payload: payload)
        end
        # A stream that ended without a finish chunk may still hold a tail.
        content, reasoning = last.flush
        on_delta&.call(content: content, reasoning: reasoning, payload: {}) unless content.empty? && reasoning.empty?
        response
      end

      # Asks the server (LlamaServer) only for a request that holds one.
      def control_tokens_form(messages:, tools:, model:)
        return nil if @control_tokens == :keep || !ControlTokens.escape_request(messages, tools)

        control_tokens_decision(model).mode
      end

      # A provider on the network: no llama.cpp /props to ask for the window.
      def remote? = @remote

      # Model entries go back as text, tool_calls and reasoning_content,
      # never as saved provider blocks (AnthropicMessages does).
      def replays_content? = false

      # true when a streamed chunk's +payload+ (as #chat's on_delta gets it)
      # carries part of a tool call (ChatLoop marks the chunk's event).
      def tool_call_delta?(payload) = Assembly.tool_call_delta?(payload)

      # The request fields a thinking +level+ (Thinking::LEVELS) adds on
      # this wire: Thinking.chat_fields's OpenAI-style switches.
      # @return [Hash] frozen
      def thinking_fields(level) = Thinking.chat_fields(level)

      # The thinking fields for a short side answer from a model that
      # refused thinking off (gpt-oss: "Reasoning is mandatory"): none, the
      # model's own default.
      # @return [Hash] frozen
      def thinking_off_refused_fields = {}.freeze

      # @param cancel_controller [CancellationController, nil] a Stop cuts it
      # @return [Array<ModelInfo>] the host's models (every page)
      def list_models(cancel_controller: nil)
        list_model_pages(cancel_controller: cancel_controller) { |after| URI("#{@base_url}/models#{"?after=#{URI.encode_www_form_component(after)}" if after}") }
      end

      def self.served_model(payload)
        model = payload.is_a?(Hash) ? payload["model"] : nil
        model.is_a?(String) && !model.strip.empty? ? model : nil
      end

      # OpenRouter names the provider that served a request (Baseten,
      # Fireworks, …) in the body's `provider`; other servers send none.
      def self.served_provider(payload)
        provider = payload.is_a?(Hash) ? payload["provider"] : nil
        provider.is_a?(String) && !provider.strip.empty? ? provider : nil
      end

      # Whether this client's requests for +model+ carry prompt-cache
      # breakpoints (#cache_breakpoints: a Claude model's chat requests to a
      # remote host), so the host's cache has a TTL (cache.ttl).
      def cache_breakpoints?(model) = @remote && @purpose == "chat" && PromptCache.claude?(model)

      private

      def request_body(messages, tools, model, options, session_id)
        body = {
          model: model,
          messages: cache_breakpoints(Array(messages).map { |message| wire_message(message) }, model),
          stream: @stream
        }
        body[:stream_options] = { include_usage: true } if @stream
        body[:max_tokens] = @default_max_tokens if @default_max_tokens
        body[:prompt_cache_key] = session_id.to_s if prompt_cache_key?(session_id)
        unless Array(tools).empty?
          body[:tools] = tools
          body[:tool_choice] = "auto"
        end
        # No temperature unless configured: each model runs at its provider's
        # default (greedy decoding made thinking models loop). A configured
        # value replaces chi's own (max_tokens); nil drops it.
        body.merge(options || {}).compact
      end

      # Swaps the control tokens in +body+'s messages and tools for stand-ins
      # (ControlTokens), when it holds any and this host needs it.
      # @return [Boolean] whether it did: the answer's stand-ins are restored
      #   only then
      def escape_control_tokens(body, model)
        return false if @control_tokens == :keep

        messages, tools = ControlTokens.escape_request(body[:messages], body[:tools])
        return false unless messages && control_tokens_decision(model).escape?

        body[:messages] = messages
        body[:tools] = tools if body.key?(:tools)
        true
      end

      def control_tokens_decision(model)
        LlamaServer.control_tokens(server: @base_url, model: model, setting: @control_tokens) { @props&.call(model) }
      end

      # Prompt-cache breakpoints (PromptCache) on the wire copies, for a
      # Claude model's chat requests to a remote host: a one-shot side ask
      # would pay for a cache write nothing reads, and a local model named
      # after Claude must not get Array content.
      def cache_breakpoints(messages, model)
        return PromptCache.without_split(messages) unless @remote && @purpose == "chat"

        PromptCache.mark(messages, model: model)
      end

      # The session id as `prompt_cache_key` (cache.key: session) goes only
      # to the APIs that document it, OpenAI's and OpenRouter's (which also
      # routes by it), for the session's own chat requests: a local server or
      # another gateway may reject an unknown field.
      def prompt_cache_key?(session_id)
        return false if session_id.to_s.empty? || !@remote || @purpose != "chat"
        return false unless self.class.openai?(@base_url) || self.class.openrouter?(@base_url)

        self.class.cache_key?
      rescue StandardError
        false
      end

      # The log line's cache= : on for breakpoints with Anthropic's default
      # TTL, 1h for cache.ttl 1h, nil for none.
      def cache_summary(messages)
        return nil unless PromptCache.marked?(messages)

        hour = Array(messages).any? do |message|
          Array(message[:content]).any? { |part| part.is_a?(Hash) && part.dig(:cache_control, :ttl) == "1h" }
        end
        hour ? "1h" : "on"
      end

      # The body's fields beyond the conversation and the stream, for the
      # log line: "temperature=0.6 presence_penalty=1.5", nil for none.
      def sampling_summary(body)
        SamplingSettings.log_text(body.except(:model, :messages, :stream, :stream_options, :tools, :tool_choice, :prompt_cache_key))
      end

      # A String stays a String, an Array of parts an Array; both scrubbed
      # of invalid UTF-8 (Utf8Scrub), as is reasoning sent back.
      def wire_message(message)
        wire = message.to_h.transform_keys(&:to_sym)
        wire[:content] = format_content(wire[:content]) if wire.key?(:content)
        wire[:reasoning_content] = format_content(wire[:reasoning_content]) if wire.key?(:reasoning_content)
        wire
      end

      def format_content(content)
        return content if content.nil?

        Utf8Scrub.call(content.is_a?(Array) ? content : content.to_s)
      end

      def chat_once(request, cancel_controller, log_fields, restore)
        response = @http.fetch(URI(request.uri.to_s), request, cancel_controller: cancel_controller, log_fields: log_fields)
        body = parse_json(response.body, "chat response")
        message = body.is_a?(Hash) ? body.dig("choices", 0, "message") : nil
        raise ProtocolError.new("#{@host_name}: no message in the chat response", host: @host_name) unless message.is_a?(Hash)

        calls = Array(message["tool_calls"]).map do |call|
          function = call["function"] || {}
          ToolCall.new(id: call["id"], name: function["name"].to_s,
                       arguments: self.class.call_arguments(function["arguments"], restore: restore))
        end
        text = message["content"].to_s
        reasoning = (message["reasoning_content"] || message["reasoning"]).to_s
        text, reasoning = [text, reasoning].map { |part| ControlTokens.restore(part) } if restore
        ChatResponse.new(text: text, reasoning: reasoning,
                         tool_calls: calls, usage: Usage.from_payload(body) || Usage.none,
                         finish_reason: body.dig("choices", 0, "finish_reason"), model: served_model(body),
                         provider: self.class.served_provider(body), top_logprobs: TokenLogprob.first_of(body))
      end

      def served_model(payload) = self.class.served_model(payload)

      def served_provider(payload) = self.class.served_provider(payload)

      def post_request(url, body, session_id: nil)
        json_post(url, body, session_id.to_s.empty? ? {} : { "Session-Id" => session_id.to_s })
      end

      # Streamed deltas put together: text, reasoning, tool calls by index,
      # the finish reason, the usage chunk, the served model and provider.
      class Assembly
        # The chunk carries part of a tool call.
        def self.tool_call_delta?(payload)
          choice = payload["choices"].is_a?(Array) ? payload["choices"].first : nil
          choice.is_a?(Hash) && choice["delta"].is_a?(Hash) && !Array(choice["delta"]["tool_calls"]).empty?
        end

        # The chunk ends the answer (a finish reason, the usage): it restarts
        # the stream-idle clock without counting as shown.
        def self.ending?(payload)
          choice = payload["choices"].is_a?(Array) ? payload["choices"].first : nil
          payload["usage"].is_a?(Hash) || (choice.is_a?(Hash) && !choice["finish_reason"].nil?)
        end

        # @param restore [Boolean] the request went out with stand-ins for its
        #   control tokens: give back the real words
        def initialize(restore: false)
          @restore = restore
          @restorers = { content: ControlTokens::Restorer.new, reasoning: ControlTokens::Restorer.new } if restore
          @text = +""
          @reasoning = +""
          @calls = {}
          @finish_reason = nil
          @usage = nil
          @model = nil
          @provider = nil
        end

        # @return [Array(String, String)] this chunk's content and reasoning,
        #   as they may be shown (#released)
        def add(payload)
          @usage = Usage.from_payload(payload) || @usage if payload.key?("usage")
          @model = OpenAIChat.served_model(payload) || @model
          @provider = OpenAIChat.served_provider(payload) || @provider
          choice = payload["choices"].is_a?(Array) ? payload["choices"].first : nil
          return ["", ""] unless choice.is_a?(Hash)

          @finish_reason = choice["finish_reason"] if choice["finish_reason"]
          delta = choice["delta"].is_a?(Hash) ? choice["delta"] : {}
          content = delta["content"].to_s
          reasoning = (delta["reasoning_content"] || delta["reasoning"]).to_s
          @text << content
          @reasoning << reasoning
          calls = Array(delta["tool_calls"])
          calls.each { |call| add_call(call) }
          return [content, reasoning] unless @restore

          released(content, reasoning, over: !calls.empty? || !choice["finish_reason"].nil?)
        end

        # What is held of the content and the reasoning, which end here.
        # @return [Array(String, String)]
        def flush = @restore ? @restorers.values.map(&:flush) : ["", ""]

        def response
          calls = @calls.sort_by { |index, _| index }.map do |_, call|
            ToolCall.new(id: call[:id], name: call[:name].to_s, arguments: OpenAIChat.call_arguments(call[:arguments], restore: @restore))
          end
          # The whole text, not the pieces: a stand-in the stream broke comes back too.
          text, reasoning = [@text, @reasoning].map { |part| @restore ? ControlTokens.restore(part) : part }
          ChatResponse.new(text: text, reasoning: reasoning, tool_calls: calls, usage: @usage || Usage.none,
                           finish_reason: @finish_reason, model: @model, provider: @provider)
        end

        private

        # The chunk's text with its stand-ins restored; a tail that may be the
        # start of one is held (ControlTokens::Restorer) until its channel
        # goes on, or ends: the other one or a tool call starts, or the answer
        # is +over+.
        def released(content, reasoning, over:)
          { content: [content, reasoning], reasoning: [reasoning, content] }.map do |name, (own, other)|
            text = @restorers[name].add(own)
            over || (own.empty? && !other.empty?) ? text + @restorers[name].flush : text
          end
        end

        def add_call(delta)
          return unless delta.is_a?(Hash)

          index = delta["index"].is_a?(Integer) ? delta["index"] : @calls.size
          call = (@calls[index] ||= { id: nil, name: nil, arguments: +"" })
          call[:id] ||= delta["id"]
          function = delta["function"].is_a?(Hash) ? delta["function"] : {}
          call[:name] ||= function["name"] unless function["name"].to_s.empty?
          call[:arguments] << function["arguments"].to_s
        end
      end
      private_constant :Assembly
    end
  end
end
