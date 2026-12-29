# frozen_string_literal: true

require_relative "llm_context_override"
require_relative "reasoning_history"
require_relative "session_bundles"
require_relative "thinking"
require_relative "toolkit"
require_relative "session_config"
require_relative "working_set_pin"

module Samagotchi
  # A session's own settings that come before its model's, carried as one
  # value on the paths that spawn a session from a whole setup
  # (SessionManager.spawn_session, a continue, a plugin's fork, the web's
  # create, chi send --new): +llm_context+ is an LLMContextOverride or nil,
  # +thinking+ a level Symbol (Thinking.session_level) or nil,
  # +reasoning_history+ a level Symbol (ReasoningHistory.session_level) or nil,
  # +appended_prompt_files+ the absolute paths chi --append-system-prompt
  # named (their text goes into the system prompt; [] with none),
  # +toolkit+ a Toolkit or nil (SessionManager.spawn_session gives the
  #   session config's toolkit.default then), +toolkit_origin+ the reason
  #   for that choice (chosen, default or inherited), +settings+ the session's own
  # settings chi --set gave (SessionConfig::Settings; its bundles part is
  # what Plugin::Context#settings lays over config.yml's),
  # +parent_answers+ the session's own guardrails.parent_answers (a level
  # String, tighten-only: Guardrails::ParentPolicy.effective) or nil,
  # +working_set_pins+ the items the user pinned in the working set
  # (WorkingSetPin; [] with none), +preloaded_memory_names+ and
  # +muted_memory_names+ the names --memory and --mute selected ([] with
  # none), +bundles_out+ the bundles the session starts without
  # (Session#bundles_out): nil is config.yml's bundle.on_demand
  # (SessionManager.spawn_session fills it in), a list, [] too, is kept. A delegate source's reserved memory is not copied to a normal
  # child, and a fork cannot inherit it because its parent_id would mark it
  # as a delegate.
  #
  # It doesn't save itself: the session keeps each setting in its own field
  # and file key, and resolves it on its own. A delegate child starts
  # without one (but the toolkit its delegate call named, and its parent's
  # parent_answers); a continue and a fork copy their session's (.of); a
  # person's new-session request builds one with .from_request.
  SessionSetup = Data.define(:llm_context, :thinking, :reasoning_history, :appended_prompt_files,
                             :preloaded_memory_names, :muted_memory_names, :toolkit, :toolkit_origin, :settings,
                             :parent_answers, :working_set_pins, :bundles_out) do
    def initialize(llm_context: nil, thinking: nil, reasoning_history: nil, appended_prompt_files: [], toolkit: nil,
                   preloaded_memory_names: [], muted_memory_names: [], toolkit_origin: nil, settings: nil,
                   parent_answers: nil, working_set_pins: [], bundles_out: nil)
      toolkit_origin ||= "chosen" if toolkit
      super(llm_context: llm_context, thinking: thinking, reasoning_history: reasoning_history,
            appended_prompt_files: Array(appended_prompt_files).map(&:to_s).freeze, toolkit: toolkit,
            preloaded_memory_names: name_list(preloaded_memory_names),
            muted_memory_names: name_list(muted_memory_names), toolkit_origin: toolkit_origin&.to_s,
            settings: SessionConfig::Settings.of(settings), parent_answers: parent_answers&.to_s,
            working_set_pins: WorkingSetPin.list(working_set_pins),
            bundles_out: bundles_out.nil? ? nil : name_list(bundles_out))
    end

    # Every member at its default: none of the session's own settings.
    def empty? = self == self.class.new

    # A new session's setup from what a person's request gave: chi's run
    # flags (attached and the one-shot), chi send --new and chi web's
    # create (a remote's chi send --new and attach reach it there). Every
    # such site calls this, so a member a request can carry is one keyword
    # here and no site picks its own subset: an input a site doesn't take
    # is left out (nil or [] = not given). The members no request carries
    # start at their defaults: reasoning_history (/reasoning-history, after
    # creation), working_set_pins (pinned in the session) and
    # toolkit_origin ("chosen" with a toolkit; without one spawn_session
    # stores config's default, "default").
    # spec/session_setup_entrypoints_spec.rb holds every entrypoint's cell
    # for every member.
    # @param memories [Array<String>, nil] --memory's names
    # @param muted [Array<String>, nil] --mute's names
    # @param llm_context [LLMContextOverride, nil] --llm-context*'s values
    # @param thinking [Symbol, String, nil] a level or a level word
    #   (Thinking.session_level: default is none)
    # @param appended_prompt_files [Array<String>, nil] --append-system-prompt's
    # @param toolkit [Toolkit, nil] --toolkit/--tool/--no-tool's
    # @param settings [SessionConfig::Settings, nil] --set's
    # @param parent_answers [String, Symbol, nil] --parent-answers' level
    # @param bundles [Array<String>, nil] --bundle's: in the session, as is a
    #   bundle +settings+ sets a key of; the others config.yml's
    #   bundle.on_demand names are out (SessionBundles.requested)
    # @return [SessionSetup]
    def self.from_request(memories: nil, muted: nil, llm_context: nil, thinking: nil, appended_prompt_files: nil,
                          toolkit: nil, settings: nil, parent_answers: nil, bundles: nil)
      new(preloaded_memory_names: memories, muted_memory_names: muted, llm_context: llm_context,
          thinking: Thinking.session_level(thinking), appended_prompt_files: appended_prompt_files,
          toolkit: toolkit, settings: settings, parent_answers: parent_answers,
          bundles_out: SessionBundles.requested(bundles, settings))
    end

    # A session's own setup, for a session that starts from it: each
    # member is the session's field of the same name (Session.new_session
    # applies them by name), but for SessionSetup::CARRY's. Its toolkit
    # always: one from before toolkits is full (Toolkit.of), not whatever
    # config's default is now.
    # @param session [Session, nil]
    # @param forked [Boolean] whether the new session is a forked child
    # @return [SessionSetup]
    def self.of(session, forked: false)
      return new if session.nil?

      values = members.to_h do |member|
        [member, self::CARRY.fetch(member) { ->(s) { s.public_send(member) } }.call(session)]
      end
      if forked || session.delegate?
        values[:preloaded_memory_names] = values[:preloaded_memory_names].reject do |name|
          name == Session::DELEGATE_MEMORY
        end
      end
      new(**values)
    end

    private

    def name_list(names) = Array(names).map { |name| name.to_s.strip }.reject(&:empty?).uniq.freeze
  end

  # How SessionSetup.of carries a member that isn't its session's field as
  # it is: member => (session) -> value.
  SessionSetup::CARRY = {
    toolkit: ->(session) { Toolkit.of(session.toolkit) },
    toolkit_origin: ->(_session) { "inherited" },
    # Never nil: config.yml's list today is a new session's.
    bundles_out: ->(session) { Array(session.bundles_out) }
  }.freeze
end
