# frozen_string_literal: true

require "json"
require "uri"
require_relative "../config"
require_relative "../sampling_settings"
require_relative "../thinking"
require_relative "adapter_common"
require_relative "errors"
require_relative "http"
require_relative "model_listing"
require_relative "openai_chat"
require_relative "prompt_cache"
require_relative "refusal_memo"
require_relative "anthropic_assembly"
require_relative "anthropic_binding_recovery"
require_relative "anthropic_wire"
require_relative "dialect"

module Samagotchi
  module LLM
    # Anthropic's Messages API (`POST {base}/v1/messages`: Anthropic's own,
    # a gateway, or a local server such as Splash) on our own HTTP layer, for
    # the same chat loop as OpenAIChat: ChatLoop's OpenAI-shaped wire
    # messages are translated here (AnthropicWire), and the answer comes back
    # as a ChatResponse whose provider_content holds the content blocks to
    # send back verbatim (#replays_content?).
    #
    # A host's dialect (LLM::Dialect, `dialect:`) overrides parts of the
    # standard wire: its default auth header, the thinking `display`, the
    # cache breakpoints and a session-affinity header.
    #
    # Nothing here keys on a model id: fields are sent explicitly, read
    # leniently, and a host's 400 for a field it refuses is what changes a
    # request. Those 400s are handled here, once per request, and
    # remembered for the adapter's life (a host's worker), so ChatLoop's
    # broader refusal paths never see them:
    # - adaptive thinking (or output_config.effort) refused: the model gets
    #   the budget form instead (#budget_form), per model;
    # - thinking off refused for the `between_tools` form (Claude 5.x:
    #   `thinking: {type: "disabled"}` is refused, the 400 names
    #   `between_tools`): that form from then on, per model;
    # - thinking.display refused (a provider whose thinking schema has no
    #   such field, e.g. Fireworks without its dialect): no display for the
    #   host, the thinking itself kept;
    # - cache_control refused (Fireworks lists it unsupported): no
    #   breakpoints for the host;
    # - max_tokens over the model's output limit: the limit the message
    #   names, per model;
    # - deferred tools or a tool_reference refused: none deferred for the
    #   model from then on (#loads_tools? false; a load goes as text);
    # - a deferred tool's input_schema refused: that tool leaves the list
    #   for the model (call_tool still reaches it), one fix per tool, at
    #   most MAX_SCHEMA_FIXES per request.
    # A signature 400 (Claude 5.x preserved thinking: a replayed block bound
    # to a prefix that changed) is recovered here too (AnthropicBindingRecovery):
    # asked again with drop_block, or with the blocks stripped, and the
    # dropped blocks handed to the loop (ChatResponse#thinking_drop), which
    # removes them from the history.
    class AnthropicMessages
      include ModelListing
      include AdapterCommon

      API_VERSION = "2023-06-01"
      # The budget form's budget_tokens per level (a model that takes no
      # adaptive thinking), and Messages' smallest budget.
      BUDGETS = { minimal: 1024, low: 2048, medium: 8192, high: 24_576, xhigh: 32_768, max: 48_000 }.freeze
      MIN_BUDGET = 1024
      # A 400 refusing adaptive thinking or its effort.
      ADAPTIVE_REFUSED_RE = /adaptive|output_config|effort/i
      CACHE_CONTROL_RE = /cache_control/i
      # A 400 refusing `thinking: disabled` and naming the form that model
      # takes for off: "To turn thinking off on this model, send "thinking":
      # {"type": "between_tools"} instead of {"type": "disabled"}" (Claude 5.x).
      THINKING_OFF_FORM_RE = /between_tools/i
      # A 400 refusing the thinking display field: its path (pydantic:
      # "thinking.adaptive.display"), or the field named as unknown or not
      # permitted. Not an error that only echoes the input
      # (input_value={'type': 'adaptive', 'display': ...}).
      DISPLAY_RE = /thinking\.[\w.]*\bdisplay\b|
                    (?:unknown|unexpected|unrecognized|extra|invalid)\s+(?:field|parameter|key|input)s?\W{0,4}display\b|
                    \bdisplay\W{0,4}(?:extra\s+inputs\s+are\s+not\s+permitted|is\s+not\s+(?:permitted|allowed|supported))/xi
      # "max_tokens: 200000 > 128000, which is the maximum allowed number of output tokens for …"
      OUTPUT_CAP_RE = /max_tokens`?:?\s*\d+\s*>\s*(\d+)/i
      # The beta a mid-conversation system message (a tool change) needs.
      INLINE_TOOLS_BETA = "inline-tools-2026-09-15"
      # A 400 refusing a tool change: its block, the beta, or the system role.
      TOOL_CHANGES_RE = /tool_addition|inline-tools|role.{0,40}system|system.{0,40}role/i
      # A 400 refusing deferred tools or a load by reference.
      TOOL_LOADING_RE = /defer_loading|tool_reference/i
      # A 400 naming a tool's input schema: "tools.3.custom.input_schema: …".
      TOOL_SCHEMA_RE = /tools\.(\d+)\.(?:custom\.)?input_schema/i
      # The deferred tools a request drops for bad schemas, at most.
      MAX_SCHEMA_FIXES = 5
      # max_tokens when default.max_tokens is unset and the model list names
      # none (a listed one is capped by it too).
      DEFAULT_MAX_TOKENS = 64_000
      # chi's OpenAI-only request fields: never sent to a Messages host
      # (configured sampling passes as written).
      DROPPED_OPTIONS = %i[reasoning_effort chat_template_kwargs stream_options prompt_cache_key logprobs top_logprobs
                           max_completion_tokens].freeze

      attr_reader :base_url, :host_name, :api_key_env, :models_ttl, :first_token_timeout, :stream_idle_timeout, :dialect

      # The Messages API root a base URL names: without a trailing / and a
      # trailing /v1 (as ANTHROPIC_BASE_URL), so requests never go to
      # /v1/v1. HostEntry#api_base_url and the bootstrap probe both use it.
      def self.api_root(url) = url.to_s.chomp("/").delete_suffix("/v1")

      # @param entry [HostRegistry::HostEntry]
      def self.for(entry, **)
        new(base_url: entry.api_base_url, host_name: entry.name, api_key_env: entry.api_key_env, auth: entry.auth,
            dialect: entry.dialect, remote: entry.remote?, **)
      end

      # @param base_url [String] the API root without /v1 (HostEntry#api_base_url)
      # @param auth [Symbol, nil] the header the key goes in (ApiKey::SCHEMES);
      #   nil: the dialect's (x-api-key on the standard one)
      # @param dialect [String, nil] the host's dialect: name (Dialect.for)
      # The rest as OpenAIChat#initialize takes them.
      def initialize(base_url:, host_name:, api_key_env: nil, auth: nil, dialect: nil, stream: true, retries: true,
                     timeout: nil, env: ENV, sleeper: nil, retry_policy: nil, models_ttl: DEFAULT_MODELS_TTL, remote: false,
                     first_token_timeout: nil, stream_idle_timeout: nil, purpose: "chat", open_timeout: nil)
        @dialect = Dialect.for(dialect)
        @remote = remote
        @purpose = purpose
        @first_token_timeout = first_token_timeout
        @stream_idle_timeout = stream_idle_timeout
        @base_url = base_url.to_s.chomp("/")
        @host_name = host_name.to_s
        @api_key_env = api_key_env
        @stream = stream
        init_model_listing(models_ttl)
        # The 400 fixes (#refusal_fix): :thinking_form and :output_cap per
        # model, :thinking_display and :cache_control for the host.
        @refusals = RefusalMemo.new
        @binding = AnthropicBindingRecovery.new(refusals: @refusals, host_name: @host_name, budget_form: method(:budget_form?))
        @http = build_http(timeout: timeout, open_timeout: open_timeout, retries: retries, retry_policy: retry_policy,
                           sleeper: sleeper, first_token_timeout: first_token_timeout,
                           stream_idle_timeout: stream_idle_timeout,
                           api_key: ApiKey.for(api_key_env, host: @host_name, env: env, scheme: auth || @dialect.auth),
                           diagnosis_header: AnthropicBindingRecovery::DIAGNOSIS_HEADER)
      end

      # The same contract as OpenAIChat#chat; +messages+ are ChatLoop's
      # OpenAI-shaped wire messages.
      # @return [ChatResponse]
      def chat(messages:, model:, tools: [], cancel_controller: nil, on_delta: nil, on_retry: nil, options: {},
               session_id: nil)
        fixed = []
        recovery = AnthropicBindingRecovery::Recovery.new(tried: [])
        shown = false
        begin
          # A rebuilt body (a refusal fix's retry) keeps the recovery.
          body, stripped = @binding.recovered_body(request_body(messages, tools, model, options), recovery)
          headers = beta_headers(body, recovery)
          request = post_request("#{@base_url}/v1/messages", body, session_id: session_id, extra_headers: headers)
          log_fields = { model: model, purpose: @purpose, sampling: sampling_summary(body), cache: cache_summary(body) }
          response, transformations =
            if @stream
              chat_streamed(request, cancel_controller, on_delta, on_retry, log_fields, -> { shown = true })
            else
              chat_once(request, cancel_controller, log_fields)
            end
          recovery.step ? @binding.with_thinking_drop(response, recovery, body, stripped, transformations, model) : response
        rescue BadRequest => e
          # Only before anything was shown: a mid-stream error must not
          # repeat its deltas.
          if !shown && @binding.advance(e, body, recovery, model)
            recovery.tried << recovery.step
            retry
          end

          fix = refusal_fix(e, body, model)
          raise if fix.nil? || fixed.include?(fix)
          raise if fix.is_a?(Array) && fixed.count { |done| done.is_a?(Array) } >= MAX_SCHEMA_FIXES

          fixed << fix
          retry
        end
      end

      # A provider on the network: no llama.cpp /props to ask for the window.
      def remote? = @remote

      # The response's blocks go back verbatim (ChatLoop#wire_messages
      # copies a model entry's anthropic_content onto its wire message).
      def replays_content? = true

      # true when a streamed event (as #chat's on_delta gets it) carries
      # part of a tool call.
      def tool_call_delta?(payload) = AnthropicAssembly.tool_call_delta?(payload)

      # The request fields a thinking +level+ (Thinking::LEVELS) adds on this
      # wire: default nothing (the provider's own default), off
      # `thinking: disabled`, low/medium/high adaptive thinking at that
      # effort, shown the dialect's way (summarized; no display field on a
      # dialect that has none).
      # @return [Hash] frozen
      def thinking_fields(level)
        case level
        when :off then { thinking: { type: "disabled" }.freeze }.freeze
        when *Thinking::EFFORTS
          thinking = { type: "adaptive", display: @dialect.thinking_display }.compact.freeze
          { thinking: thinking, output_config: { effort: level.to_s }.freeze }.freeze
        else {}.freeze
        end
      end

      # The thinking fields for a short side answer (a recap, ctx.ask_model,
      # a triage) from a model that refused thinking off: an always-thinking
      # model can't skip it, so it thinks at low effort (IdleClient leaves
      # room for the answer).
      # @return [Hash] frozen
      def thinking_off_refused_fields = thinking_fields(:low)

      # Whether requests for +model+ declare the tools a session reaches but
      # doesn't declare deferred (defer_loading), loaded by reference from
      # a find_tools result (ChatLoop#tool_definitions, AnthropicWire): the
      # dialect's tool_loading, unless the host refused it for +model+.
      def loads_tools?(model) = @dialect.tool_loading && !@refusals.refused?(:tool_loading, model.to_s)

      # Whether requests for +model+ take a mid-conversation tool change (a
      # system message with tool_addition blocks, INLINE_TOOLS_BETA): where
      # tools load, unless the host refused changes for +model+.
      def tool_changes?(model) = loads_tools?(model) && !@refusals.refused?(:tool_changes, model.to_s)

      # Whether +model+ gets the budget form (it refused adaptive thinking).
      def budget_form?(model) = @refusals.refused?(:thinking_form, model.to_s)

      # Whether this client's chat requests for +model+ count as carrying a
      # remote host's prompt-cache breakpoints, so its cache has a TTL
      # (cache.ttl; the peer mail's cold hold): a Claude model on a remote
      # host whose dialect sends them (#request_body's cache) and didn't
      # refuse them. A local Messages server (no remote TTL) and a
      # non-Claude model don't.
      def cache_breakpoints?(model)
        @remote && @purpose == "chat" && PromptCache.claude?(model) && @dialect.cache_breakpoints &&
          !@refusals.refused?(:cache_control)
      end

      # The host's models, every page: GET {base}/v1/models with
      # limit=1000 and after_id paging (has_more/last_id). Anthropic's shape
      # (max_input_tokens, max_tokens, capabilities) and the OpenAI shape a
      # gateway or Splash serves here are both read (ModelListing).
      # @return [Array<ModelInfo>]
      # @param cancel_controller [CancellationController, nil] a Stop cuts it
      def list_models(cancel_controller: nil)
        list_model_pages(headers: { "anthropic-version" => API_VERSION }, cancel_controller: cancel_controller) do |after|
          URI("#{@base_url}/v1/models?#{URI.encode_www_form({ limit: 1000, after_id: after }.compact)}")
        end
      end

      private

      # Anthropic lists the window as max_input_tokens; else the fields an
      # OpenAI-shaped list carries.
      def window_of(raw)
        window = raw["max_input_tokens"]
        window.is_a?(Integer) && window.positive? ? window : super
      end

      # The Messages body: model, max_tokens, the system blocks, the
      # messages, the stream flag, the tools (tool_choice auto with them),
      # then the options as Messages takes them (chi's OpenAI-only fields
      # dropped; a null drops a field).
      def request_body(messages, tools, model, options)
        options = (options || {}).to_h.transform_keys(&:to_sym).except(*DROPPED_OPTIONS)
        options = budget_form(options) if budget_form?(model)
        options = thinking_between_tools(options) if @refusals.refused?(:thinking_off_form, model.to_s)
        options = without_display(options) if @refusals.refused?(:thinking_display)
        cache = PromptCache.control if @purpose == "chat" && @dialect.cache_breakpoints && !@refusals.refused?(:cache_control)
        tools = without_refused_tools(tools, model)
        deferred = Array(tools).filter_map { |tool| tool.dig(:function, :name).to_s if tool[:defer_loading] }
        translated = AnthropicWire.translate(messages, cache: cache, deferred: deferred)
        max_tokens = options.delete(:max_tokens) || default_max_tokens(model)
        output_cap = @refusals[:output_cap, model.to_s]
        max_tokens = [max_tokens, output_cap].min if output_cap
        body = { model: model, max_tokens: max_tokens }
        body[:system] = translated.system unless translated.system.empty?
        body[:messages] = tool_changes?(model) ? translated.messages : translated.messages.reject { |m| m[:role] == "system" }
        body[:stream] = @stream
        unless Array(tools).empty?
          body[:tools] = AnthropicWire.tools(tools)
          body[:tool_choice] = { type: "auto" }
        end
        with_budget_room(body.merge(options).compact)
      end

      # +tools+ without the deferred ones the host refused for +model+: all
      # of them after a :tool_loading refusal, else the ones whose schema
      # it refused. A find result that loaded one then references only the
      # rest (AnthropicWire renders references for this request's deferred
      # names), so no reference is left without its tool.
      def without_refused_tools(tools, model)
        return Array(tools).reject { |tool| tool[:defer_loading] } if @refusals.refused?(:tool_loading, model.to_s)

        bad = Array(@refusals[:tool_schema, model.to_s])
        return tools if bad.empty?

        Array(tools).reject { |tool| tool[:defer_loading] && bad.include?(tool.dig(:function, :name).to_s) }
      end

      # Adaptive thinking at a level as the budget form: thinking enabled
      # with BUDGETS' budget (medium without an effort), shown as asked (no
      # display when it asked none), and no effort (a model without
      # adaptive thinking may take none).
      def budget_form(options)
        thinking = options[:thinking].is_a?(Hash) ? options[:thinking].transform_keys(&:to_sym) : nil
        return options unless thinking && thinking[:type].to_s == "adaptive"

        config = options[:output_config].is_a?(Hash) ? options[:output_config].transform_keys(&:to_sym) : {}
        budget = BUDGETS.fetch(config[:effort].to_s.to_sym, BUDGETS[:medium])
        config = config.except(:effort)
        options.merge(thinking: { type: "enabled", budget_tokens: budget, display: thinking[:display] }.compact,
                      output_config: config.empty? ? nil : config)
      end

      # +options+ with thinking off as the form such a model takes:
      # `thinking: {type: "between_tools"}` where `disabled` was asked (a
      # model that refused `disabled`).
      def thinking_between_tools(options)
        thinking = options[:thinking]
        return options unless thinking.is_a?(Hash) && thinking.transform_keys(&:to_sym)[:type].to_s == "disabled"

        options.merge(thinking: thinking.transform_keys(&:to_sym).merge(type: "between_tools"))
      end

      # +options+ with no thinking.display (the host refused the field).
      def without_display(options)
        thinking = options[:thinking]
        return options unless thinking.is_a?(Hash)

        options.merge(thinking: thinking.transform_keys(&:to_sym).except(:display))
      end

      # Messages wants max_tokens > budget_tokens (and a budget of at least
      # MIN_BUDGET): a budget without that room is lowered to leave
      # MIN_BUDGET for the answer; below MIN_BUDGET itself, max_tokens is
      # raised to 2 * MIN_BUDGET with the smallest budget.
      def with_budget_room(body)
        thinking = body[:thinking]
        return body unless thinking.is_a?(Hash) && thinking[:budget_tokens].is_a?(Integer)

        budget = thinking[:budget_tokens]
        max_tokens = body[:max_tokens].to_i
        return body if max_tokens > budget + MIN_BUDGET

        budget = max_tokens - MIN_BUDGET
        if budget < MIN_BUDGET
          budget = MIN_BUDGET
          max_tokens = 2 * MIN_BUDGET
        end
        body.merge(max_tokens: max_tokens, thinking: thinking.merge(budget_tokens: budget))
      end

      # What a 400 for +body+ changes (remembered), or nil: the error goes
      # on as it is.
      def refusal_fix(error, body, model)
        return nil if error.context_overflow? || error.status != 400 || body.nil?
        # Those are the loop's (a sampling field) or P3's (signatures,
        # binding controls): a mention of "effort" in them is no form refusal.
        return nil if error.sampling_refused? || error.thinking_signature? || error.thinking_binding_unsupported?

        detail = error.detail.to_s
        # Before the adaptive check: the refused field's path
        # ("thinking.adaptive.display") names adaptive too.
        if !@refusals.refused?(:thinking_display) && body[:thinking].is_a?(Hash) && body[:thinking].key?(:display) &&
           DISPLAY_RE.match?(detail)
          @refusals.remember(:thinking_display)
          Log.info(:http, "thinking_display_refused", host: @host_name, detail: detail[0, 200])
          :thinking_display
        elsif body.dig(:thinking, :type) == "adaptive" && ADAPTIVE_REFUSED_RE.match?(detail)
          @refusals.remember(:thinking_form, model.to_s)
          Log.info(:http, "thinking_form_switched", host: @host_name, model: model.to_s, to: "budget", detail: detail[0, 200])
          :thinking_form
        elsif body.dig(:thinking, :type) == "disabled" && THINKING_OFF_FORM_RE.match?(detail)
          @refusals.remember(:thinking_off_form, model.to_s)
          Log.info(:http, "thinking_off_form_switched", host: @host_name, model: model.to_s, to: "between_tools",
                                                        detail: detail[0, 200])
          :thinking_off_form
        elsif !@refusals.refused?(:cache_control) && CACHE_CONTROL_RE.match?(detail) && cache_summary(body)
          @refusals.remember(:cache_control)
          Log.info(:http, "cache_control_refused", host: @host_name, detail: detail[0, 200])
          :cache_control
        elsif changes?(body) && !@refusals.refused?(:tool_changes, model.to_s) && TOOL_CHANGES_RE.match?(detail)
          @refusals.remember(:tool_changes, model.to_s)
          Log.info(:http, "tool_changes_refused", host: @host_name, model: model.to_s, detail: detail[0, 200])
          :tool_changes
        elsif (tool = refused_schema_tool(detail, body))
          @refusals.add(:tool_schema, model.to_s, tool)
          Log.info(:http, "tool_schema_refused", host: @host_name, model: model.to_s, tool: tool, detail: detail[0, 200])
          [:tool_schema, tool]
        elsif !@refusals.refused?(:tool_loading, model.to_s) && TOOL_LOADING_RE.match?(detail) && loads?(body)
          @refusals.remember(:tool_loading, model.to_s)
          Log.info(:http, "tool_loading_refused", host: @host_name, model: model.to_s, detail: detail[0, 200])
          :tool_loading
        elsif (cap = detail[OUTPUT_CAP_RE, 1]&.to_i) && cap.positive? && body[:max_tokens].to_i > cap
          @refusals.remember(:output_cap, model.to_s, cap)
          Log.info(:http, "output_cap", host: @host_name, model: model.to_s, max_tokens: cap)
          :max_tokens
        end
      end

      # The deferred tool a 400 names by its input_schema's path, or nil.
      def refused_schema_tool(detail, body)
        index = detail[TOOL_SCHEMA_RE, 1] or return nil
        tool = Array(body[:tools])[index.to_i]
        tool[:name] if tool.is_a?(Hash) && tool[:defer_loading]
      end

      # Whether +body+ carries a tool change (a system message).
      def changes?(body) = Array(body[:messages]).any? { |message| message[:role] == "system" }

      # The anthropic-beta header: the binding beta on a drop_block step,
      # INLINE_TOOLS_BETA with a tool change; both comma-joined.
      def beta_headers(body, recovery)
        betas = []
        betas << AnthropicBindingRecovery::BINDING_BETA if recovery.step == :drop_block
        betas << INLINE_TOOLS_BETA if changes?(body)
        betas.empty? ? {} : { "anthropic-beta" => betas.join(",") }
      end

      # Whether +body+ declares a deferred tool or loads one by reference.
      def loads?(body)
        return true if Array(body[:tools]).any? { |tool| tool[:defer_loading] }

        JSON.generate(body[:messages]).include?('"tool_reference"')
      end

      # The model list's max_tokens for +model+ (capped), else the cap.
      def default_max_tokens(model)
        listed = listed_model(model)&.raw&.dig("max_tokens")
        listed.is_a?(Integer) && listed.positive? ? [listed, DEFAULT_MAX_TOKENS].min : DEFAULT_MAX_TOKENS
      rescue StandardError
        DEFAULT_MAX_TOKENS
      end

      # The log line's cache= : on for breakpoints with the default TTL, 1h
      # for cache.ttl 1h, nil for none.
      def cache_summary(body)
        controls = [*Array(body[:system]), *Array(body[:messages]).flat_map { |m| Array(m[:content]) }]
                   # both-keys: chi builds a block with symbols, a saved provider block has strings
                   .filter_map { |block| block.is_a?(Hash) && (block[:cache_control] || block["cache_control"]) }
        return nil if controls.empty?

        controls.any? { |control| control[:ttl] == "1h" } ? "1h" : "on"
      end

      def sampling_summary(body)
        SamplingSettings.log_text(body.except(:model, :system, :messages, :stream, :tools, :tool_choice))
      end

      def chat_once(request, cancel_controller, log_fields)
        response = @http.fetch(URI(request.uri.to_s), request, cancel_controller: cancel_controller, log_fields: log_fields)
        body = parse_json(response.body, "chat response")
        error = ProviderErrors.from_error_body(response.body.to_s, host: @host_name)
        raise error if error
        raise ProtocolError.new("#{@host_name}: no content in the Messages response", host: @host_name) unless message?(body)

        assembly = AnthropicAssembly.from_message(body)
        [assembly.response, assembly.input_transformations]
      end

      def message?(body) = body.is_a?(Hash) && body["content"].is_a?(Array)

      # The SSE stream: each `data:` event goes through the assembly (the
      # `event:` lines are not needed, so a gateway that drops them works);
      # on_delta gets every event but pings, with its text and reasoning;
      # +on_shown+ hears each event that shows something. Returns the
      # response and the message's input_transformations.
      def chat_streamed(request, cancel_controller, on_delta, on_retry, log_fields, on_shown = nil)
        last = nil
        response = stream_assembled(request, cancel_controller, on_retry, log_fields, new_assembly: AnthropicAssembly.method(:new),
                                                                                      what: "stream event") do |assembly, event, shown|
          last = assembly
          content, reasoning = assembly.add(event)
          if AnthropicAssembly.shows?(event)
            shown.call
            on_shown&.call
          elsif AnthropicAssembly.ending?(event)
            shown.call(ending: true)
          end
          on_delta&.call(content: content, reasoning: reasoning, payload: assembly.with_usage(event)) unless event["type"] == "ping"
        end
        [response, last&.input_transformations || []]
      end

      # +extra_headers+ go after the defaults (the binding beta).
      def post_request(url, body, session_id: nil, extra_headers: {})
        headers = { "anthropic-version" => API_VERSION }
        unless session_id.to_s.empty?
          headers["Session-Id"] = session_id.to_s
          headers[@dialect.session_header] = session_id.to_s if @dialect.session_header
        end
        json_post(url, body, headers.merge(extra_headers))
      end
    end
  end
end
