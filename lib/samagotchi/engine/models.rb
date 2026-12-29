# frozen_string_literal: true

require_relative "../config"
require_relative "../degrade"
require_relative "../effective_model"
require_relative "../failure_line"
require_relative "../llm/backend"
require_relative "../llm/errors"
require_relative "../llm/prompt_cache"
require_relative "../log"
require_relative "../model_notes"
require_relative "../model_profile"
require_relative "../model_switch_mark"
require_relative "../model_switch_effects"
require_relative "../prompt_note"
require_relative "../served_lookup"
require_relative "../session_model_name"
require_relative "../system_prompt"

module Samagotchi
  class Engine
    # The model: its names and refs, identity and notes, /model's switch (and
    # the context it shows after), the profile (ModelBinding's, forwarded) and
    # the loop it runs on. Writes @client, @default_model_name,
    # @last_context_status, @chat_backend, @served_start_choice, @served_failure;
    # reads @model_binding, @host_registry,
    # @kernel, @tool_host, @metrics, @prompt_builder.
    module ModelsPart
      # The backend for the next turn: the loop the effective model's host speaks.
      def backend(model = effective_model)
        backend_for(model)
      end

      # The model as given (maybe an alias; HostRegistry#resolve applies it).
      def effective_model_name = @model_binding.choice.name

      # The model as typed at start or at the last /model.
      def typed_model_name = @model_binding.choice.typed

      def model_alias
        SessionModelName.alias_for(typed_model_name, effective_model_ref, env: @host_registry.env, hosts: @host_registry.entries)
      end

      # The resolved ref a session stores for the effective model (ModelRef#ref:
      # the alias applied, "host:id" when it names a host).
      def effective_model_ref
        model_ref_for(effective_model_name)
      end

      # A session's model as a record names it: +name+'s ref, its alias
      # applied, a served one as the host and the id it runs on (the session's
      # pin, else the host's last listing; HostRegistry#turn_ref). "main:served"
      # while nothing is known, which AnsweredModel says is unknown. No request.
      # @return [String, nil]
      def running_model_ref(name = effective_model_name)
        return nil if name.to_s.strip.empty?

        @host_registry.turn_ref(name, served_id: (@model_binding.served_id if name == effective_model_name))
      end

      # The id a served model (main:served) runs on now (EffectiveModel#served_id:
      # the turn's pin, else the host's last listing; no request), nil for
      # any other model, while nothing is known, or when it doesn't resolve.
      # A :command_ran's model_served.
      def served_model_id = @model_settings.model_setting(nil, &:served_id)

      # The effective model as the system prompt names it (SystemPrompt::ModelIdentity):
      # the ref, its host, the overlay key and, for a local llama.cpp host
      # only, the model its /props names when that differs. Never a new
      # request: only the /props answer profile resolution already cached.
      def model_identity
        model = effective_model
        entry = model.entry
        host = entry && "host #{entry.name}, #{entry.url || "#{entry.host}:#{entry.port}"}"
        SystemPrompt::ModelIdentity.new(ref: model.turn_ref, host: host, key: @model_binding.model_key,
                                        served: model.prompt_served, fallback_key: @model_binding.fallback_model_key,
                                        served_ref: model.served_ref? ? model.ref : nil)
      end

      # The model notes for the effective model (ModelNotes): matched on its
      # bare id and key, the session's hidden memories left out.
      # @param muted [Array<String>, MutedMemories::Hidden] the names to leave out
      # @param warn [Boolean] ModelNotes.for's
      # @return [Array<ModelNotes::Note>]
      def model_notes(muted: @hidden_memories, warn: true)
        ModelNotes.for(name: guardrail_model_name, key: @model_binding.model_key, fallback_key: @model_binding.fallback_model_key,
                       muted: muted, warn: warn)
      end

      # The model notes the session's prompt carried at its last build
      # (Session#prompt_notes): a resumed session's or a woken worker's saved
      # ones until this process builds its prompt; a fresh session (no build
      # yet, no messages) has none saved, so the effective model's prompt
      # would load them: the notes #model_notes names, as without a session.
      # The three readers (/model, /stats, the web) share this.
      # @return [Array<PromptNote>]
      def prompt_notes
        return model_notes.map { |note| PromptNote.from_note(note) } unless @session

        saved = @session.prompt_notes
        return saved.dup if !@prompt_builder.prompt_notes.nil? || !saved.empty? || @session.messages.to_a.any?

        model_notes.map { |note| PromptNote.from_note(note) }
      rescue StandardError => e
        Log.warn(:model, "prompt_notes_failed", error: e.class.name, msg: e.message.to_s[0, 200])
        []
      end

      # Records +notes+ (ModelNotes::Note) on the session as the ones its
      # prompt carries; saved with it.
      def record_prompt_notes(notes)
        @session.prompt_notes = Array(notes).map { |note| PromptNote.from_note(note) } if @session && notes
      end
      private :record_prompt_notes

      # Records +parts+ (PromptPart) on the session as the sizes of the
      # prompt's parts; saved with it. A switch records [] (the old model's
      # parts are not the new one's; the next build records its own; a build
      # in flight on another thread may still record the old ones, as
      # prompt_notes may).
      def record_prompt_parts(parts)
        @session.prompt_parts = Array(parts) if @session
      end
      private :record_prompt_parts

      # A failed turn's one line (FailureLine.for: the error's
      # #summary, else "chi error: …"). A host's failure under an alias says
      # what the alias became (HostRegistry#alias_note): "host main" alone
      # doesn't tell --model splash's user it was splash.
      # @return [String]
      def failure_summary(error)
        summary = FailureLine.for(error)
        return summary unless error.is_a?(LLM::ProviderError) && error.host

        served = served_failure_line(error)
        return served if served

        note = @host_registry.alias_note(effective_model_name)
        summary = "#{summary} (#{note})" if note&.end_with?("on host #{error.host}")
        "#{summary}#{explicit_served_hint(error)}"
      rescue StandardError => e
        EffectiveModel::Unresolved.fallback(:alias_note_failed, effective_model_name, e, summary)
      end

      # A served model's turn the host refused as not served
      # (BadRequest#model_not_served?: it swapped models mid-turn): one forced
      # re-list names what it serves now, and the next turn's start follows
      # it. nil for any other failure or model.
      # @return [String, nil]
      # Kept for its error: the turn's note and its end event (and the
      # one-shot's line) ask for the same failure, and one re-list answers.
      def served_failure_line(error)
        return nil unless error.is_a?(LLM::BadRequest) && error.model_not_served?

        kept_error, kept_line = @served_failure
        return kept_line if kept_error.equal?(error)

        line = served_failure_text
        @served_failure = [error, line]
        line
      rescue StandardError => e
        EffectiveModel::Unresolved.fallback(:served_failure_line_failed, effective_model_name, e, nil)
      end
      private :served_failure_line

      def served_failure_text
        name = effective_model_name
        return nil unless @host_registry.served?(name)

        was = @model_binding.served_id
        now = @host_registry.refresh_served!(name, max_age: 0)
        host = @host_registry.served_entry(name).name
        line = "host #{host} no longer serves #{was || ServedRef::WORD}"
        return "#{line} (it serves #{now.id} now): send again to continue on #{now.id}" if now&.id && now.id != was

        "#{line}: #{now&.refusal || "send again once it serves a model"}"
      end
      private :served_failure_text

      # An explicit id's turn the host refused as not served
      # (BadRequest#model_not_served?): when the host lists one other model
      # now, "; host main serves Y now: /model main:served follows it".
      # Nothing switches. One bounded listing (an explicit session lists
      # nothing at its turns, so a cached or saved id could be stale), kept
      # per error as #served_failure_line is. "" for anything else.
      # @return [String]
      def explicit_served_hint(error)
        return "" unless error.is_a?(LLM::BadRequest) && error.model_not_served?

        kept_error, kept_hint = @served_hint
        return kept_hint if kept_error.equal?(error)

        hint = explicit_served_hint_text(error)
        @served_hint = [error, hint]
        hint
      end
      private :explicit_served_hint

      def explicit_served_hint_text(error)
        name = effective_model_name
        entry = @host_registry.find_entry(error.host.to_s)
        return "" if entry.nil? || @host_registry.served?(name)

        # A failed listing's id is an older one (the saved list): no hint.
        listed = @host_registry.refresh_served!(ServedRef::WORD, max_age: 30, host: entry.name)
        now = listed&.id
        return "" if listed.nil? || listed.error || now.nil? || now == bare_model_name(name)

        "; host #{entry.name} serves #{now} now: /model #{entry.name}:served follows it"
      end
      private :explicit_served_hint_text

      # +name+'s resolved ref (ModelRef#ref).
      def model_ref_for(name)
        @host_registry.model_ref(name).ref
      end

      # The ref #switch_model! would switch +model_name+ to, checked the way it
      # checks one (UnknownHost, MissingModel), without switching.
      # @return [String]
      def model_switch_ref(model_name)
        model_ref_for(checked_switch_name(model_name))
      end

      # +model_name+ checked against the hosts (ModelProfile.check_host!), after
      # a host config.yml has now and the registry doesn't is taken in: a
      # running worker names a host added since it started.
      def checked_switch_name(model_name)
        required = ModelProfile.required_model_name(model_name)
        adopt_new_host!(required)
        ModelProfile.check_host!(required, hosts: @host_registry.entries)
      end
      private :checked_switch_name

      # Adopts (HostRegistry#adopt) the host +model_name+ names (a prefix, or
      # its alias's) when config.yml has it and the registry doesn't. Any
      # other name, a host config.yml lacks too, is left to check_host!.
      def adopt_new_host!(model_name)
        env = @host_registry.env
        host = HostConfig.model_ref(model_name, env: env, hosts: HostConfig.all(env: env)).host_name
        @host_registry.adopt(host) if host && !@host_registry.find_entry(host)
      end
      private :adopt_new_host!

      # A chain's inner alias is sent as written, not resolved again.
      def alias_chain?(name)
        parsed = @host_registry.model_ref(name)
        parsed.alias_name && @host_registry.model_ref(parsed.ref).alias_name
      end
      private :alias_chain?

      # Writes the effective model to +session+: the resolved ref, and the
      # name as typed when that differs (model_typed: an alias, for the
      # models: lookup after a resume). A warned alias chain keeps its name
      # here, as in #switch_model!, so a setup save won't apply its inner alias.
      def store_model!(session)
        name = effective_model_name
        ref = effective_model_ref
        session.model_name = alias_chain?(name) ? name : ref
        typed = typed_model_name
        session.model_typed = typed.to_s == ref ? nil : typed
        session
      end

      # The effective model's key (ModelOverlay.key_for its bare name): memory
      # overlays, guardrail rules' models:.
      # @return [String, nil]
      def model_key = @model_binding.model_key

      # The prompt profile for the effective model (see #profile_resolution).
      # @return [ModelProfile]
      def profile = profile_resolution.profile

      # Which profile the effective model gets and where that came from,
      # kept with the model choice it was resolved for
      # (ModelBinding#profile_resolution).
      # @return [ModelProfile::Resolution]
      def profile_resolution = @model_binding.profile_resolution

      # The model id sent for +full_ref+ (its alias applied, the host prefix
      # off): HostRegistry#sent_model_id, never resolving.
      def bare_model_name(full_ref)
        # The effective model's own served pin: the id the turn runs on.
        served_id = full_ref == effective_model_name ? @model_binding.served_id : nil
        @host_registry.sent_model_id(full_ref, served_id: served_id)
      end

      # The memory overlay keys follow the model sent (ModelBinding#sync_model_key!).
      def sync_model_key! = @model_binding.sync_model_key!
      private :sync_model_key!

      # The effective model's bare name for the guardrails' models: rules;
      # nil without a model name.
      def guardrail_model_name
        model = effective_model_name
        name = model && bare_model_name(model)
        name.to_s.strip.empty? ? nil : name
      end

      # Point the tool host (and a chat backend) at the effective model's host
      # (after /model, --model, resume).
      def sync_kernel_client!(model = effective_model)
        @client = model.client
        @tool_host.client = model.client if @tool_host.client != model.client
        backend_for(model)
      end

      # ── Model switching ────────────────────────────────────────────────────────

      # @param typed [String, nil] the name the model was typed as when
      #   +model_name+ is a stored ref (a resumed session's model_typed)
      # @return [String] the resolved ref the session stores (ModelRef#ref)
      def switch_model!(model_name, persist_default: false, typed: nil)
        # Pin the ref now; keep the typed alias for display and the resume path.
        checked = checked_switch_name(model_name)
        resolved = model_ref_for(checked)
        # A warned alias chain sends its target as written; don't apply that alias again.
        resolved = checked if alias_chain?(checked)
        choice = ModelChoice.new(name: resolved, typed: typed.to_s.strip.empty? ? model_name : typed.to_s.strip)
        @model_binding.switch!(choice)
        # A served ref keys with the id known now; the next turn start compares with it.
        @model_binding.pin_served!(@host_registry.cached_served_id(resolved))
        sync_model_key!
        reset_prompt!(:model)
        # The notes the new model's prompt loads at its next build, so /model,
        # /stats and the web name them before the next turn does.
        record_prompt_notes(model_notes) if @session
        record_prompt_parts([])
        sync_kernel_client!
        @client.invalidate_context_window!
        @metrics.forget_model_reports!
        # The last turn's ctx % was the old model's window's
        # (#announce_switched_context! sends the new one's).
        @last_context_status = nil
        ref = effective_model_ref
        if persist_default
          ConfigFile.write_default_model!(ref)
          @default_model_name = ref
        end
        ref
      end

      # A turn's start on a served model (main:served): the host listed now
      # (HostRegistry#refresh_served!, max_age 0: one bounded GET), and a
      # change since the id the session keyed with works as a /model nobody
      # typed (#follow_served!). Run before :turn_started, so its cut_after is
      # the new model's; the caller calls the answer after the emit, where
      # it raises an image error.
      # @return [#call] raises what the turn fails with, else sends the
      #   notice of a change (if any)
      def served_turn_start
        notice = follow_served!
        # The choice this start listed and pinned for (#generate_model).
        @served_start_choice = @model_binding.choice
        -> { hook_notify(notice, :info, "model") if notice }
      rescue StandardError => e
        -> { raise e }
      end
      private :served_turn_start

      # Lists a served model's host and follows a change: a refusal (it
      # lists none or several) raises ServedLookup::Refused, a failed listing
      # with nothing known raises its error (today's host-down line); a
      # failed listing with an id known keeps it (the request then fails or
      # retries on today's path). A change pins the new id (ModelBinding#follow!:
      # a --profile stays) and resets what /model resets, without writing
      # the session's model, its settings or config.yml: what doesn't fit
      # the new model is only said (ModelSwitchEffects.served_lines).
      # @return [String, nil] the notice "host main now serves Y (was X)",
      #   nil without a change or when nothing was known before
      def follow_served!
        name = effective_model_name
        now = @host_registry.refresh_served!(name, max_age: 0)
        return nil unless now
        raise ServedLookup::Refused, now.refusal if now.refusal
        # A Stop cut the listing: the turn's stop checks end it.
        return nil if now.error.is_a?(LLM::RequestCancelled)
        raise served_listing_error(name, now.error) if now.id.nil? && now.error

        was = @model_binding.served_id
        return nil if now.id.nil? || now.id == was

        previous_model = effective_model
        @model_binding.follow!(now.id)
        sync_model_key!
        # A worker's first listing is no change of what it sent.
        was ? reset_prompt!(:served) : @prompt_builder.reset!
        record_prompt_notes(model_notes) if @session
        record_prompt_parts([])
        sync_kernel_client!
        @client.invalidate_context_window!
        @metrics.forget_model_reports!
        @last_context_status = nil
        announce_switched_context!
        # Only on a change from an id known before (as the notice below): the
        # settings stay, so a worker's first listing would say it at each start.
        announce_model_switch_effects(ModelSwitchEffects.served_lines(self, effective_model, label: now.id, current: previous_model)) if was
        Log.info(:model, "served_changed", host: @host_registry.served_entry(name).name, id: now.id, was: was)
        was && "host #{@host_registry.served_entry(name).name} now serves #{now.id} (was #{was})"
      end
      private :follow_served!

      # What a turn-start listing that failed with nothing known raises: a
      # provider error as it is (its own line: can't reach host …),
      # anything else (a native host's "model listing failed") as a refusal
      # naming the host, never a chi error.
      def served_listing_error(name, error)
        return error if error.is_a?(LLM::ProviderError)

        ServedLookup::Refused.new("host #{@host_registry.served_entry(name).name} couldn't list its models: " \
                                  "#{error.message.to_s[0, 200]}")
      end
      private :served_listing_error

      # The model generate sends with (#effective_model). A served model
      # this turn's start didn't list for (a hook switched to main:served
      # after it: its pin came from a cache, maybe a week-old saved list) is
      # listed first (max_age 30) and pinned, so generate's reads agree.
      # @return [EffectiveModel]
      def generate_model
        name = effective_model_name
        if !@model_binding.choice.equal?(@served_start_choice) && @host_registry.served?(name)
          @model_binding.pin_served!(@host_registry.refresh_served!(name, max_age: 30)&.id)
          sync_model_key!
        end
        effective_model
      end
      private :generate_model

      # The line a /model switch leaves where it happened (ModelSwitchMark): a
      # between-turns notice, hook "model", in the CardStore and every UI but a
      # participant's; never a message. SessionCommands#switch_model decides.
      # @param from [String] the model's name before (as the bar shows it)
      # @param to [String] its name now
      def announce_model_switch(from:, to:)
        hook_notify(ModelSwitchMark.text(from: from, to: to), :info, ModelSwitchMark::HOOK)
      end

      # Each session-setting change a non-asking model switch makes (or, for
      # a served change, what the new model limits), as its
      # own line in the conversation (ModelSwitchEffects).
      def announce_model_switch_effects(lines)
        lines.each { |line| hook_notify(line, :info, ModelSwitchMark::HOOK) }
      end

      # Runs a /model's check or switch to +wanted+; a failure (UnknownHost,
      # MissingModel) leaves the between-turns warn notice of
      # ModelSwitchMark.failed_text and raises on.
      def marking_model_failure(wanted)
        yield
      rescue ModelProfile::MissingModel => e
        text = ModelSwitchMark.failed_text(still: effective_model_name, wanted: wanted, error: e)
        hook_notify(text, :warn, ModelSwitchMark::HOOK)
        raise
      end

      # After /model: how full the context is on the new model's window,
      # before its first turn: the last turn's count (the old model's
      # tokenizer's, replaced at the next generation) against the new model's
      # window (EffectiveModel#context_window, ContextWindow.resolve: the
      # running server first, one /props GET that a remote chat host is
      # spared; else the host's cached model list; else the configured
      # window) and the
      # session's budget. Sent as a :context_status event (the web's ctx
      # meter, the attached TUI's status row) with context_window_tokens, and
      # kept for a client that joins later (#session_state_snapshot; the
      # window in the metrics' context too, which a page counts from). A window
      # that can't be resolved sends usage nil: the UIs clear the % until the
      # next generation. Nothing before the session's first counted turn.
      # +configured_only+: the configured window only, never asking a server
      # (EffectiveModel#configured_context_window): a loaded session's (#session=).
      # @return [Hash, nil] the event sent
      def announce_switched_context!(configured_only: false)
        used = @metrics.snapshot.dig(:context, :used_tokens)
        return nil unless used.is_a?(Integer)

        model = effective_model
        window = configured_only ? model.configured_context_window : current_context_window(model)
        display = window && saved_context_status({ used_tokens: used, window_tokens: window.tokens })
        @last_context_status = display&.dup
        @metrics.note_context_window(window.tokens, window.source) if window
        usage = display && { estimated_pct: display[:est_pct], estimated_used_tokens: used, window_tokens: window.tokens,
                             window_source: window.source.to_s, source: "switch" }
        event = { type: :context_status, usage: usage, bucket: display&.dig(:bucket),
                  context_window_tokens: window&.tokens, context_window_source: window&.source&.to_s }
        @event_log.notify(event)
        event
      rescue StandardError => e
        Log.warn(:model, "switched_context_failed", error: e.class.name, msg: e.message.to_s[0, 200])
        nil
      end

      # Whether the last turn that named its model ran on another one than
      # the effective model; false before any (or when the ref can't be told).
      def model_switched_since_last_turn?
        last = @metrics.last_model_ref
        name = effective_model_name
        # A served model nothing is known of yet: not switched (an unknown ref's answer).
        return false if @host_registry.served?(name) && @model_binding.served_id.nil? && @host_registry.cached_served_id(name).nil?

        # The ref generations are counted under (#generation_model_ref), read
        # without a resolve: session= calls this, and it must hold on a broken one.
        !last.nil? && last != @host_registry.turn_ref(name, served_id: @model_binding.served_id)
      rescue StandardError => e
        Log.warn(:model, "switch_check_failed", error: e.class.name, msg: e.message.to_s[0, 200])
        false
      end
      private :model_switched_since_last_turn?

      # How long the effective model's host keeps this session's prompt
      # cache, in seconds (cache.ttl: PromptCache.ttl_seconds), when its chat
      # requests carry breakpoints (its chat host's adapter's
      # cache_breakpoints?); nil when they carry none: a local model, a host
      # that sends none, no model. The peer mail's cold hold reads it
      # (WorkerInbound::MailPart).
      # @return [Integer, nil]
      def remote_cache_ttl
        Degrade.call(:model, "remote_cache_ttl_unknown") do
          model = effective_model
          adapter = model.chat? ? @host_registry.adapter_for(model.entry) : nil
          LLM::PromptCache.ttl_seconds if adapter&.cache_breakpoints?(model.bare)
        end
      end

      private

      # Pick the loop for +model+ (EffectiveModel); the chat loop is pointed
      # at its host's adapter (one per host, kept for its cached model list)
      # and client (the window probe, the re-prefill's host).
      def backend_for(model)
        return @native_backend unless model.chat?

        @chat_backend_mutex.synchronize do
          @chat_backend ||= LLM::ChatLoop.new(kernel: @kernel, reprefill: @reprefill,
                                              stable_length: ->(text) { @prompt_builder.stable_length(text) })
          @chat_backend.adapter = @host_registry.adapter_for(model.entry)
          @chat_backend.client = model.client
          @chat_backend.session_id = session&.id
          @chat_backend
        end
      end

      # The window as +model+'s loop would see it (EffectiveModel#context_window).
      def current_context_window(model) = model.context_window

      # The effective model now, resolved on each call, never kept
      # (SessionModelSettings#effective_model). Raises as HostRegistry#resolve does.
      # @return [EffectiveModel]
      def effective_model(choice = @model_binding.choice) = @model_settings.effective_model(choice)
      public :effective_model

      # ── Prompt profile ─────────────────────────────────────────────────────────

      # The profile's resolve, keep, apply and retry are ModelBinding's
      # (#build_model_binding); these forward to it.
      def resolve_profile(choice) = @model_binding.resolve_profile(choice)
      def store_profile(choice, resolution) = @model_binding.store_profile(choice, resolution)
      def apply_profile(resolution) = @model_binding.apply_profile(resolution)
      def refresh_profile! = @model_binding.refresh_profile!
    end
  end
end
