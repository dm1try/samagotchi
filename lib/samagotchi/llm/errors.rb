# frozen_string_literal: true

require "json"
require "time"

module Samagotchi
  module LLM
    # A request stopped by its CancellationController.
    class RequestCancelled < StandardError
      attr_reader :reason

      def initialize(reason = nil)
        @reason = reason
        super("request cancelled")
      end
    end

    # A model server refused or failed a request. Subclasses name the kind
    # (#kind): the UIs print one line per kind, and #retryable? says whether
    # asking again could help.
    #
    #   ConnectionError  no answer (refused, reset, timeout); RetryExhausted,
    #                    ConnectionRefused, TLSError (a handshake that can't
    #                    work: certificate, host name, http vs https)
    #   RateLimited      429, with retry_after when the server says
    #   CreditsHeld      402 "… in-flight requests": credit reserved by other
    #                    requests; a RateLimited, retried after 20 s
    #   OutOfCredits     any other 402; never retried
    #   OverBudget       402 metadata.reason weight_exceeds_budget: the
    #                    request alone exceeds the key's budget; an
    #                    OutOfCredits, never retried
    #   ServerError      5xx, or a mid-stream error event with no status or
    #                    Anthropic error.type
    #   AuthError        401/403, or an API key variable that is not set
    #   BadRequest       other 4xx (a context overflow is one, whatever status;
    #                    so is a model that can't take tools)
    #   VisionUnsupported  a model that can't see images (a BadRequest,
    #                    whatever status; also raised before sending)
    #   ProtocolError    a body that isn't what the API promises
    class ProviderError < StandardError
      attr_reader :host, :status, :retry_after, :diagnosis
      attr_accessor :attempts

      # @param host [String, nil] the host (or server label) that failed
      # @param status [Integer, nil] the HTTP status, when there was one
      # @param retry_after [Float, nil] seconds the server asked to wait
      # @param diagnosis [String, nil] an optional provider diagnosis header
      def initialize(message = nil, host: nil, status: nil, retryable: nil, retry_after: nil, diagnosis: nil, attempts: 1)
        @host = host
        @status = status
        @retryable = retryable.nil? ? default_retryable? : retryable
        @retry_after = retry_after
        @diagnosis = diagnosis
        @attempts = attempts
        super(message)
      end

      def retryable? = @retryable

      def kind = :provider

      # One line for the UIs, e.g. "auth failed for host fw: set FW_KEY".
      def summary = "error from host #{host}: #{detail}"

      # The message without its leading "host: ".
      def detail
        host && message.start_with?("#{host}: ") ? message.delete_prefix("#{host}: ") : message
      end

      private

      def default_retryable? = false
    end

    class ConnectionError < ProviderError
      def kind = :connection

      def summary = "can't reach host #{host}: #{detail}"

      private

      def default_retryable? = true
    end

    class RateLimited < ProviderError
      def kind = :rate_limited

      def summary
        "rate limited by host #{host}: #{detail}#{"; retry after #{retry_after.ceil}s" if retry_after}"
      end

      private

      def default_retryable? = true
    end

    # A 402 that says the account's credit is reserved by requests still in
    # flight (OpenRouter: "This request would exceed your available credits
    # given your current in-flight requests"): it clears once they settle,
    # so it is retried like a 429, after CREDITS_SETTLE_DELAY unless the
    # server says how long.
    class CreditsHeld < RateLimited
      def kind = :credits_held

      def summary = "credits on host #{host} are held by in-flight requests (retry after #{retry_after.to_f.ceil}s)"
    end

    # Any other 402: the account has run out of credits. Never retried.
    class OutOfCredits < ProviderError
      def kind = :credits

      def summary = "out of credits on host #{host}: #{detail}; add credits, then send again"
    end

    # A 402 whose error.metadata.reason is weight_exceeds_budget (OpenRouter):
    # this one request's credit reservation is larger than the key's whole
    # budget, so no amount of waiting lets it through. Never retried, even
    # when the message reads like the in-flight one.
    class OverBudget < OutOfCredits
      def summary = "request too large for the credit budget on host #{host}: #{detail}; " \
                    "lower max_tokens (default.max_tokens) or raise the key's credit limit"
    end

    class ServerError < ProviderError
      def kind = :server

      def summary = "server error from host #{host}: #{detail}"
    end

    class AuthError < ProviderError
      # What to try (LLM::ApiKey), added to the summary.
      attr_accessor :hint

      def kind = :auth

      def summary = "auth failed for host #{host}: #{detail}#{"; #{hint}" if hint}"
    end

    class BadRequest < ProviderError
      TOOLS_HINT = "this model can't use tools, and chi needs them: pick another model (/model) or host"

      # @param hint [String, nil] what to try, added to the summary
      def initialize(message = nil, context_overflow: false, tools_unsupported: false, reasoning_refused: false,
                     thinking_signature: false, thinking_binding_unsupported: false, sampling_refused: false, hint: nil,
                     model_not_served: false, **)
        @sampling_refused = sampling_refused
        @model_not_served = model_not_served
        @context_overflow = context_overflow
        @tools_unsupported = tools_unsupported
        @reasoning_refused = reasoning_refused
        @thinking_signature = thinking_signature
        @thinking_binding_unsupported = thinking_binding_unsupported
        @hint = hint
        super(message, **)
      end

      attr_reader :hint

      # The prompt is larger than the model's context window.
      def context_overflow? = @context_overflow

      # The model (or every endpoint serving it) refuses requests with tools,
      # and chi always sends them.
      def tools_unsupported? = @tools_unsupported

      # A 400 about reasoning or thinking: the request's thinking fields may
      # be what the host refuses (gpt-oss: "Reasoning is mandatory").
      def reasoning_refused? = @reasoning_refused

      # A 400 about a replayed thinking block's signature (Anthropic: "Invalid
      # `signature` in `thinking` block", bound to a different conversation
      # or unreadable). The block is what's wrong, not the thinking fields:
      # never #reasoning_refused?.
      def thinking_signature? = @thinking_signature

      # A 400 refusing the thinking binding controls: the
      # thinking.block_binding field ("Extra inputs are not permitted") or
      # the thinking-binding-controls beta header. Never #reasoning_refused?.
      def thinking_binding_unsupported? = @thinking_binding_unsupported

      # A 400 that refuses a sampling field (temperature, top_p, top_k):
      # Claude's "temperature may only be set to 1 when thinking is
      # enabled" for the empty-answer retry's temperature. Not
      # reasoning_refused? although it says "thinking": ChatLoop asks again
      # without those fields instead.
      def sampling_refused? = @sampling_refused

      # The host doesn't serve the model asked for now (ProviderErrors.not_served?):
      # Splash's chat 404 code model_not_found, its System 1's 422 "not served
      # by this endpoint". A served ref's turn names what it serves instead.
      def model_not_served? = @model_not_served

      def kind = :bad_request

      def summary
        if context_overflow?
          "the conversation is too long for host #{host}'s context window: #{detail}"
        elsif tools_unsupported?
          "host #{host} rejected the request: #{tools_detail}; #{TOOLS_HINT}"
        else
          "host #{host} rejected the request: #{hinted_detail}"
        end
      end

      private

      # The detail with the hint, ahead of a model list the detail has (a
      # 404's "Available models: …", cut at the message's limit), else at
      # its end.
      def hinted_detail
        return detail unless hint

        list_at = detail.index(ProviderErrors::AVAILABLE_MODELS_START_RE)
        return "#{detail}; #{hint}" unless list_at

        "#{detail[0...list_at].sub(/[\s.;:]+\z/, "")}; #{hint} #{detail[list_at..].lstrip}"
      end

      # The detail up to the end of the sentence that says the model takes no
      # tools: what a provider adds after it (OpenRouter: "Try disabling
      # "execute"…" and a routing docs link) is advice for its own UI.
      def tools_detail
        text = detail
        match = ProviderErrors::TOOLS_UNSUPPORTED_RE.match(text)
        return text unless match

        stop = text.index(/[.!](\s|\z)/, match.end(0))
        stop ? text[0...stop] : text
      end
    end

    # The model or host can't take images: refused before sending when chi
    # knows it (VisionSupport), or the provider's answer to an image part
    # (OpenRouter 404 "No endpoints found that support image input",
    # llama.cpp 500 "image input is not supported … mmproj"). Never retried.
    class VisionUnsupported < BadRequest
      HINT = "send text only, or pick a model that can see images (/model)"
      PROVIDER_HINT = "earlier images go as text lines from your next message"

      def initialize(message = nil, provider_refused: false, **)
        @provider_refused = provider_refused
        super(message, **)
      end

      def kind = :vision_unsupported

      # Whether the provider, rather than chi's own capability check, refused
      # the image part. Only that fact remembers the refusal for later turns.
      def provider_refused? = @provider_refused

      def summary
        provider_hint = provider_refused? ? "; #{PROVIDER_HINT}" : ""
        "host #{host} can't take images: #{detail}; #{HINT}#{provider_hint}"
      end

      private

      def default_retryable? = false
    end

    class ProtocolError < ProviderError
      def kind = :protocol

      def summary = "unexpected response from host #{host}: #{detail}"
    end

    # A generation that came out corrupt twice, and is no answer. KernelLoop:
    # a native generation with a tool call never closed, or a fresh thought
    # header after the answer, the second time asked without the server's
    # prompt cache (a poisoned llama.cpp prompt cache does this,
    # ggml-org/llama.cpp#27148). ChatLoop: a reply that is nothing but a
    # tool-call block the host could not read (LLM::StrayToolCall), asked for
    # once more with a nudge.
    class MalformedGeneration < ProtocolError
      def summary = "malformed generation from host #{host}: #{detail}"
    end

    # A request that kept failing on network errors until the retry budget
    # ran out (or failed mid-stream, where a retry would repeat output).
    class RetryExhausted < ConnectionError
      attr_reader :last_error

      # @param message [String, nil] a subclass's own message; nil: "request
      #   failed after …" with +last_error+
      def initialize(attempts:, last_error:, label: "llama.cpp", message: nil)
        @last_error = last_error
        message ||= "#{label} request failed after #{self.class.count(attempts)}: #{last_error.class}: #{last_error.message}"
        super(message, host: label, retryable: false, attempts: attempts)
      end

      def summary = "network error after #{self.class.count(attempts)} (host #{host}: #{last_error.class})"

      # The message without its leading "host ": "request failed after …".
      def detail = host ? message.delete_prefix("#{host} ") : message

      # The same failure counting +attempts+ requests: what the loops raise
      # once a dropped stream's step has been asked again (every request
      # counts, not only the last one's).
      def recounted(attempts) = RetryExhausted.new(attempts: attempts, last_error: last_error, label: host)

      # "1 attempt", "3 attempts".
      def self.count(attempts) = "#{attempts} attempt#{"s" unless attempts == 1}"
    end

    # A stream that showed something, then nothing more (no text, reasoning
    # or tool call) for the host's stream_idle_timeout, while keep-alives
    # could hold it open until the read timeout. A RetryExhausted, so the
    # loops ask the step again as they do a dropped stream.
    class StreamStalled < RetryExhausted
      attr_reader :limit

      def initialize(limit:, host:, attempts: 1, last_error: nil)
        @limit = limit
        super(attempts: attempts, last_error: last_error, label: host,
              message: "#{host}: the model's stream stalled: no output for #{format_seconds(limit)}s")
      end

      def kind = :stream_stalled

      def summary
        "the model's stream stalled on host #{host}: no output for #{format_seconds(limit)}s (stream_idle_timeout)" \
          "#{", after #{self.class.count(attempts)}" if attempts.to_i > 1}; try again later or pick another model (/model)"
      end

      # The message without its leading "host: ".
      def detail = host ? message.delete_prefix("#{host}: ") : message

      # Keeps its class and limit (RetryExhausted#recounted would not).
      def recounted(attempts) = StreamStalled.new(limit: limit, host: host, attempts: attempts, last_error: last_error)

      private

      def format_seconds(seconds) = seconds == seconds.to_i ? seconds.to_i.to_s : seconds.to_s
    end

    # A refused connection: nothing listens at the host's address. Not
    # retried (a server that isn't running rarely starts within the backoff).
    class ConnectionRefused < ConnectionError
      attr_reader :address

      def initialize(host:, address: nil, attempts: 1)
        @address = address
        super("#{host}: connection refused#{" at #{address}" if address}", host: host, retryable: false, attempts: attempts)
      end

      def summary = "can't reach host #{host}#{" at #{address}" if address} (connection refused) — is the server running?"
    end

    # A TLS handshake that can't work however often it is tried: a
    # certificate chi doesn't trust, a certificate for another name, or a
    # server that doesn't speak TLS there (an https:// base_url on a plain
    # HTTP port). Not retried. Any other OpenSSL::SSL::SSLError (an
    # unexpected eof or a reset mid-handshake) is a network blip, retried.
    class TLSError < ConnectionError
      # problem => [pattern of the OpenSSL message, what to check]. The
      # first match wins, so the host name comes before the general
      # certificate check ("certificate verify failed (hostname mismatch)").
      PROBLEMS = {
        hostname: [/hostname mismatch|does not match the server certificate/i,
                   "the certificate is for another name: check the host's base_url"],
        certificate: [/certificate verify failed/i,
                      "is its CA trusted? set SSL_CERT_FILE to a CA bundle that has it"],
        scheme: [/wrong version number|packet length too long/i,
                 "the server doesn't answer TLS there: should the host's base_url start with http://?"]
      }.freeze

      attr_reader :address, :problem, :reason

      # The permanent problem an OpenSSL::SSL::SSLError's +message+ names
      # (:hostname, :certificate, :scheme), or nil for a transient one.
      def self.problem_for(message)
        PROBLEMS.find { |_problem, (pattern, _hint)| pattern.match?(message.to_s) }&.first
      end

      # The OpenSSL reason without Ruby's "SSL_connect returned=1 errno=0
      # peeraddr=… state=…: " prefix.
      def self.reason_for(message)
        message.to_s[/\bstate=[^:]*:\s*(.+)\z/m, 1] || message.to_s
      end

      def initialize(host:, problem:, reason:, address: nil, attempts: 1)
        @address = address
        @problem = problem
        @reason = reason
        super("#{host}: TLS failed#{" at #{address}" if address}: #{reason}", host: host, retryable: false,
                                                                            attempts: attempts)
      end

      def summary
        "can't reach host #{host}#{" at #{address}" if address} over TLS (#{reason}) — #{PROBLEMS.fetch(problem).last}"
      end
    end

    # A stream that showed nothing (no text, reasoning or tool call) within
    # the host's first-token limit. A queued request can stay open for many
    # minutes on keep-alive comments alone, which reset the read timeout.
    # Not retried: the wait was already long, and a queue would likely
    # queue the retry too.
    class FirstTokenTimeout < ConnectionError
      attr_reader :limit

      def initialize(limit:, host:)
        @limit = limit
        super("#{host}: no answer within #{format_seconds(limit)}s", host: host, retryable: false)
      end

      def kind = :first_token_timeout

      def summary
        "no answer from host #{host} within #{format_seconds(limit)}s (first_token_timeout); " \
          "try again later or pick another model (/model)"
      end

      private

      def format_seconds(seconds) = seconds == seconds.to_i ? seconds.to_i.to_s : seconds.to_s
    end

    # Builds the ProviderError for an HTTP error response or a server's error
    # event.
    module ProviderErrors
      # A prompt larger than the model's window; Anthropic: "prompt is too
      # long: 208310 tokens > 200000 maximum", or "input length and
      # `max_tokens` exceed context limit: 188240 + 21333 > 200000"; Gemini
      # and Copilot, whose limits a minute or a day are not one (the words'
      # sources: spec/fixtures/providers/openai/README.md). Not llama.cpp's
      # "Context size has been exceeded." (a 500): the cells its slots share
      # ran out, and a small session gets it when another one filled them.
      # That is a server error, asked again as one.
      CONTEXT_OVERFLOW_RE = Regexp.union(
        /exceeds? (the )?(available )?context (size|length|window)|context[_ ]length[_ ]exceeded|exceed_context_size/i,
        /maximum context length|prompt is too long: \d+ tokens/i,
        /input length and `?max_tokens`? exceed context limit: \d+ \+ \d+ > \d+/i,
        /input token count (?:\([\d,]+\) )?exceeds the maximum number of tokens allowed(?! (?:\(?[\d,]+\)? )?per )/i,
        /prompt token count of \d[\d,]* exceeds the limit of \d[\d,]*(?![\d,]*(?: tokens)? per )/i
      )
      # A model that takes no tools: OpenRouter when no endpoint of the model
      # does ("No endpoints found that support tool use", 404), Ollama ("…
      # does not support tools"), vLLM started without a tool parser.
      TOOLS_UNSUPPORTED_RE = /support tool use|(does not|doesn't) support tools|tool choice requires --enable-auto-tool-choice/i
      # A model or server that can't take images (see VisionUnsupported).
      VISION_UNSUPPORTED_RE = /support image input|image input is not supported|mmproj/i
      # A 400 about the thinking fields chi sent (Thinking.chat_fields). Broad;
      # a signature or binding-control 400 (below) is not one.
      REASONING_REFUSED_RE = /reasoning|thinking/i
      # Messages' 400 for an assistant turn sent back without its thinking
      # block before tool_use: about the history sent, not a refusal of
      # reasoning (it would turn thinking off for the model).
      THINKING_BLOCK_MISSING_RE = /expected `?thinking`? or `?redacted_thinking`?|must start with a thinking block/i
      # A 400 about a sampling field (BadRequest#sampling_refused?).
      SAMPLING_REFUSED_RE = /\b(temperature|top_p|top_k)\b/i
      # A 400 about a thinking block's signature (BadRequest#thinking_signature?).
      THINKING_SIGNATURE_RE = /invalid `?signature`? in `?thinking`? block|bound to a different conversation/i
      # A 400 refusing the binding controls (BadRequest#thinking_binding_unsupported?):
      # the field without the beta header, or the beta header itself.
      THINKING_BINDING_UNSUPPORTED_RE = Regexp.union(/block_binding:? extra inputs are not permitted/i,
                                                     /unexpected value\(s\) `?thinking-binding-controls/i)
      # A 402 about credit held by in-flight requests (see CreditsHeld).
      CREDITS_HELD_RE = /in-flight requests/i
      # A 402's error.metadata.reason when the request can never fit the
      # key's budget (see OverBudget).
      OVER_BUDGET_REASON = "weight_exceeds_budget"
      # Seconds to wait before retrying a CreditsHeld without a Retry-After.
      CREDITS_SETTLE_DELAY = 20.0
      RETRYABLE_SERVER_STATUSES = [500, 502, 503, 504, 529].freeze
      # How much of a server's error message the summary keeps.
      MESSAGE_LIMIT = 500
      # The 404 model hint's bounds (the message is the server's): how much
      # of the message it reads, the longest model id, how many listed ids.
      HINT_SCAN_CHARS = 64 * 1024
      HINT_ID_MAX = 200
      HINT_IDS_MAX = 2000
      # A typo the hint forgives: at most this many edits, fewer than a
      # third of the name, in a name at least HINT_FUZZY_MIN long.
      HINT_MAX_EDITS = 2
      HINT_FUZZY_MIN = 6
      # The most ids a hint names.
      HINT_SUGGESTIONS = 3
      # A 404's model it couldn't find: "Model 'X' not found", "model `X`
      # does not exist", "model X-1 not found" (unquoted, an id-like word,
      # checked after the match). Bounded quantifiers: a server's long token
      # can't make the match quadratic (Ruby 3.3 has no regex memoization).
      # A host's answer for a model it doesn't serve now (Splash's System 1:
      # 422 "model X is not served by this endpoint").
      NOT_SERVED_RE = /not served by this endpoint/i
      # The error.code a chat endpoint gives for it (Splash's
      # /v1/chat/completions: 404 {"error":{"code":"model_not_found"}}).
      NOT_SERVED_CODE = "model_not_found"
      MODEL_NOT_FOUND_RE = /model\s+(?:["'`]([^"'`\s]{1,#{HINT_ID_MAX}})["'`]|([^"'`\s]{1,#{HINT_ID_MAX}}))\s+(?:was\s+)?(?:not found|does not exist)/i
      # The ids a 404 lists after "Available models:".
      AVAILABLE_MODELS_RE = /available models?:\s*(.+)\z/im
      # Where that list starts, for the summary to put its hint ahead of it.
      AVAILABLE_MODELS_START_RE = /\s*\bavailable models?:/i
      # The HTTP status an Anthropic error.type stands for, for an error
      # object that carries no numeric code (a Messages stream's error event,
      # an OpenAI error whose code is null or a name).
      ERROR_TYPE_STATUS = {
        "invalid_request_error" => 400, "authentication_error" => 401, "billing_error" => 402,
        "permission_error" => 403, "not_found_error" => 404, "request_too_large" => 413,
        "rate_limit_error" => 429, "api_error" => 500, "overloaded_error" => 529, "timeout_error" => 504
      }.freeze
      # The HTTP status a Google-style error.code stands for (Fireworks'
      # errors before a request reaches a model: {"error":{"code":"NOT_FOUND"}}).
      ERROR_CODE_STATUS = {
        "INVALID_ARGUMENT" => 400, "UNAUTHENTICATED" => 401, "PERMISSION_DENIED" => 403, "NOT_FOUND" => 404,
        "RESOURCE_EXHAUSTED" => 429
      }.freeze

      module_function

      # @param status [Integer]
      # @param body [String] the response body (JSON or text)
      # @param retry_after [String, nil] the Retry-After header
      def from_response(status:, body:, host:, retry_after: nil, diagnosis: nil)
        message = error_message(body)
        text = "#{host}: HTTP #{status}: #{message}"
        options = { host: host, status: status, diagnosis: diagnosis }
        if CONTEXT_OVERFLOW_RE.match?(message) || CONTEXT_OVERFLOW_RE.match?(body.to_s)
          return BadRequest.new(text, context_overflow: true, **options)
        end
        # Before the status: llama.cpp answers 500, which would be retried.
        return VisionUnsupported.new(text, provider_refused: true, **options) if VISION_UNSUPPORTED_RE.match?(message)

        case status
        when 401, 403 then AuthError.new(text, **options)
        when 429 then RateLimited.new(text, retry_after: parse_retry_after(retry_after), **options)
        when 408 then ServerError.new(text, retryable: true, **options)
        when 402
          if error_reason(body) == OVER_BUDGET_REASON
            OverBudget.new(text, **options)
          elsif CREDITS_HELD_RE.match?(message) || CREDITS_HELD_RE.match?(body.to_s)
            CreditsHeld.new(text, retry_after: parse_retry_after(retry_after) || CREDITS_SETTLE_DELAY, **options)
          else
            OutOfCredits.new(text, **options)
          end
        when 404
          bad_request(text, status, message, options.merge(hint: model_hint(error_message(body, limit: nil)),
                                                           model_not_served: not_served?(message, body)))
        when 400..499 then bad_request(text, status, message, options.merge(model_not_served: not_served?(message, body)))
        when 500..599
          ServerError.new(text, retryable: RETRYABLE_SERVER_STATUSES.include?(status),
                                retry_after: parse_retry_after(retry_after), **options)
        else ProtocolError.new(text, **options)
        end
      end

      # The error an SSE line carries, or nil for any other line: llama.cpp's
      # `error: {...}` event, or a `data:` line holding an `error` object.
      def from_sse_line(line, host:)
        if line.start_with?("error:")
          raw = line.delete_prefix("error:").strip
        elsif line.start_with?("data:") && line.include?('"error"')
          raw = line.delete_prefix("data:").strip
          parsed = parse_json(raw)
          return nil unless parsed.is_a?(Hash) && parsed.key?("error")
        else
          return nil
        end

        from_error_json(raw, host: host)
      end

      # The error a 200's whole body carries when it is a plain JSON error
      # object instead of a stream (OpenRouter's "503 inside a 200":
      # {"error":{"code":503,"message":"…"}}), or nil for anything else.
      def from_error_body(body, host:)
        parsed = parse_json(body.to_s)
        return nil unless parsed.is_a?(Hash) && parsed.key?("error")

        from_error_json(body.to_s, host: host)
      end

      # Whether a 4xx says the model isn't served now: its message matches
      # NOT_SERVED_RE, its error.code is NOT_SERVED_CODE, or it is Splash's
      # Messages answer (error.type not_found_error, "model X not found").
      # Never a bare 404 (a wrong path, a proxy's page).
      def not_served?(message, body)
        return true if NOT_SERVED_RE.match?(message.to_s)

        parsed = parse_json(body.to_s)
        error = parsed["error"] if parsed.is_a?(Hash)
        return false unless error.is_a?(Hash)

        error["code"] == NOT_SERVED_CODE ||
          (error["type"] == "not_found_error" && MODEL_NOT_FOUND_RE.match?(message.to_s))
      end

      # A BadRequest for a 4xx, with its predicates from +message+ (and
      # +options+' model_not_served:, from the body).
      def bad_request(text, status, message, options)
        tools = TOOLS_UNSUPPORTED_RE.match?(message)
        signature = THINKING_SIGNATURE_RE.match?(message)
        binding = !signature && THINKING_BINDING_UNSUPPORTED_RE.match?(message)
        sampling = status == 400 && !tools && !signature && !binding && SAMPLING_REFUSED_RE.match?(message)
        missing = THINKING_BLOCK_MISSING_RE.match?(message)
        refused = status == 400 && !tools && !signature && !binding && !sampling && !missing &&
                  REASONING_REFUSED_RE.match?(message)
        BadRequest.new(text, tools_unsupported: tools, thinking_signature: signature, thinking_binding_unsupported: binding,
                             sampling_refused: sampling, reasoning_refused: refused, **options)
      end

      # The ProviderError for a JSON error object, by its error.code (an HTTP
      # status, or a name in ERROR_CODE_STATUS), else by its error.type
      # (ERROR_TYPE_STATUS); 500 when it has neither.
      def from_error_json(raw, host:)
        parsed = parse_json(raw)
        error = parsed.is_a?(Hash) && parsed["error"].is_a?(Hash) ? parsed["error"] : parsed
        code = error.is_a?(Hash) ? error["code"] : nil
        code = code.to_i if code.is_a?(String) && code.match?(/\A\d{3}\z/)
        status = code if code.is_a?(Integer) && code.between?(400, 599)
        status ||= ERROR_CODE_STATUS[code] if code.is_a?(String)
        status ||= ERROR_TYPE_STATUS[error["type"]] if error.is_a?(Hash)
        from_response(status: status || 500, body: raw, host: host)
      end

      # The human part of an error body: error.message, message, error (a
      # string), or the body itself, shortened. A gateway that passes on an
      # upstream failure (OpenRouter) often says only "Provider returned
      # error" and puts the upstream's words in error.metadata.raw and its
      # name in metadata.provider_name; both are added when present.
      def error_message(body, limit: MESSAGE_LIMIT)
        parsed = parse_json(body.to_s)
        message =
          if parsed.is_a?(Hash)
            error = parsed["error"]
            (error.is_a?(Hash) && error["message"]) || (error.is_a?(String) && error) || parsed["message"] || parsed["detail"]
          end
        message = body.to_s if message.nil? || message.to_s.strip.empty?
        message = message.to_s.strip
        message = with_upstream(message, parsed["error"]["metadata"]) if parsed.is_a?(Hash) && parsed["error"].is_a?(Hash)
        return "(empty body)" if message.empty?

        limit ? message[0, limit] : message
      end

      # "did you mean 'ID'?" for a 404 that names the model it couldn't find
      # and lists the ones it has (oMLX: "Model 'X' not found. Available
      # models: a, b, …"), naming up to HINT_SUGGESTIONS ids
      # (#closest_model_ids: "did you mean 'A' or 'B'?"). Read from the
      # message past the summary's cut (MESSAGE_LIMIT), within the HINT_*
      # bounds; nil when there is no list or nothing close.
      def model_hint(message)
        message = message[0, HINT_SCAN_CHARS]
        match = MODEL_NOT_FOUND_RE.match(message)
        requested = match && (match[1] || match[2])
        return nil unless requested && (match[1] || requested.match?(%r{[-/.:_\d]}))

        list = message[AVAILABLE_MODELS_RE, 1]
        return nil unless list

        ids = list.split(/,\s*|\s+/, HINT_IDS_MAX + 1).first(HINT_IDS_MAX)
                  .map { |id| id.delete("[]\"'`").sub(/[.;]+\z/, "") }
                  .reject { |id| id.empty? || id.length > HINT_ID_MAX }.uniq
        return nil if ids.empty? || ids.include?(requested)

        close = closest_model_ids(requested, ids)
        "did you mean #{close.map { |id| "'#{id}'" }.join(" or ")}?" unless close.empty?
      end

      # The listed ids closest to +requested+, at most HINT_SUGGESTIONS, in
      # the first tier that has any: the ids that are +requested+ but for
      # case, or whose last segment (after "/" or "--") is; else the ids a
      # typo away (#typo_distance, whole or last segment), the nearest
      # only; else the ids that contain +requested+ (HINT_FUZZY_MIN
      # characters or more) or whose last segment it contains, the
      # shortest first.
      def closest_model_ids(requested, ids)
        probe = requested.downcase
        exact = ids.select { |id| id.downcase == probe || last_segment(id) == probe }
        return exact.first(HINT_SUGGESTIONS) unless exact.empty?

        scored = ids.filter_map do |id|
          distance = [id.downcase, last_segment(id)].uniq.filter_map { |name| typo_distance(probe, name) }.min
          [distance, id] if distance
        end
        unless scored.empty?
          best = scored.map(&:first).min
          return scored.select { |distance, _| distance == best }.map(&:last).first(HINT_SUGGESTIONS)
        end

        containing_ids(probe, ids)
      end

      # The ids that contain +probe+ or whose last segment +probe+ contains
      # (either one HINT_FUZZY_MIN characters or more), closest in length
      # first, at most HINT_SUGGESTIONS.
      def containing_ids(probe, ids)
        return [] if probe.length < HINT_FUZZY_MIN

        ids.select do |id|
          segment = last_segment(id)
          id.downcase.include?(probe) || (segment.length >= HINT_FUZZY_MIN && probe.include?(segment))
        end.each_with_index.sort_by { |id, index| [(id.length - probe.length).abs, index] }
           .first(HINT_SUGGESTIONS).map(&:first)
      end

      # The edit distance of +a+ and +b+ when it is a typo's: at most
      # HINT_MAX_EDITS and under a third of the shorter one, which has
      # HINT_FUZZY_MIN characters or more; else nil. A banded Levenshtein:
      # linear in the length.
      def typo_distance(a, b)
        shorter = [a.length, b.length].min
        return nil if shorter < HINT_FUZZY_MIN || (a.length - b.length).abs > HINT_MAX_EDITS

        distance = banded_distance(a, b, HINT_MAX_EDITS)
        distance if distance && distance * 3 < shorter
      end

      # Levenshtein distance of +a+ and +b+ if at most +limit+, else nil;
      # only cells within +limit+ of the diagonal are computed.
      def banded_distance(a, b, limit)
        far = limit + 1
        prev = Hash.new(far)
        (0..[limit, b.length].min).each { |j| prev[j] = j }
        a.each_char.with_index(1) do |ca, i|
          cur = Hash.new(far)
          cur[0] = i if i <= limit
          ([i - limit, 1].max..[i + limit, b.length].min).each do |j|
            cost = ca == b[j - 1] ? 0 : 1
            cur[j] = [prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost, far].min
          end
          return nil if cur.empty? || cur.values.min > limit

          prev = cur
        end
        prev[b.length] <= limit ? prev[b.length] : nil
      end

      def last_segment(id) = id.downcase.split(%r{/|--}).last

      # error.metadata.reason of a JSON error body (OpenRouter), or nil.
      def error_reason(body)
        parsed = parse_json(body.to_s)
        error = parsed["error"] if parsed.is_a?(Hash)
        metadata = error["metadata"] if error.is_a?(Hash)
        metadata["reason"] if metadata.is_a?(Hash)
      end

      # +message+ followed by the upstream provider's name and words from
      # +metadata+ (raw may be text or a JSON error body of its own).
      def with_upstream(message, metadata)
        return message unless metadata.is_a?(Hash)

        provider = metadata["provider_name"].to_s.strip
        raw = metadata["raw"]
        raw = JSON.generate(raw) if raw.is_a?(Hash)
        raw = raw.to_s.strip
        raw = error_message(raw) if raw.start_with?("{")
        message += " (#{provider})" unless provider.empty?
        raw.empty? || message.include?(raw) ? message : "#{message}: #{raw}"
      end

      # Retry-After in seconds (delta-seconds or an HTTP date), or nil.
      def parse_retry_after(value)
        return nil if value.nil? || value.to_s.strip.empty?

        text = value.to_s.strip
        return text.to_f if text.match?(/\A\d+(\.\d+)?\z/)

        seconds = Time.httpdate(text) - Time.now
        seconds.positive? ? seconds : 0.0
      rescue ArgumentError
        nil
      end

      def parse_json(text)
        JSON.parse(text)
      rescue JSON::ParserError
        nil
      end
    end

    # Marks an error that ended a turn (or the Interrupt of a Ctrl-C) with
    # the conversation the loop had built by then (the prompt plus completed
    # tool iterations; a half streamed reply is not kept), so the caller can
    # keep it, as a cancel's salvage does.
    module FailedTurn
      # +kept_steps+: set by the Engine when the turn's work stays
      # (Engine#failed_messages): the tool results it got to; nil when it
      # got to none, or failed in a way that rolls it back (#keeps_work?).
      # +steps+, +files+, +tasks+ (all created task ids) and +running_tasks+
      # are the turn's own facts for a note after a rollback: the conversation
      # entries are gone, but the calls' effects are not. They never make
      # +kept_steps+ non-nil.
      attr_accessor :partial_conversation, :kept_steps, :steps, :files, :tasks, :running_tasks

      TOOL_ROLES = %w[tool_response tool].freeze

      # The innermost loop's conversation wins.
      # @return [Exception] +error+
      def self.attach(error, conversation)
        error.extend(self) unless error.is_a?(self)
        error.partial_conversation ||= conversation
        error
      end

      # What a failed turn got to: +after+ (the conversation it leaves)
      # against +before+ (the session's before it). A turn that added tool
      # results did work worth keeping: its tool calls ran (files may have
      # changed), and dropping them would leave the model blind to that. A
      # model message alone isn't (a recovery nudge's, an unfinished
      # call's). Counted by role, so notes that came meanwhile, the system
      # head and reminders don't count.
      # @return [Integer, nil] the tool results it added, or nil for none
      def self.progress(before, after)
        steps = count(after, TOOL_ROLES) - count(before, TOOL_ROLES)
        steps.positive? ? steps : nil
      end

      # Whether a turn +error+ ended may keep its work. Not a context
      # overflow: kept, the conversation would stay over the window, every
      # later prompt failing the same way; it is rolled back, its prompt
      # handed back, as before.
      def self.keeps_work?(error) = !(error.respond_to?(:context_overflow?) && error.context_overflow?)

      # The steps the session kept of the turn +error+ ended, or nil.
      def self.kept_steps(error) = error.is_a?(self) && keeps_work?(error) ? error.kept_steps : nil

      def self.count(messages, roles)
        Array(messages).count { |m| roles.include?(m[:role].to_s) }
      end
      private_class_method :count
    end
  end
end
