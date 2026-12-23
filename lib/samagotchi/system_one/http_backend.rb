# frozen_string_literal: true

require "json"
require "uri"
require_relative "../config"
require_relative "../llm/api_key"
require_relative "../llm/errors"
require_relative "../llm/http"
require_relative "../log"
require_relative "answer"
require_relative "question"
require_relative "errors"

module Samagotchi
  module SystemOne
    # The TypeSafe System One judgment API on a host from config.yml's
    # `hosts:`: POST <openai_base_url>/systemone (that base already ends in
    # /v1), one request per #ask, no retries — a judgment that doesn't
    # arrive in time is no judgment, and the ask goes to the user.
    #
    # Works for Splash (a local `api: openai` host serving /v1/systemone)
    # and for the hosted Jev API the same way; a host whose api isn't
    # openai is refused.
    #
    # `system_one.model: served` (ServedRef's bare word) judges with the one
    # model system_one.host lists now: #target reads the registry's lookup
    # (no request), #ask lists at most every SERVED_MAX_AGE seconds within
    # its deadline, and a 422 "not served" (the host swapped models) is
    # asked again once with the id a re-list names, while RETRY_MIN_MS of
    # the deadline is left. Any other model is sent as written, never
    # retried.
    class HttpBackend
      DEFAULT_TIMEOUT_MS = 2000
      # ServedRef::WORD, as ConfigFile has it (served_ref.rb isn't loaded
      # here: the testing kit loads this file and counts its requires).
      SERVED = ConfigFile::SERVED_WORD
      # How old a `served` listing may be before an ask lists again.
      SERVED_MAX_AGE = 30
      # The least time left (ms) a not-served retry is still worth.
      RETRY_MIN_MS = 300

      # host => the served id System 1 last asked with, in this process: a
      # change logs system_one_model_changed once (each judge has its own
      # clean record, Record; the log says when the judge changed).
      @served_seen = {}
      @served_seen_mutex = Mutex.new

      # Records +id+ as +host+'s served judge; logs when it changed.
      def self.note_served(host, id)
        was = @served_seen_mutex.synchronize { @served_seen.fetch(host, nil).tap { @served_seen[host] = id } }
        return if was.nil? || was == id

        Samagotchi::Log.warn(:guardrails, "system_one_model_changed", host: host, was: was, now: id,
                                                                      echo: "[samagotchi:guardrails] system one: host #{host} now serves #{id} (was #{was}); its own record counts now")
      end

      # Forget what note_served saw (specs).
      def self.reset_served_seen! = @served_seen_mutex.synchronize { @served_seen.clear }

      # @param host_registry [HostRegistry] where the host is looked up
      # @param host [String] the hosts: entry name
      # @param model [String, nil] the judgment model; nil: the host's first
      #   model (hosts.<name>.models), and no judgment when it has none
      # @param timeout_ms [Integer] the whole request's limit, in ms
      # @param env [Hash] where the host's api_key_env: key is read
      def initialize(host_registry:, host:, model: nil, timeout_ms: DEFAULT_TIMEOUT_MS, env: ENV)
        @host_registry = host_registry
        @host = host.to_s.strip.downcase
        @model = model.nil? ? nil : model.to_s.strip
        @timeout_ms = timeout_ms.to_i
        @env = env
      end

      # @param observer [#call, nil] told (**facts) the model it resolved,
      #   before the request (again with the retried id after a not-served
      #   422: the last one told is the one that answered), then what the
      #   response said beside the parsed
      #   answers: served_model:, raw: (each answer as sent, score legends
      #   and all) and usage: (Splash's input_tokens, output_tokens)
      # @return [Hash{String => Answer}] one Answer per question, nil for a
      #   question the response answered badly
      # @raise [UnsupportedHost] the host is unknown, not an openai host, or
      #   names no model
      # @raise [BackendError] the request failed, the status isn't 200, or
      #   the body isn't a usable response
      def ask(state:, questions:, cancel_controller: nil, observer: nil)
        started = now
        entry, model = target
        model = served_model(started, cancel_controller) if served?
        observer&.call(model: model)
        url = "#{entry.openai_base_url.to_s.chomp("/")}/systemone"
        questions = SystemOne.normalize_questions(questions)
        wire = questions.to_h { |question| [question.id, question.to_wire] }
        post = lambda do |asked|
          http(entry, remaining(started)).fetch(URI(url), json_post(url, { model: asked, state: state, questions: wire }),
                                                retries: false, check_status: false, cancel_controller: cancel_controller,
                                                log_fields: { purpose: "system_one", model: asked })
        end
        response = post.call(model)

        status = response.code.to_i
        if (retried = not_served_retry(status, response.body, model, started, cancel_controller))
          model = retried
          observer&.call(model: model)
          response = post.call(model)
          status = response.code.to_i
        end
        unless status == 200
          raise BackendError, "#{@host}: #{status} #{error_detail(response.body)}"
        end

        self.class.note_served(@host, model) if served?

        data = reply_of(response.body)
        answers = data["answers"]
        observer&.call(served_model: data["model"], raw: answers, usage: data["usage"])
        questions.to_h do |question|
          levels = question.criteria.size if question.type == :score
          [question.id, Answer.from_wire(question.id, answers[question.id], levels: levels)]
        end
      end

      # The hosts: entry and model an ask would go to, without asking: all
      # read from the settings, no request.
      # @return [Array(HostRegistry::Entry, String)]
      # @raise [UnsupportedHost] the host is unknown, not an openai host, or
      #   names no model
      def target
        entry = @host_registry.find_entry(@host)
        raise UnsupportedHost, "host #{@host.inspect} is not in hosts:" unless entry
        unless entry.api&.to_sym == :openai
          raise UnsupportedHost, "host #{@host} has api: #{entry.api || "llama_cpp"}; System One speaks the OpenAI-compatible API"
        end

        model = @model || host_model(entry)
        raise UnsupportedHost, "host #{@host} names no model for System One" if model.nil? || model.empty?
        return [entry, model] unless served?

        refusal = @host_registry.cached_served_refusal(SERVED, host: @host)
        raise UnsupportedHost, refusal if refusal

        # Nothing known yet: the word, and the ask lists.
        [entry, @host_registry.cached_served_id(SERVED, host: @host) || model]
      end

      # The id an ask would go to now, `served` listed (one bounded request):
      # what chi guardrails replay pins for its whole run.
      # @return [String]
      # @raise [UnsupportedHost, BackendError] as #ask
      def resolve_model
        id = target.last
        served? ? served_model(now, nil) : id
      end

      private

      # Whether the model is ServedRef's word (`served`, any case).
      def served? = !@model.nil? && @model.casecmp?(SERVED)

      # The id the host serves now, listed when the lookup's is older than
      # SERVED_MAX_AGE, within what is left of the deadline.
      # @raise [UnsupportedHost] it lists none or several models
      # @raise [BackendError] the listing failed and no id is known
      # A run whose listing failed or was refused names no model: it says
      # model_unknown, `served` in model_configured (AnsweredModel).
      def served_model(started, cancel_controller)
        resolution = @host_registry.refresh_served!(SERVED, max_age: SERVED_MAX_AGE, host: @host,
                                                            timeout: remaining(started), cancel_controller: cancel_controller)
        raise UnsupportedHost, resolution.refusal if resolution.refusal
        return resolution.id if resolution.id

        raise BackendError, "#{@host}: couldn't list its models (#{resolution.error&.message.to_s[0, 200]})"
      end

      # The id to ask again with after a 422 "not served"
      # (LLM::ProviderErrors::NOT_SERVED_RE) for a served model: a forced
      # re-list's, when it names another single id and RETRY_MIN_MS of the
      # deadline is left; else nil (the 422 stands).
      def not_served_retry(status, body, model, started, cancel_controller)
        return nil unless served? && status == 422 && LLM::ProviderErrors::NOT_SERVED_RE.match?(error_detail(body))

        now_id = nil
        if time_left?(started)
          now_id = @host_registry.refresh_served!(SERVED, max_age: 0, host: @host, timeout: remaining(started),
                                                  cancel_controller: cancel_controller)&.id
        end
        retry_id = now_id if now_id && now_id != model && time_left?(started)
        Samagotchi::Log.info(:guardrails, "system_one_not_served", host: @host, model: model, now: now_id, retried: !retry_id.nil?)
        retry_id
      end

      # Whether RETRY_MIN_MS of the deadline is left.
      def time_left?(started) = remaining(started) * 1000 >= RETRY_MIN_MS

      # The ask's whole limit, in seconds.
      def limit_seconds = (@timeout_ms.positive? ? @timeout_ms : DEFAULT_TIMEOUT_MS) / 1000.0

      # Seconds left of the ask's limit, measured from +started+ (never
      # below a millisecond: a request still gets a timeout).
      def remaining(started) = [limit_seconds - (now - started), 0.001].max

      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      # The host's first model: whatever hosts.<name>.models holds, in the
      # shape the registry has it in (HostModel by id, or as written).
      def host_model(entry)
        models = entry.models
        return nil if models.nil? || models.empty?

        first = models.is_a?(Hash) ? models.values.first : models.first
        first.respond_to?(:id) ? first.id : first.to_s
      end

      # One attempt, closed on +seconds+ (what is left of timeout_ms): a
      # judgment is worth at most timeout_ms, not a retry chain.
      def http(entry, seconds)
        open_timeout = [seconds, Config.positive_seconds("server.open_timeout")].min
        LLM::HTTP.new(label: entry.name, open_timeout: open_timeout, read_timeout: seconds,
                      retry_policy: LLM::HTTP::RetryPolicy.none,
                      api_key: LLM::ApiKey.for(entry.api_key_env, host: entry.name, env: @env, scheme: entry.auth_scheme))
      end

      # The POST the adapters build: JSON body, Content-Type, and the host's
      # key on the header its auth: names (LLM::HTTP adds it).
      def json_post(url, body)
        Net::HTTP::Post.new(URI(url)).tap do |request|
          request["Content-Type"] = "application/json"
          request.body = JSON.generate(body)
        end
      end

      # The response's JSON, its answers map checked.
      def reply_of(body)
        data = JSON.parse(body.to_s)
        raise BackendError, "the response is not JSON: #{body.to_s[0, 200]}" unless data.is_a?(Hash)

        answers = data["answers"]
        raise BackendError, "the response has no answers map" unless answers.is_a?(Hash)

        data
      rescue JSON::ParserError => e
        raise BackendError, "the response is not JSON: #{e.message[0, 200]}"
      end

      # A 422's detail array, or the body's start, for the log line.
      def error_detail(body)
        data = JSON.parse(body.to_s)
        detail = data["detail"]
        text = if detail.is_a?(Array)
                 detail.map { |item| item.is_a?(Hash) ? item["msg"] || item.to_s : item.to_s }.join("; ")
               else
                 detail.to_s
               end
        text.empty? ? body.to_s[0, 200] : text[0, 200]
      rescue StandardError
        body.to_s[0, 200]
      end
    end
  end
end
