# frozen_string_literal: true

require "net/http"
require "json"
require "uri"
require_relative "config"
require_relative "cancellation_controller"
require_relative "llm/http"
require_relative "llm/utf8_scrub"
require_relative "vision_context"
require_relative "vision_support"
require_relative "sampling_settings"

module Samagotchi
  # Thin HTTP client for llama.cpp's native /completion endpoint (chi's
  # raw-prompt loop; any other server is a chat host, api: openai).
  # Configured by the server.* settings (Samagotchi::Config):
  #   server.host  (default: localhost)
  #   server.port  (default: 8080)
  #   server.open_timeout (default: 10 seconds)
  #   server.read_timeout (default: 600 seconds)
  class Client
    # The shared HTTP layer's errors, under their old names.
    RequestCancelled = LLM::RequestCancelled
    RetryExhausted = LLM::RetryExhausted

    # The /props probe runs before a turn's generation, so it gets a short
    # budget and no retry (see #server_props).
    CONTEXT_WINDOW_PROBE_OPEN_TIMEOUT = 1
    CONTEXT_WINDOW_PROBE_READ_TIMEOUT = 2
    # Seconds a probe that got no answer (refused, timed out) is remembered:
    # a down or hung server then costs one probe per window, not one per
    # generation, and a new turn doesn't ask again at once. A request to the
    # host that succeeds drops the remembered failure (see
    # #clear_props_failures!).
    PROPS_FAILURE_TTL = 30

    # llama.cpp's native API: the name in error lines (when the host has
    # none) and its endpoints. llama.cpp's /props carries the per-slot
    # n_ctx (-c split across --parallel slots) and the chat template.
    LABEL = "llama.cpp"
    COMPLETION_PATH = "/completion"
    MODELS_PATH = "/models"
    PROPS_PATH = "/props"

    # One /props cache per host per process. A host has more than one Client
    # in a run (the registry's, a rebuilt HostRegistry's, the Engines of a
    # TUI and a spec): with a cache each, every one of them asks /props for
    # the same server. Keyed by the host's base URL (scheme://host:port), so
    # two Clients of the same server share the answers their turns read.
    # Entries live for the process: they are the same small hash per host
    # (answers by model, failures by model with their timestamps).
    @props_store = {}
    @props_store_mutex = Mutex.new

    class << self
      # The shared props entry for a host's base URL:
      # { answers: { model => ServerProps }, failures: { model => [props, at] },
      #   mutex: Mutex }. The caller may hold the entry's own mutex.
      def props_entry(base_url)
        @props_store_mutex.synchronize { @props_store[base_url] ||= { answers: {}, failures: {}, mutex: Mutex.new } }
      end

      # Forget every host's answers and failures. Specs call it per example
      # (the store outlives one); nothing in a run does.
      def reset_props_store!
        @props_store_mutex.synchronize { @props_store.clear }
      end
    end

    # The context window (n_ctx) in a /props body, or nil.
    def self.context_window_from(body)
      n_ctx = body.is_a?(Hash) ? body.dig("default_generation_settings", "n_ctx") : nil
      n_ctx.is_a?(Integer) && n_ctx.positive? ? n_ctx : nil
    end

    # Why the stream stopped, from its last payload, as an OpenAI finish
    # reason ("length" for the token cap or a full context, "stop"
    # otherwise); nil for a payload that doesn't say. llama.cpp's
    # /completion names it stop_type ("limit", "eos", "word").
    def self.finish_reason_from(payload)
      return nil unless payload.is_a?(Hash)

      case payload["stop_type"]
      when "limit" then "length"
      when "eos", "word" then "stop"
      end
    end

    # The request's `model` field: the selector verbatim, nil (omit the
    # field) when blank.
    def self.model_for_payload(model)
      value = model.to_s.strip
      value.empty? ? nil : value
    end

    # One /props probe's outcome. `answered?` is false when the probe failed:
    # a network error, a timeout, a turn's cancel or any non-200 (llama.cpp answers 503 while
    # it loads a model). `body` is the parsed JSON of a 200, or nil when it
    # isn't JSON. `code` is the HTTP status, nil when none came (a 404 says
    # there is no /props, a 503 only that it can't say now).
    ServerProps = Data.define(:body, :status, :code) do
      def initialize(code: nil, **) = super

      def answered?
        status == :ok
      end
    end

    # Moved to its own file; the old name keeps working.
    CancellationController = Samagotchi::CancellationController

    PROBE_CANCEL_KEY = :samagotchi_probe_cancel

    # The cancel a /props probe made on this thread listens to: a turn sets
    # its own (Engine#run_turn), so a Stop cuts the probes it makes before
    # its first request. Probes on other threads (chi self, /model, a
    # status snapshot) have none and run to their timeout.
    def self.probe_cancel = Thread.current[PROBE_CANCEL_KEY]

    # Sets this thread's probe cancel; returns the one it replaces.
    def self.swap_probe_cancel(controller)
      previous = Thread.current[PROBE_CANCEL_KEY]
      Thread.current[PROBE_CANCEL_KEY] = controller
      previous
    end

    # @param sleeper [#call, nil] waits between retries (specs pass a no-op)
    # @param scheme [String, nil] "https" for a TLS server (default http)
    # @param first_token_timeout [Numeric, nil] seconds a completion may take
    #   to stream its first text (LLM::HTTP); nil: no limit
    # @param stream_idle_timeout [Numeric, nil] seconds a completion that
    #   streamed text may go without more (LLM::HTTP); nil: no limit
    # @param name [String, nil] the host's config name, for error lines
    #   (default: LABEL)
    # @param api_key_env [String, nil] the variable holding the host's API
    #   key (llama.cpp's --api-key), sent as a bearer token on every request;
    #   nil sends no Authorization header
    # @param auth [Symbol, nil] the header the key goes in (LLM::ApiKey::SCHEMES;
    #   HostEntry#auth_scheme), nil: Bearer
    # @param env [Hash] where the key variable is read
    def initialize(host: nil, port: nil, open_timeout: nil, read_timeout: nil, sleeper: nil, scheme: nil,
                   first_token_timeout: nil, stream_idle_timeout: nil, name: nil, api_key_env: nil, auth: nil, env: ENV)
      # Unified config precedence: CLI > ENV > file > default (via Samagotchi::Config)
      @host          = host || Samagotchi::Config.get("server.host")
      @port          = (port || Samagotchi::Config.get("server.port")).to_i
      @scheme        = scheme || "http"
      @open_timeout  = Samagotchi::Config.positive_seconds("server.open_timeout", open_timeout)
      @read_timeout  = Samagotchi::Config.positive_seconds("server.read_timeout", read_timeout)
      # This host's process-wide /props entry (see self.props_entry): its
      # answers and failures are shared with every other Client of the same
      # server.
      @props_entry = self.class.props_entry("#{@scheme}://#{@host}:#{@port}")
      @props_cache = @props_entry[:answers]
      @props_failures = @props_entry[:failures]
      @props_mutex = @props_entry[:mutex]
      @first_token_timeout = first_token_timeout
      @stream_idle_timeout = stream_idle_timeout
      @host_name = name
      @label = name.to_s.empty? ? LABEL : name.to_s
      @http = LLM::HTTP.new(label: @label, open_timeout: @open_timeout, read_timeout: @read_timeout,
                            sleeper: sleeper, first_token_timeout: first_token_timeout,
                            stream_idle_timeout: stream_idle_timeout,
                            api_key: LLM::ApiKey.for(api_key_env, host: @label, env: env, scheme: auth))
    end

    # Seconds a completion may take to stream its first text, or nil.
    attr_reader :first_token_timeout

    # Seconds a completion that streamed text may go without more, or nil.
    attr_reader :stream_idle_timeout

    # The host's config name, or nil when built without one.
    attr_reader :host_name

    # Send a raw prompt and return the model's completion text.
    #
    # llama.cpp can stream completion chunks as newline-delimited `data: {...}`
    # records. We consume that stream and still return a single joined string so
    # the rest of the harness API stays unchanged.
    #
    # @param prompt      [String]        full formatted prompt string
    # @param stop        [Array<String>] stop sequences
    # @param n_predict   [Integer, nil]  optional max tokens to generate
    # @param model       [String, nil]   optional llama.cpp model identifier
    # @param on_chunk    [Proc, nil]     optional callback per streamed chunk
    # @param cancel_controller [CancellationController, nil] cancellation source for in-flight requests
    # @param on_retry    [Proc, nil]     optional callback before retry sleep
    # @param images      [Array<String>] base64 images, one per
    #   ImagePlan::NATIVE_PLACEHOLDER in the prompt (llama.cpp only)
    # @param sampling    [Hash]          request fields to add (SamplingSettings):
    #   temperature, penalties, …; they can't replace the fields above
    # @param slot        [Integer, nil]  llama.cpp only: the slot (`id_slot`)
    #   this request runs on. PromptWarmup's pin, and only while a warm-up
    #   still runs there: a request pinned to a slot the server has since
    #   cleared skips its prompt cache and prefills everything again
    # @param cache_prompt [Boolean] llama.cpp only: false prefills the whole
    #   prompt, reusing nothing cached (a malformed generation's retry)
    # @return [String] the generated text
    def complete(prompt, stop: [], n_predict: nil, model: nil, on_chunk: nil, cancel_controller: nil, on_retry: nil,
                 images: [], sampling: {}, slot: nil, cache_prompt: true)
      images = Array(images)
      request = { stop: stop, n_predict: n_predict, model: model, sampling: sampling, slot: slot, cache_prompt: cache_prompt }
      return stream_completion(LLM::Utf8Scrub.call(prompt), request, on_chunk, cancel_controller, on_retry) if images.empty?

      # The media marker is random per server process: a restart between the
      # /props read and the request makes the prompt fail to tokenize, so
      # the marker is read again once.
      attempts = 0
      begin
        attempts += 1
        payload_prompt = { prompt_string: LLM::Utf8Scrub.call(prompt.gsub(ImagePlan::NATIVE_PLACEHOLDER, media_marker!(model))),
                           multimodal_data: images }
        stream_completion(payload_prompt, request, on_chunk, cancel_controller, on_retry)
      rescue LLM::BadRequest => e
        raise unless attempts == 1 && e.message.include?("Failed to tokenize prompt")

        invalidate_context_window!
        retry
      end
    end

    OPENAI_API_HINT = "does this host speak the OpenAI API? set `api: openai` on it"

    # What a warm-up (#warm_up) did: the slot it ran on and the server's
    # counts (tokens reused from the cache, tokens prefilled, prefill ms).
    Warmup = Data.define(:slot, :cache_n, :prompt_n, :prompt_ms)

    # Prefill +prompt+ and keep it in the server's cache, so the next
    # request that starts with it only prefills what follows (PromptWarmup:
    # the turn-end warm-up). One non-streamed request generating one token
    # (n_predict 0 does the same on current builds, 1 on every one): no
    # retries, no first-token limit, no stream events. Errors are raised.
    # @param slot [Integer, nil] the slot to run on (`id_slot`): the one the
    #   last request used, which still holds its state
    # @param images [Array<String>] as #complete's
    # @return [Warmup]
    def warm_up(prompt, model: nil, slot: nil, images: [])
      images = Array(images)
      text = LLM::Utf8Scrub.call(images.empty? ? prompt : prompt.gsub(ImagePlan::NATIVE_PLACEHOLDER, media_marker!(model)))
      payload = { prompt: images.empty? ? text : { prompt_string: text, multimodal_data: images },
                  n_predict: 1, cache_prompt: true, stream: false }
      payload[:id_slot] = slot if slot.is_a?(Integer)
      model_name = Client.model_for_payload(model)
      payload[:model] = model_name if model_name
      uri = completion_uri
      request = Net::HTTP::Post.new(uri)
      request["Content-Type"] = "application/json"
      request.body = payload.to_json
      response = @http.fetch(uri, request, retries: false, log_fields: { model: model, purpose: "warmup" })
      body = JSON.parse(response.body.to_s)
      timings = body["timings"].is_a?(Hash) ? body["timings"] : {}
      Warmup.new(slot: body["id_slot"], cache_n: timings["cache_n"], prompt_n: timings["prompt_n"],
                 prompt_ms: timings["prompt_ms"]&.round)
    end

    # Whether llama.cpp's slot +slot+ is processing a request now (GET
    # /slots, its is_processing): :busy or :idle. nil when unknown: no slot,
    # the endpoint off (--no-slots), a slot it doesn't
    # list, a bad body or a network error. One quick attempt (PromptWarmup:
    # a warm-up pinned to a busy slot waits behind that request, and the
    # next turn behind the warm-up).
    # @return [Symbol, nil]
    def slot_status(slot, model: nil)
      return nil unless slot.is_a?(Integer)

      model = model.to_s.strip
      query = model.empty? ? "" : "?#{URI.encode_www_form(model: model)}"
      uri = URI("#{@scheme}://#{@host}:#{@port}/slots#{query}")
      response = @http.fetch(uri, Net::HTTP::Get.new(uri), retries: false, check_status: false,
                                  log_fields: { purpose: "slots" },
                                  open_timeout: CONTEXT_WINDOW_PROBE_OPEN_TIMEOUT,
                                  read_timeout: CONTEXT_WINDOW_PROBE_READ_TIMEOUT)
      return nil unless response.code.to_s == "200"

      entry = Array(JSON.parse(response.body.to_s)).find { |s| s.is_a?(Hash) && s["id"] == slot }
      return nil unless entry&.key?("is_processing")

      entry["is_processing"] == true ? :busy : :idle
    rescue StandardError
      nil
    end

    private def stream_completion(prompt, fields, on_chunk, cancel_controller, on_retry)
      uri = completion_uri
      request = Net::HTTP::Post.new(uri)
      request["Content-Type"] = "application/json"
      request.body = completion_payload(prompt, **fields).to_json
      model = fields[:model]

      result = +""
      reset_on_retry = lambda do |event|
        # The retry streams the answer from the start again.
        result = +""
        on_retry&.call(**event)
      end
      @http.stream_lines(uri, request, cancel_controller: cancel_controller, on_retry: reset_on_retry,
                                       on_network_error: ->(_error) { invalidate_context_window! },
                                       log_fields: { model: model, purpose: "chat",
                                                     sampling: SamplingSettings.log_text(sendable_sampling(fields[:sampling])) }) do |line, shown|
        parsed_chunk = parse_stream_line(line)
        next unless parsed_chunk

        content, payload = parsed_chunk
        shown.call unless content.to_s.empty?
        result << content
        next unless on_chunk

        chunk = { content: content, payload: payload }
        finish_reason = Client.finish_reason_from(payload)
        chunk[:finish_reason] = finish_reason if finish_reason
        on_chunk.call(**chunk)
      end
      # The host answered: a /props probe that failed while it was down (or
      # loading) is no longer true, so the next turn asks it again instead
      # of reusing the failure for the rest of its PROPS_FAILURE_TTL.
      clear_props_failures!
      result
    rescue LLM::BadRequest => e
      raise unless e.status == 404

      # No native /completion here: likely an OpenAI-compatible server.
      raise LLM::BadRequest.new(e.message, host: e.host, status: e.status, attempts: e.attempts, hint: OPENAI_API_HINT)
    rescue RequestCancelled, LLM::ProviderError
      raise
    rescue StandardError => e
      raise "#{LABEL} request failed (#{@host}:#{@port}): #{e.message}"
    end

    # The running llama.cpp's media marker (/props), or a VisionUnsupported.
    def media_marker!(model)
      marker = VisionSupport.media_marker(server_props(model: model))
      return marker if marker

      raise LLM::VisionUnsupported.new("#{@label}: can't reach /props for the media marker", host: @label)
    end

    def list_models
      uri = URI("#{@scheme}://#{@host}:#{@port}#{MODELS_PATH}")
      response = @http.fetch(uri, Net::HTTP::Get.new(uri), log_fields: { purpose: "models" })
      clear_props_failures!
      parsed = JSON.parse(response.body.to_s)
      parsed.fetch("data", parsed)
    rescue LLM::ProviderError
      raise
    rescue StandardError => e
      raise "#{LABEL} model listing failed (#{@host}:#{@port}): #{e.message}"
    end

    # #list_models as one bounded GET: the /props probe's short timeouts, no
    # retry (ServedLookup's turn-start listing: a host that is down fails
    # fast, and the turn's own request says so).
    def list_models_probe
      uri = URI("#{@scheme}://#{@host}:#{@port}#{MODELS_PATH}")
      response = @http.fetch(uri, Net::HTTP::Get.new(uri), retries: false, log_fields: { purpose: "models" },
                                  open_timeout: CONTEXT_WINDOW_PROBE_OPEN_TIMEOUT,
                                  read_timeout: CONTEXT_WINDOW_PROBE_READ_TIMEOUT,
                                  cancel_controller: Client.probe_cancel)
      clear_props_failures!
      parsed = JSON.parse(response.body.to_s)
      parsed.fetch("data", parsed)
    rescue LLM::ProviderError, LLM::RequestCancelled
      raise
    rescue StandardError => e
      raise "#{LABEL} model listing failed (#{@host}:#{@port}): #{e.message}"
    end

    # What the running server says about itself (/props), as a ServerProps.
    # One GET with short
    # timeouts and no retry: it runs before generation and must never hold up
    # a turn. The probe names the model (`?model=`): a llama.cpp router
    # answers a stub without it, and a single-model server ignores it.
    # Whatever the server answers (a non-200 too) is cached per model; a
    # network failure for PROPS_FAILURE_TTL seconds, then the next call asks
    # again. A probe cut by this thread's Client.probe_cancel answers
    # :cancelled, uncached, and the turn's next request ends it. A completion
    # or model list this client gets through clears the failures: a server
    # that just answered is not the down or hung one the window remembered.
    def server_props(model: nil)
      key = model.to_s
      @props_mutex.synchronize do
        return @props_cache[key] if @props_cache.key?(key)

        failed, failed_at = @props_failures[key]
        return failed if failed && monotonic_now - failed_at < PROPS_FAILURE_TTL
      end

      props = probe_props(PROPS_PATH, key)
      @props_mutex.synchronize do
        case props.status
        when :cancelled then nil
        when :network_error then @props_failures[key] = [props, monotonic_now]
        else
          @props_cache[key] = props
          @props_failures.delete(key)
        end
      end
      props
    end

    # The /props answer #server_props already has for +model+, or nil;
    # never asks the server.
    def cached_server_props(model: nil)
      @props_mutex.synchronize { @props_cache[model.to_s] }
    end

    # The context window (tokens) the running server was started with, or nil
    # when the server reports none or the probe fails (see #server_props).
    def context_window(model: nil)
      props = server_props(model: model)
      props&.answered? ? Client.context_window_from(props.body) : nil
    rescue StandardError
      nil
    end

    # Forget cached /props answers for this host: the server may have
    # restarted with another -c, or a model switch may have loaded one with a
    # different window. The host's entry is shared with every Client of the
    # same server, so the clear reaches them all. A recent failure stays
    # until its PROPS_FAILURE_TTL ends: it holds no stale window, and asking
    # a hung server again at every turn's start is what it saves.
    def invalidate_context_window!
      @props_mutex.synchronize { @props_cache.clear }
    end

    private

    def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # The host answered a request: whatever a probe failed with (refused,
    # timed out, 503 while it loaded) is stale, so the next probe asks it
    # again rather than serving the failure for the rest of its
    # PROPS_FAILURE_TTL. A cached answer stays: it was read from the same
    # running server.
    def clear_props_failures!
      @props_mutex.synchronize { @props_failures.clear }
    end

    def probe_props(path, model)
      query = model.empty? ? "" : "?#{URI.encode_www_form(model: model)}"
      uri = URI("#{@scheme}://#{@host}:#{@port}#{path}#{query}")
      response = @http.fetch(uri, Net::HTTP::Get.new(uri), retries: false, check_status: false,
                                  log_fields: { model: model.empty? ? nil : model, purpose: "probe" },
                                  open_timeout: CONTEXT_WINDOW_PROBE_OPEN_TIMEOUT,
                                  read_timeout: CONTEXT_WINDOW_PROBE_READ_TIMEOUT,
                                  cancel_controller: Client.probe_cancel)
      code = response.code.to_i
      return ServerProps.new(body: nil, status: :http_error, code: code) unless code == 200

      ServerProps.new(body: parse_props(response.body), status: :ok, code: code)
    rescue RequestCancelled
      ServerProps.new(body: nil, status: :cancelled)
    rescue StandardError
      ServerProps.new(body: nil, status: :network_error)
    end

    def parse_props(body)
      JSON.parse(body.to_s)
    rescue JSON::ParserError
      nil
    end

    def completion_uri
      URI("#{@scheme}://#{@host}:#{@port}#{COMPLETION_PATH}")
    end

    def completion_payload(prompt, stop:, n_predict:, model:, sampling: {}, slot: nil, cache_prompt: true)
      payload = { prompt: prompt, stop: stop, stream: true }
      # A non-positive cap is dropped, which leaves the length to the server
      # (unbounded): 0 here never means "only process the prompt". The
      # turn-end warm-up (#warm_up) sends its own payload for that reason.
      payload[:n_predict] = n_predict if n_predict && n_predict.to_i.positive?
      model_name = Client.model_for_payload(model)
      payload[:model] = model_name if model_name
      # llama.cpp's default today, sent anyway: chi's next turn relies on it.
      # false only for the retry of a malformed generation (KernelLoop),
      # which a poisoned cache must not produce again.
      payload[:cache_prompt] = cache_prompt != false
      payload[:id_slot] = slot if slot.is_a?(Integer)
      sendable_sampling(sampling).merge(payload)
    end

    # The sampling fields that go out: no nil (nothing to drop here: the
    # server's defaults apply) and none of the reserved request fields.
    def sendable_sampling(sampling)
      (sampling || {}).reject { |key, value| value.nil? || ConfigFile::SAMPLING_RESERVED_KEYS.include?(key.to_s) }
    end

    # Returns [content, payload] for a streamed SSE line, or nil to skip
    # (blank lines, non-data lines, and a `[DONE]` sentinel).
    # Raises the ProviderError of a server's error event.
    def parse_stream_line(line)
      error = LLM::HTTP.sse_error(line, host: @label)
      raise error if error
      return nil if line.empty? || !line.start_with?("data: ")

      data = line.delete_prefix("data: ")
      return nil if data == "[DONE]"

      payload = begin
        JSON.parse(data)
      rescue JSON::ParserError => e
        raise LLM::ProtocolError.new("#{@label}: malformed stream chunk: #{e.message[0, 200]}", host: @label)
      end
      [payload.fetch("content", ""), payload]
    end
  end
end
