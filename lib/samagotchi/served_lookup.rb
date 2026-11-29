# frozen_string_literal: true

require_relative "failure_line"
require_relative "log"
require_relative "model_list_store"
require_relative "served_ref"

module Samagotchi
  # What each host serves now, for the model value `served` (ServedRef): the
  # one id the host's own listing has. One per HostRegistry, keyed by host
  # name, under a mutex. Two reads:
  #
  # - #cached: no request, never raises. This lookup's last listing, else
  #   the host adapter's fresh model list (LLM::ModelListing#models_if_fresh),
  #   else the saved list (ModelListStore) when it has exactly one id; nil
  #   when nothing is known (the readers then send the word `served`). What
  #   every Bridge read, snapshot and session= sees.
  # - #refresh!: lists the host (HostRegistry#probe_model_ids: short
  #   timeouts, no retry) when the last listing is older than +max_age+,
  #   primes the adapter's list, and saves to ModelListStore when the ids
  #   changed or the saved entry is a day old. What a turn's start calls.
  #
  # Declared ids (hosts.<name>.models) never count.
  class ServedLookup
    # A turn that can't run on `served`: the host lists none or several
    # models. Its message is the line the turn fails with.
    class Refused < StandardError
      include UserError
    end

    # A refresh's answer: id, the one model the host serves (nil when
    # unknown or refused); refusal, the line a turn fails with when the host
    # lists none or several; error, the listing failure (the last known id
    # is kept with it).
    Resolution = Data.define(:id, :refusal, :error) do
      def initialize(id: nil, refusal: nil, error: nil) = super
    end

    # Seconds a saved-list read (hit or miss) is kept: chi web's polls don't
    # re-read model_lists.json per session per poll.
    SAVED_TTL = 10
    # Seconds after which an unchanged listing still rewrites the saved
    # entry (its 7-day TTL runs from its at).
    SAVE_REFRESH = 24 * 60 * 60
    # The most ids a refusal names.
    NAMES_SHOWN = 5

    # The line a turn fails with when +ids+ isn't exactly one id, else nil.
    # @return [String, nil]
    def self.refusal(host, ids)
      return "host #{host} lists no model; served needs exactly one" if ids.empty?
      return nil if ids.size == 1

      names = ids.first(NAMES_SHOWN).join(", ")
      names += ", …" if ids.size > NAMES_SHOWN
      "host #{host} lists #{ids.size} models (#{names}); served needs exactly one: pick one with /model"
    end

    # @param lister [#call] (entry) → the LLM::ModelInfo list the host lists now; raises on failure
    # @param adapter [#call] (entry) → the host's chat adapter, or nil (no request)
    # @param env [Hash] what ModelListStore is read and written with
    # @param clock [#call] monotonic seconds
    # @param now [#call] epoch seconds (the saved list's age)
    def initialize(lister:, adapter:, env: ENV, clock: nil, now: nil)
      @lister = lister
      @adapter = adapter
      @env = env
      @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      @now = now || -> { Time.now.to_i }
      @mutex = Mutex.new
      # host name => { ids:, at: } (this process's listings)
      @listed = {}
      # host name => [id or nil, at] (saved-list reads)
      @saved = {}
    end

    # The id +entry+'s host serves as far as known, with no request; nil
    # when nothing is known or the last listing was refused.
    # @return [String, nil]
    def cached(entry)
      listed = @mutex.synchronize { @listed[entry.name] }
      return single(listed[:ids]) if listed

      fresh = fresh_adapter_ids(entry)
      return single(fresh) if fresh

      saved_id(entry)
    rescue StandardError => e
      Log.debug(:model, "served_cached_failed", host: entry&.name, error: e.class.name, msg: e.message.to_s[0, 200])
      nil
    end

    # Lists +entry+'s host unless this lookup listed it less than +max_age+
    # seconds ago (nil or 0: always).
    # A listing that answered is the answer, whatever saving it does
    # (#save logs its own failure). Two listings at once: the one started
    # later is kept, an older one never overwrites it.
    # @return [Resolution]
    def refresh!(entry, max_age: 0)
      listed = @mutex.synchronize { @listed[entry.name] }
      return resolution(entry, listed[:ids]) if listed && max_age.to_f.positive? && (@clock.call - listed[:at]) < max_age

      started = @clock.call
      begin
        models = Array(@lister.call(entry))
      rescue StandardError => e
        Log.warn(:model, "served_list_failed", host: entry.name, error: e.class.name, msg: e.message.to_s[0, 200])
        return Resolution.new(id: previous_id(listed) || cached(entry), error: e)
      end
      ids = models.map { |model| model.id.to_s.strip }.reject(&:empty?).uniq
      kept = record(entry, ids, started)
      return resolution(entry, kept) unless kept.equal?(ids)

      Log.info(:model, "served_listed", host: entry.name, ids: ids.first(NAMES_SHOWN).join(","), count: ids.size) if ids != listed&.fetch(:ids, nil)
      save(entry, models, ids)
      resolution(entry, ids)
    end

    # Forget +entry+'s listing: the next #cached reads the adapter or the
    # saved list, the next #refresh! lists.
    def invalidate!(entry)
      @mutex.synchronize do
        @listed.delete(entry.name)
        @saved.delete(entry.name)
      end
    end

    private

    def single(ids) = ids&.size == 1 ? ids.first : nil

    # Keeps +ids+ as +entry+'s listing unless one started after +started+ is
    # there already. @return [Array<String>] the ids kept (+ids+ itself when
    # these were)
    def record(entry, ids, started)
      @mutex.synchronize do
        current = @listed[entry.name]
        next current[:ids] if current && current[:at] > started

        @listed[entry.name] = { ids: ids, at: started }
        ids
      end
    end

    def previous_id(listed) = listed && single(listed[:ids])

    def resolution(entry, ids)
      refusal = self.class.refusal(entry.name, ids)
      Resolution.new(id: refusal ? nil : ids.first, refusal: refusal)
    end

    # The adapter's list when it is fresh, else nil (never a GET).
    def fresh_adapter_ids(entry)
      adapter = @adapter.call(entry)
      models = adapter.respond_to?(:models_if_fresh) ? adapter.models_if_fresh : nil
      models&.map { |model| model.id.to_s }&.reject(&:empty?)
    end

    def saved_id(entry)
      kept = @mutex.synchronize { @saved[entry.name] }
      return kept.first if kept && (@clock.call - kept.last) < SAVED_TTL

      list = ModelListStore.find(entry.name, env: @env)
      id = list && !list.stale?(now: @now.call) ? single(list.ids) : nil
      @mutex.synchronize { @saved[entry.name] = [id, @clock.call] }
      id
    end

    # The adapter's list follows (the window and vision lookups see the new
    # id at once), and the saved list when the ids changed or it is a day
    # old. A host that lists nothing keeps its saved ids (ModelListStore).
    def save(entry, models, ids)
      adapter = @adapter.call(entry)
      adapter.store_models!(models) if adapter.respond_to?(:store_models!)
      saved = ModelListStore.find(entry.name, env: @env)
      return if saved && saved.ids == ids && saved.age(now: @now.call) < SAVE_REFRESH

      ModelListStore.save(entry.name, ids, at: @now.call, env: @env)
      @mutex.synchronize { @saved.delete(entry.name) }
    rescue StandardError => e
      Log.warn(:model, "served_save_failed", host: entry.name, error: e.class.name, msg: e.message.to_s[0, 200])
    end
  end
end
