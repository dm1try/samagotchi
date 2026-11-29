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
    # Seconds a failed listing is remembered for a caller that takes an old
    # listing (max_age > 0: System 1, side asks): a host that is down fails
    # those fast, not one bounded listing each. A turn's start (max_age 0)
    # always lists.
    FAILED_TTL = 30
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

    # The ids a listing names (LLM::ModelInfo list): stripped, no blanks,
    # each once. What "exactly one" counts, here and on the pickers.
    # @return [Array<String>]
    def self.ids_of(models) = Array(models).map { |model| model.id.to_s.strip }.reject(&:empty?).uniq

    # The one id +models+ names, nil for none or several: the id a served
    # ref on that host resolves to (the pickers' served row).
    # @return [String, nil]
    def self.one_id(models)
      ids = ids_of(models)
      ids.size == 1 ? ids.first : nil
    end

    # @param lister [#call] (entry, timeout: seconds when capped,
    #   cancel_controller: when given) → the
    #   LLM::ModelInfo list the host lists now; raises on failure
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
      # host name => [error, at] (the last listing that failed)
      @failed = {}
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
    # +timeout+ (seconds), when given, caps the listing's own timeouts
    # (System 1's ask spends its deadline on it).
    # @return [Resolution]
    # +cancel_controller+, when given, cuts the listing (a judgment's Stop).
    def refresh!(entry, max_age: 0, timeout: nil, cancel_controller: nil)
      listed, failed = @mutex.synchronize { [@listed[entry.name], @failed[entry.name]] }
      old_ok = max_age.to_f.positive?
      return resolution(entry, listed[:ids]) if listed && old_ok && (@clock.call - listed[:at]) < max_age
      return Resolution.new(id: previous_id(listed) || cached(entry), error: failed.first) if failed && old_ok && (@clock.call - failed.last) < FAILED_TTL

      started = @clock.call
      begin
        options = { timeout: timeout, cancel_controller: cancel_controller }.compact
        models = Array(options.empty? ? @lister.call(entry) : @lister.call(entry, **options))
      rescue StandardError => e
        Log.warn(:model, "served_list_failed", host: entry.name, error: e.class.name, msg: e.message.to_s[0, 200])
        # A Stop says nothing about the host.
        @mutex.synchronize { @failed[entry.name] = [e, @clock.call] } unless e.class.name.end_with?("RequestCancelled")
        return Resolution.new(id: previous_id(listed) || cached(entry), error: e)
      end
      @mutex.synchronize { @failed.delete(entry.name) }
      ids = self.class.ids_of(models)
      kept = record(entry, ids, started)
      return resolution(entry, kept) unless kept.equal?(ids)

      Log.info(:model, "served_listed", host: entry.name, ids: ids.first(NAMES_SHOWN).join(","), count: ids.size) if ids != listed&.fetch(:ids, nil)
      save(entry, models, ids)
      resolution(entry, ids)
    end

    # The line a turn would fail with because this lookup's last listing of
    # +entry+'s host named none or several models, else nil (nothing listed
    # yet, or one id). No request: what System 1's #target reads.
    # @return [String, nil]
    def cached_refusal(entry)
      listed = @mutex.synchronize { @listed[entry.name] }
      listed && self.class.refusal(entry.name, listed[:ids])
    end

    # Forget +entry+'s listing: the next #cached reads the adapter or the
    # saved list, the next #refresh! lists.
    def invalidate!(entry)
      @mutex.synchronize do
        @listed.delete(entry.name)
        @saved.delete(entry.name)
        @failed.delete(entry.name)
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
