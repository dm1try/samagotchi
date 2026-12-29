# frozen_string_literal: true

require "json"
require "uri"
require_relative "llm/adapters"
require_relative "log"
require_relative "side_usage"

module Samagotchi
  # Standalone summarizer for the idle session-recap feature.
  #
  # Asks an OpenAI-compatible /chat/completions endpoint (the local llama.cpp,
  # or a recap host's) through its own adapter (LLM::Adapters.build, by the
  # target's api; OpenAIChat today): one plain request, no
  # tools, no retries, its own timeout. It is NEVER wired into the Engine's
  # kernel/backend, so it shares no engine concurrency. The Engine's idle
  # detector only snapshots session.messages and calls #summarize; this object
  # owns the HTTP boundary and is fully decoupled (configurable base_url + model).
  #
  # The request targets /chat/completions, NOT /completions (a raw
  # completions endpoint loops on gemma think tokens).
  #
  # #summarize raises SummarizeError on any failure; the idle detector isolates
  # that so a failed recap never breaks the active session.
  class IdleClient
    # Raised when summarization fails (server down, timeout, malformed body…).
    class SummarizeError < StandardError; end

    # Whether +error+ (a SummarizeError) is the host refusing the model as
    # not served now (its cause's LLM::BadRequest#model_not_served?): the
    # host swapped models, and a side ask on a served ref re-lists and asks
    # once more.
    def self.not_served?(error)
      cause = error&.cause
      cause.respond_to?(:model_not_served?) && cause.model_not_served? ? true : false
    end

    # What #summarize and #ask return: the text and the model that
    # answered (the server's name for it; nil when the reply names none).
    # +top_logprobs+: the first token's alternatives (LLM::TokenLogprob)
    # when #ask asked for logprobs and the server sent them, else [].
    # +cut_off+: the reply stopped at max_tokens (its finish reason is
    # "length"). #to_s is the text.
    Summary = Data.define(:text, :model, :top_logprobs, :cut_off) do
      def initialize(top_logprobs: [].freeze, cut_off: false, **) = super

      def to_s = text
    end

    DEFAULT_TIMEOUT_SECONDS = 30.0
    # Up to 10 sentences (recap.sentences) need ~350 tokens with thinking off.
    MAX_TOKENS = 512
    # The least max_tokens a side request gets when its model refused
    # thinking off and the adapter asks for a little thinking instead (an
    # always-thinking model on a Messages host): the thinking counts in the
    # limit, so 512 could all go to it and leave no answer.
    THINKING_MAX_TOKENS = 4096
    # Seconds the model list of a local server may take (#splash?).
    LIST_TIMEOUT_SECONDS = 2

    # @param base_url [String] the OpenAI API base, e.g. http://host:8081/v1
    # @param api_key_env [String, nil] the variable holding the host's key
    # @param timeout [Numeric] HTTP request timeout. Kept to the recap's own
    #   wait budget (not the chat's global request_timeout) so an abandoned
    #   summarize thread can't outlive the recap attempt by minutes.
    # @param purpose [String] what the requests are for, in the HTTP log
    #   lines and error messages ("recap", "broadcast")
    # @param label [String] names the requests in error messages ("block-fix
    #   request failed …": an Engine side request's kind); default: +purpose+
    # @param api [Symbol] the wire to talk (LLM::Adapters; IdleTarget#api)
    # @param auth [Symbol, nil] the header the key goes in (IdleTarget#auth)
    # @param dialect [String, nil] a Messages host's dialect (IdleTarget#dialect)
    # @param price [ModelPrice, nil] the model's price on its host
    #   (IdleTarget#price), on each SideUsage the on_usage callbacks get
    # @param control_tokens [Symbol, nil] what its OpenAI adapter does with
    #   control tokens in plain text (IdleTarget#control_tokens); nil: by the
    #   address, as a host without the setting
    def initialize(model:, base_url: nil, api_key_env: nil, timeout: DEFAULT_TIMEOUT_SECONDS, env: ENV, purpose: "recap",
                   label: purpose, api: :openai, auth: nil, dialect: nil, price: nil, control_tokens: nil)
      @model = model
      @price = price
      # A recap is best-effort: one short attempt, no retries. The idle job
      # tries again after the next activity, never on its own. Only the
      # Messages adapter takes a dialect, only the OpenAI one swaps control
      # tokens.
      @chat = LLM::Adapters.build(api: api, base_url: base_url.to_s, host_name: label, api_key_env: api_key_env,
                                  auth: auth, stream: false, retries: false, timeout: timeout, env: env, purpose: purpose,
                                  **(dialect ? { dialect: dialect } : {}),
                                  **(api.to_sym == :openai ? control_tokens_options(control_tokens, base_url, api_key_env, auth, env) : {}))
      return unless api.to_sym == :openai && local?(base_url)

      @lister = lambda do
        LLM::Adapters.build(api: api, base_url: base_url.to_s, host_name: label, api_key_env: api_key_env, auth: auth,
                            retries: false, timeout: [timeout, LIST_TIMEOUT_SECONDS].min, env: env)
      end
    end

    # A client for +target+ (an IdleTarget: a recap's, ctx.ask_model's, a
    # broadcast's triage model), on its api's adapter.
    # @return [IdleClient]
    def self.for(target, **)
      new(model: target.model, base_url: target.base_url, api_key_env: target.api_key_env, api: target.api,
          auth: target.auth, dialect: target.dialect, price: target.price,
          control_tokens: target.control_tokens, **)
    end

    THINK_RE = /<\|think\|.*?\|think\|>/m
    LITERAL_THINK_RE = /\[\[SAMAGOTCHI_LITERAL_THINK_OPEN\]\].*?\[\[SAMAGOTCHI_LITERAL_THINK_CLOSE\]\]/m

    # Strip thinking blocks (gemma <|think|>…, qwen prompt literals) and
    # collapse the blank lines they leave. Shared with IdleRecap's
    # transcript filter.
    def self.strip_thinking(text)
      text.to_s
          .gsub(THINK_RE, "")
          .gsub(LITERAL_THINK_RE, "")
          .gsub(/\n\n+/, "\n")
          .strip
    end

    # +text+ up to its last sentence end (. ! ? plus closing quotes or
    # brackets, then whitespace or the end), or "" when none finished.
    def self.full_sentences(text)
      text.to_s[/\A.*[.!?]["')\]`*]*(?=\s|\z)/m].to_s
    end

    # Summarize an already-built recap prompt: a string (one user message) or
    # a list of chat messages. Returns a Summary of the cleaned prose, or nil
    # when there is nothing to summarize. Any failure raises SummarizeError
    # (the caller isolates it).
    # @return [Summary, nil]
    # +session_id+: the session it is about, sent as the turns send it
    # (Session-Id, a dialect's affinity header), nil for none.
    # +on_usage+: called with the request's SideUsage (kind "recap") once a
    # reply came back, see #ask.
    def summarize(prompt, session_id: nil, on_usage: nil)
      messages = prompt.is_a?(Array) ? prompt : [{ role: "user", content: prompt.to_s.strip }]
      return nil if messages.all? { |m| m[:content].to_s.strip.empty? }

      response = generate(messages, session_id: session_id, on_usage: on_usage)
      cleaned = response.text.to_s.strip
      cleaned.empty? ? nil : Summary.new(text: cleaned, model: answered_by(response))
    rescue SummarizeError
      raise
    rescue StandardError => e
      raise SummarizeError, "recap summarization failed: #{e.class}: #{e.message}"
    end

    # One side answer (a plugin's ctx.ask_model, a broadcast's triage):
    # +messages+ as they are, no tools, thinking off. An answer cut off by
    # +max_tokens+ is kept as it is, marked with "…". Cancelling
    # +cancel_controller+ aborts the request.
    # @param kind [String] what it is for, in the usage log line
    # @param options [Hash] more request body fields (logprobs: true,
    #   top_logprobs: 5)
    # @param session_id [String, nil] the session it is about (#summarize)
    # @param on_usage [#call, nil] called with the request's SideUsage
    #   (+kind+, the counts, the reported cost, the client's price) once a
    #   reply came back, a billed one with no usable text too; never for a
    #   request that got no reply. Its errors are logged, never raised.
    # @return [Summary] the answer ("" when the model said nothing)
    # @raise [SummarizeError] any failure but a cancel; its #cause is an
    #   LLM::BadRequest when the host refused the request (+options+ it
    #   doesn't take, say)
    # @raise [LLM::RequestCancelled] +cancel_controller+ was cancelled
    def ask(messages, max_tokens: MAX_TOKENS, cancel_controller: nil, kind: "ask", options: {}, session_id: nil, on_usage: nil)
      response = generate(messages, max_tokens: max_tokens, cancel_controller: cancel_controller, whole_sentences: false,
                                    kind: kind, options: options, session_id: session_id, on_usage: on_usage)
      Summary.new(text: response.text.to_s.strip, model: answered_by(response), top_logprobs: response.top_logprobs,
                  cut_off: response.cut_off)
    rescue SummarizeError, LLM::RequestCancelled
      raise
    rescue StandardError => e
      raise SummarizeError, "the model request failed: #{e.class}: #{e.message}"
    end

    private

    # OpenAIChat's control_tokens: and props:, whose Client is made when
    # /props is asked for (its answers are the process's, by address). Both
    # files are read when needed: the bundles' test kit loads this one
    # without them.
    def control_tokens_options(mode, base_url, api_key_env, auth, env)
      uri = URI(base_url.to_s)
      mode ||= local?(base_url) ? :ask : :keep
      return { control_tokens: mode } unless mode == :ask

      { control_tokens: mode, props: lambda { |model|
        require_relative "client"
        @props_client ||= Client.new(host: uri.host, port: uri.port, scheme: uri.scheme, api_key_env: api_key_env, auth: auth, env: env)
        @props_client.server_props(model: model)
      } }
    rescue URI::Error # no address: the request itself fails and says so
      { control_tokens: :keep }
    end

    # Whether +base_url+ is a server on this machine or network, by its address.
    def local?(base_url)
      require_relative "host_address"
      uri = URI(base_url.to_s)
      !uri.host.nil? && !HostAddress.remote_address?(uri.scheme, uri.host)
    rescue URI::Error
      false
    end

    # Whether a local server's model list says it is a Splash. Asked before
    # each request (another server may have taken the port); a hosted
    # provider is never asked, and no answer counts as no.
    def splash?(cancel_controller)
      return false unless @lister

      @lister.call.list_models(cancel_controller: cancel_controller).any?(&:splash?)
    rescue LLM::RequestCancelled
      raise
    rescue StandardError # degrade-ok: the request goes as to any other host
      false
    end

    # One plain /chat/completions request. Returns a Summary of the cleaned
    # assistant text ("" when there is nothing after stripping), the served
    # model's name (the one asked when the reply names none) and the first token's
    # logprobs. Raises SummarizeError when
    # the reply has neither content nor reasoning_content. Cut off by
    # +max_tokens+, the text keeps its finished sentences (+whole_sentences+)
    # or all of it, with "…".
    def generate(messages, max_tokens: MAX_TOKENS, cancel_controller: nil, whole_sentences: true, kind: "recap", options: {},
                 session_id: nil, on_usage: nil)
      splash = splash?(cancel_controller)
      response = begin
        request(messages, max_tokens, cancel_controller, options, session_id, splash)
      rescue LLM::BadRequest => e
        raise unless e.reasoning_refused? && next_thinking_step

        Log.info(:recap, "thinking_refused", model: @model, step: @thinking_step, detail: e.detail)
        retry
      end
      log_usage(response, kind)
      report_usage(on_usage, response, kind)
      content = response.text
      reasoning = response.reasoning
      raise SummarizeError, "server returned no parseable assistant content" if content.empty? && reasoning.empty?

      cut_off = response.finish_reason == "length"
      # Reasoning cut off by max_tokens is the model's thinking, not a recap
      # (a server that ignores the thinking switch thinks until the limit).
      # Splash never puts an answer there, and may write one thinking token
      # with a budget of 0.
      if content.empty? && (cut_off || splash)
        return Summary.new(text: "", model: answered_by(response), top_logprobs: response.top_logprobs, cut_off: cut_off)
      end

      # Prefer content, fall back to a finished reasoning_content (e.g.
      # Qwen3.6), and strip thinking tokens some models (Qwen, Gemma) leave
      # in the text.
      text = self.class.strip_thinking(content.empty? ? reasoning : content)
      # Cut off by max_tokens: keep the sentences that finished ("" if none).
      text = whole_sentences ? self.class.full_sentences(text) : "#{text}…" if cut_off && !text.empty?
      Summary.new(text: text, model: answered_by(response), top_logprobs: response.top_logprobs, cut_off: cut_off)
    rescue LLM::ProtocolError => e
      raise SummarizeError, "server returned no parseable assistant content (#{e.message})"
    end

    # The model a reply names, else the one asked: a Summary always names one.
    def answered_by(response)
      named = response.model.to_s.strip
      named.empty? ? @model : response.model
    end

    # Log reported request usage when cache counts are present; session
    # side-usage counting is handled separately by #report_usage.
    def log_usage(response, kind)
      usage = response.usage
      fields = usage&.cache_fields || {}
      return if fields.empty?

      Log.info(:recap, "request_usage", kind: kind, model: @model, prompt: fields[:prompt_tokens],
                                        cached: fields[:cached_tokens], cache_write: fields[:cache_write_tokens],
                                        # A cost as written: Log rounds Floats to 3 places.
                                        completion: usage.completion_tokens, cost: usage.cost&.to_s)
    end

    # The request's SideUsage to +on_usage+ (a session counts it in its side
    # line); a reply without counts is one request with zero tokens.
    # Counting never fails the side answer: a callback's error is logged.
    def report_usage(on_usage, response, kind)
      return unless on_usage

      on_usage.call(SideUsage.from_usage(response.usage, kind: kind, model: @model, price: @price))
    rescue StandardError => e
      Log.warn(:recap, "usage_callback_failed", kind: kind, model: @model, error: "#{e.class}: #{e.message}")
    end

    # After a host refused this step's thinking fields: the next step, kept
    # from now on (true), or false when none is left.
    # 1. The host won't turn thinking off (gpt-oss, an always-thinking
    #    model): the adapter's fields for that (none on the OpenAI API, low
    #    effort on Messages).
    # 2. Those refused too (a Messages model that takes no thinking fields
    #    at all): none.
    def next_thinking_step
      step = @thinking_step.to_i
      return false if step >= 2 || (step == 1 && @chat.thinking_off_refused_fields.empty?)

      @thinking_step = step + 1
      true
    end

    def request(messages, max_tokens, cancel_controller, options, session_id, splash)
      fields = thinking_fields(splash)
      max_tokens = [max_tokens, THINKING_MAX_TOKENS].max if @thinking_step == 1 && !fields.empty?
      @chat.chat(messages: messages, model: @model, tools: [], cancel_controller: cancel_controller,
                 options: { max_tokens: max_tokens, **fields, **options }, session_id: session_id)
    end

    # A recap or side answer is short and tool-less: thinking off, whatever
    # the model's level (a reasoning model otherwise spends the budget
    # thinking and the recap stops mid-sentence). Once the host refused
    # that, the adapter's fields for a model that always thinks (with a
    # limit of at least THINKING_MAX_TOKENS when there are any), then none
    # (#next_thinking_step). Splash can't turn some models' thinking off
    # and thinks at low without a refusal, so it also gets a budget of 0;
    # another host may refuse the field.
    def thinking_fields(splash)
      case @thinking_step.to_i
      when 0 then { **@chat.thinking_fields(:off), **(splash ? { thinking_token_budget: 0 } : {}) }
      when 1 then @chat.thinking_off_refused_fields
      else {}
      end
    end
  end
end
