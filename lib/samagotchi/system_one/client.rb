# frozen_string_literal: true

require_relative "../config"
require_relative "../log"
require_relative "../llm/errors"
require_relative "answer"
require_relative "errors"
require_relative "http_backend"
require_relative "question"

module Samagotchi
  module SystemOne
    # The one way anything asks System 1 a question: #ask answers a set of
    # questions about a state, or says nothing. A backend that is unreachable,
    # slow, refusing or nonsensical is a nil — no judgment, one log line — and
    # the caller asks the user as it would have anyway. A turn cancelled
    # while the judge is asked is not a failed judgment: its
    # LLM::RequestCancelled goes on to the caller, which asks no one.
    #
    #   client = SystemOne::Client.from_config(host_registry: registry, mode: "audit")
    #   client&.ask(state: "git push origin main", questions: {"allow" => question})
    class Client
      MODES = %w[off audit on].freeze
      DEFAULT_TIMEOUT_MS = 2000

      attr_reader :mode, :host, :model, :backend

      def initialize(backend:, mode: "off", host: nil, model: nil, tag: :guardrails)
        @backend = backend
        @mode = mode.to_s.strip.downcase
        @host = host
        @model = model
        @tag = tag.to_sym
      end

      # nil when +mode+ is off or no host is named, so the caller needs no
      # other check. The settings are read every call: a config.yml change
      # takes effect on the next ask.
      # @param mode [String, Symbol] the caller's own: there is no default,
      #   so nothing gets "on" by leaving it out, and no use reads another's
      #   mode key (approvals pass guardrails.system_one.mode); host, model and
      #   timeout are system_one.*, every use's
      # @param model [String, nil] a model for this call only (chi guardrails
      #   replay --model, a bundle's judgment's own), else the configured one
      # @param host [String, nil] a host for this call only (a bundle's
      #   judgment's own, never core's: JudgmentSettings), else the configured one
      def self.from_config(host_registry:, mode:, env: ENV, model: nil, host: nil, tag: :guardrails)
        mode = mode.to_s.strip.downcase
        return nil unless MODES.include?(mode) && mode != "off"
        return nil if moved_keys_left?

        host = (host.nil? ? Config.get("system_one.host") : host).to_s.strip
        return nil if host.empty?

        model = (model.nil? ? Config.get("system_one.model") : model).to_s.strip
        timeout_ms = configured_timeout_ms

        new(backend: HttpBackend.new(host_registry: host_registry, host: host, model: model.empty? ? nil : model,
                                     timeout_ms: timeout_ms, env: env),
            mode: mode, host: host, model: model.empty? ? nil : model, tag: tag)
      end

      # Why an ask under +mode+ would get no judgment whatever the host does,
      # from the settings alone (no request); nil when one would be asked for,
      # and under off, which promises none (`/guardrails`).
      # @return [String, nil]
      def self.no_judgment_reason(host_registry:, mode:)
        return nil if mode.to_s.strip.downcase == "off"
        return "guardrails.system_one still sets a key that moved to system_one" if moved_keys_left?

        client = from_config(host_registry: host_registry, mode: mode)
        return "system_one.host is not set" unless client

        client.backend.target
        nil
      rescue UnsupportedHost => e
        e.message
      end

      # The judge an ask under +mode+ would go to, from what is known now (no
      # request), for a listing: an asked id, or no id while +served+'s host
      # has listed nothing.
      # @return [AnsweredModel, nil] nil when nothing would be judged
      def self.judge(host_registry:, mode:)
        client = from_config(host_registry: host_registry, mode: mode)
        return nil unless client

        # In the call: the testing kit loads this file and counts its requires.
        require_relative "../answered_model"
        AnsweredModel.of(asked: client.backend.target.last, configured: client.model)
      rescue UnsupportedHost
        nil
      end

      # system_one.timeout_ms, else the default: the whole
      # request's limit, and how long a turn waits for an answer (toolkit
      # suggestion's on mode).
      # @return [Integer]
      def self.configured_timeout_ms
        timeout_ms = Config.get("system_one.timeout_ms").to_i
        timeout_ms.positive? ? timeout_ms : DEFAULT_TIMEOUT_MS
      end

      # Whether config.yml still sets a key that moved to system_one (the
      # warning names it). A file half moved is no judgment: with the host
      # moved and the model not, the host's first model would answer, one the
      # user never chose as the judge.
      def self.moved_keys_left?
        section = ConfigFile.section("guardrails")
        own = section.is_a?(Hash) ? section["system_one"] || section["system-one"] : nil
        own.is_a?(Hash) && own.keys.map { |key| key.to_s.tr("-", "_") }.intersect?(Config::SYSTEM_ONE_MOVED_KEYS)
      end
      private_class_method :moved_keys_left?

      # @param state [String, Hash, Array] what the question is about, as the
      #   contract takes it
      # @param questions [Hash{String => Question|Hash}] the questions, by id
      # @param observer [#call, nil] told (**facts) what the return value
      #   hides: why it is nil (failure:, failure_text:) and what the backend
      #   said (model:, served_model:, raw:, usage:), on this thread, before
      #   #ask returns (Recording)
      # @param run_id [String, nil] Recording's: a bare client saves no run,
      #   and a caller holding a bare client asks the same way
      # @return [Hash{String => Answer}, nil] one Answer per question, or nil
      #   when there is no judgment at all
      def ask(state:, questions:, cancel_controller: nil, observer: nil, run_id: nil)
        questions = SystemOne.normalize_questions(questions)
        return nil if questions.empty?

        answers = begin
          @backend.ask(state: state, questions: questions, cancel_controller: cancel_controller,
                       **(observer ? { observer: observer } : {}))
        rescue LLM::RequestCancelled
          raise
        rescue StandardError => e
          return no_judgment("#{e.class}: #{e.message}", failure: e.class.name, observer: observer, error: e.class.name)
        end

        unless answers.is_a?(Hash)
          return no_judgment("the backend returned #{answers.inspect}", failure: "bad_response", observer: observer)
        end

        answers = questions.to_h { |question| [question.id, answers[question.id]] }
        missing = questions.reject { |question| answers[question.id].is_a?(Answer) }
        return no_judgment("no answer for #{missing.map(&:id).join(", ")}", failure: "no_answer", observer: observer) unless missing.empty?

        answers
      end

      private

      # One warn, one nil: the ask goes to the user.
      def no_judgment(reason, failure:, observer:, **fields)
        observer&.call(failure: failure, failure_text: reason)
        # Qualified: inside SystemOne, the bare Log is now SystemOne::Log.
        Samagotchi::Log.warn(@tag, "system_one_failed", echo: "[samagotchi:#{@tag}] system one: #{reason}", host: @host, **fields)
        nil
      end
    end
  end
end
