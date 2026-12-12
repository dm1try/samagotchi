# frozen_string_literal: true

require_relative "cut"
require_relative "event_routes"
require_relative "hook_label"
require_relative "hooks"
require_relative "log"

module Samagotchi
  # The Engine's routes to the UIs for what a hook or a plugin does beyond
  # reading its event (Hooks::Runtime, Plugin::Host): a notice (#notify),
  # a question (#ask_user), stopping the turn or cutting its generation,
  # and a steer; also the guardrails' line after load (#guardrail_notify).
  # Where a notice goes (held, anytime, init task, turn, between turns) is
  # EventRoutes'.
  #
  # What it needs from the Engine comes through lookups, called at use, and
  # the Engine's EventRoutes.
  class HookRoutes
    # What a notice may stand in for (#notify's fallback_for:).
    NOTICE_FALLBACKS = %i[display editor].freeze
    # How much of a failed hook's error #plugin_hook_failed shows.
    HOOK_FAILURE_CHARS = 300
    # What the notice says the hook now does, by the policy Hooks.wrap gave it
    # (a chi.on handler :log, or :deny for an on_error: :fail_closed one).
    HOOK_FAILURE_EFFECTS = {
      log: "it's skipped, and only the log has its next failures",
      deny: "it denies every tool call it guards, and its next failures are in each denial's reason",
      # A prompt section's block (Engine#prompt_section_failed, plan K1b).
      section: "the prompt keeps its last good text, if it has one"
    }.freeze

    # @param event_routes      [EventRoutes] where a notice goes
    # @param question_desk     [#call] → QuestionDesk
    # @param cancel_controller [#call] → the running turn's CancellationController, nil
    # @param steer             [#call] (text, source) → steers the running turn
    # @param turn_author       [#call] → the running turn's participant author, nil
    def initialize(event_routes:, question_desk:, cancel_controller:, steer:, turn_author: -> {})
      @event_routes = event_routes
      @question_desk = question_desk
      @cancel_controller = cancel_controller
      @steer = steer
      @turn_author = turn_author
      @unknown_fallbacks = Set.new
      @hook_failures = {}
      @hook_failures_lock = Mutex.new
    end

    # The things a hook can do beyond reading its event. Each gets the
    # hook's label (event[:hook]) from the registry; ask_user gets it inside
    # the HookQuestion.
    # @return [Hooks::Runtime]
    def runtime
      Hooks::Runtime.new(
        notify: ->(text:, level:, hook:, fallback_for: nil) { notify(text, level, hook, fallback_for: fallback_for) },
        ask_user: ->(question) { ask_user(question) },
        stop_turn: ->(reason:, hook:) { stop_turn(reason, hook) },
        steer: ->(text:, hook:) { @steer.call(text, source(hook)) },
        stop_generation: ->(reason:, hook:) { stop_generation(reason, hook) },
        turn_author: @turn_author
      )
    end

    # What a steer is attributed to: the bundle of a bundle hook's label
    # ("<file> (bundle <name>)"), the label of any other (HookLabel.source).
    def source(hook)
      HookLabel.source(hook)
    end

    # One line to the user (:hook_notice). During a turn it is a turn
    # event: the turn's sink (its on_event:) and the observers (bridge, log).
    # Outside one (a plugin's command at the prompt) it is announced with
    # between_turns: true, which every UI shows as cards are shown. While the
    # plugins load it is held; on an anytime command's thread or an init task
    # it is announced (EventRoutes#route).
    #
    # +fallback_for+ names what the line stands in for (NOTICE_FALLBACKS):
    # :display, the answer's display (AnswerDisplay), for a UI that doesn't
    # render its links; :editor, a ref the viewer could open in its editor
    # (Web::Capabilities#editor), for a UI or a viewer that can't. A UI that
    # does leaves the line out; the others, the log among them, show it. An
    # unknown value is dropped, so the line shows everywhere.
    # +extra+: more fields for the UIs (a toolkit change's summary).
    def notify(text, level, hook, fallback_for: nil, extra: {})
      level = (level || :info).to_sym
      level = :info unless %i[info warn].include?(level)
      notice = { type: :hook_notice, hook: hook.to_s, text: text.to_s, level: level,
                 fallback_for: notice_fallback(fallback_for, hook) }.compact.merge(extra)
      @event_routes.route(notice, **EventRoutes::NOTICE_MARKS)
      nil
    end

    # A guardrails line to the user after load (:guardrail_warning, as the
    # load failures show): a running turn's event, else announced or held for
    # the caller (EventRoutes#route_by_turn: never held while the plugins
    # load, never an anytime command's, unmarked).
    # @param label [String, nil] whose line ("plugins"); nil for the guardrails
    def guardrail_notify(message, label: nil)
      @event_routes.route_by_turn({ type: :guardrail_warning, message: message.to_s, label: label }.compact)
      nil
    end

    # A chi.on handler raised (Hooks.wrap; the log has
    # every firing of a :log one), or a running prompt section's block
    # failed at a build (Engine#prompt_section_failed). Its first failure on this Engine, so in
    # this worker, tells the user, as a plugin that failed to load does; then
    # only the log. One line per label — file, bundle and event — so a
    # handler on a stream can't nag.
    # @param hook [String] "<file> (bundle <name>) <event> hook", or a
    #   failing prompt section's "prompt section <name> (bundle <name>)"
    # @param failed [String] "Class: message"
    # @param effect [Symbol] the hook's policy (:section for a prompt
    #   section), for what the line says it does
    # @param also [String, nil] a sentence the line ends with (the ways
    #   back from a version that failed: Plugin::ReloadWords.ways_back)
    # @param marked [Boolean] this failure marked its version failed (once
    #   per version): it tells even when its label already has a line, which
    #   in a reload's window is the old version's (Plugin::Reload forgets the
    #   bundle's lines only after the swap)
    # @return [String, nil] the line when this failure told it (the first
    #   of its label), nil when only the log has it
    def plugin_hook_failed(hook, failed, effect: :log, also: nil, marked: false)
      line = "#{hook} failed (#{failed.lines.first.to_s.strip[0, HOOK_FAILURE_CHARS]}): " \
             "#{HOOK_FAILURE_EFFECTS[effect] || HOOK_FAILURE_EFFECTS[:log]}#{". #{also}" if also}"
      first = @hook_failures_lock.synchronize { @hook_failures.key?(hook) && !marked ? false : (@hook_failures[hook] = line) }
      return nil unless first

      guardrail_notify(line, label: "plugins")
      line
    end

    # Forget +bundle+'s hook failure lines (a reload replaced its hooks and
    # prompt sections): a failure of the new version tells the user again,
    # and a UI that joins later no longer sees the old line. A hook's label
    # has "(bundle NAME) " inside, a prompt section's ends with "(bundle NAME)".
    # @return [Boolean] whether it had any
    def forget_bundle_failures(bundle)
      mark = "(bundle #{bundle})"
      @hook_failures_lock.synchronize do
        before = @hook_failures.size
        @hook_failures.delete_if { |hook, _| hook.include?("#{mark} ") || hook.end_with?(mark) }
        @hook_failures.size != before
      end
    end

    # What #plugin_hook_failed told, for a UI that joins later; nil for none.
    # @return [String, nil]
    def hook_failures_message
      lines = @hook_failures_lock.synchronize { @hook_failures.values }
      lines.empty? ? nil : lines.join("; ")
    end

    # A question through the question flow (the one-shot's sync handler,
    # attached TUI, web), single-select, kind "hook". A --non-interactive run has no one
    # to ask: nil at once. Anything but an answer (a sync handler's text, no
    # answer, cancelled) is nil too.
    # @param question [HookQuestion]
    # @return [Hash, nil] {selected:, freeform:, selected_indices:}
    def ask_user(question)
      @question_desk.call.ask_for_hook(question)
    end

    # Cancel the running turn (reason :hook), after a notice that says why.
    # The gate denies the rest of a tool batch once the controller is
    # cancelled; the next request ends the turn as :turn_canceled.
    # @return [Boolean] true when a running turn was cancelled now
    def stop_turn(reason, hook)
      ctrl = @cancel_controller.call
      return false unless ctrl && !ctrl.cancelled?

      notify("stopped the turn: #{reason}", :warn, hook)
      ctrl.cancel!(:hook, Cut.hook(by: source(hook), reason: reason.to_s))
    end

    # Cut the streaming generation (reason :hook); the turn goes on and asks
    # the model again (the loops' cut path). No notice: the plugin posts its
    # own. The bundle and +reason+ go to the log and the retry's nudge.
    # @return [Boolean] true when a streaming generation was cut now
    def stop_generation(reason, hook)
      ctrl = @cancel_controller.call
      return false unless ctrl

      ctrl.cancel_generation!(:hook, Cut.hook(by: source(hook), reason: reason.to_s))
    end

    private

    # A known fallback_for (a String is symbolized), else nil; an unknown
    # one is logged once at debug.
    def notice_fallback(value, hook)
      return if value.nil?

      fallback = value.to_s.to_sym
      return fallback if NOTICE_FALLBACKS.include?(fallback)

      Log.debug(:hooks, "notice_unknown_fallback", hook: hook.to_s, value: value.to_s) if @unknown_fallbacks.add?(fallback)
      nil
    end
  end
end
