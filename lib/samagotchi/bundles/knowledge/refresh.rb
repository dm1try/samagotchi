# frozen_string_literal: true

# The knowledge bundle's refresh (manifest.yml plugin: parts:): a source is
# re-read only when a search (or knowledge_add, for its new source) finds
# it stale, never between searches. The stale sources refresh on a thread
# the caller waits for at most its budget; past that, the answer is read
# from the index as it is and the thread finishes in the background (it is
# not joined at worker exit: a killed sqlite3 child is safe under WAL, and
# the next refresh redoes that batch). Each source refreshes under its own
# lock, taken without waiting: one held elsewhere is skipped. A source
# removed or added again (knowledge_add stamps a new gen) while it refreshes
# stops it: every index write and the record check, under the index lock,
# that the catalog still has the source at the gen it started with.
class Plugin
  class Refresh
    # Items per index write (each one transaction under the index lock).
    GROUP = 200

    # The source was removed or added again since the refresh began.
    class Dropped < StandardError; end

    # @param build [#call] (source Hash, ctx) → its adapter
    # @param background [#call] (source Hash) → whether a search never
    #   waits for it (a github fetch): it refreshes on a thread of its own
    # @param dropped [#call] (source Hash) once a refresh finds its source
    #   removed or added again, after its listing (a github clone renamed
    #   into place under a removed source)
    def initialize(catalog, store, build:, background: ->(_source) { false }, dropped: ->(_source) {},
                   clock: -> { Time.now.to_i })
      @catalog = catalog
      @store = store
      @build = build
      @background = background
      @dropped = dropped
      @clock = clock
      @progress = {}
    end

    # Refresh the +sources+ (records) that are stale, or every one of
    # +force+ (names), waiting at most +budget_ms+ (never for a background
    # one, unless forced). +cancel+ (#cancelled?: ctx.cancel_controller)
    # ends one between groups; +ctx+ goes to the adapters. Then #sweep,
    # whichever sources were due.
    # @return [Hash{String => Symbol}] name => :refreshed, :failed,
    #   :elsewhere (another refresh holds it, or the source changed under
    #   it: removed or added again) or :refreshing (still running)
    def run(sources, budget_ms:, force: [], cancel: nil, ctx: nil)
      refresh_due(sources, budget_ms, force, cancel, ctx).tap { sweep(ctx) }
    end

    # The share of +name+'s changed items written so far (0..1), nil when
    # it isn't running here.
    def progress(name) = @progress[name]

    # Every sessions source of the catalog, whichever a call selected,
    # loses the rows of a deleted, pruned or never-indexable session
    # (ctx.sessions.present_ids: file names only) before they can be hits,
    # and those an older SessionsAdapter rule indexed (#sweep_old_rule),
    # whatever the source's age, project or the call's budget. Not on a
    # participant's turn (its search never reads chi sources), nor in a
    # newer chi's index.
    def sweep(ctx)
      return if ctx.nil? || !ctx.turn_author.nil? || !@store.exists?

      names = @catalog.sources.select { |source| source["kind"] == CHI_KIND && source["location"] == "sessions" }
                      .map { |source| source["name"] }
      return if names.empty? || @store.newer?

      present = ctx.sessions.present_ids.to_h { |id| [id, true] }
      names.each do |name|
        sweep_old_rule(name)
        gone = @store.sigs(name).keys.reject { |id| present.key?(id) }
        @catalog.lock { @store.delete(gone.map { |id| [name, id] }) } unless gone.empty?
      end
    end

    private

    def refresh_due(sources, budget_ms, force, cancel, ctx)
      now = @clock.call
      due = sources.select { |source| force.include?(source["name"]) || Catalog.stale?(source, now) }
      return {} if due.empty?

      states = {}
      later, waited = due.partition { |source| !force.include?(source["name"]) && @background.call(source) }
      start = lambda do |group|
        Thread.new do
          Thread.current.report_on_exception = false
          group.each { |source| states[source["name"]] = one(source, cancel, ctx) }
        end
      end
      start.call(later) unless later.empty?
      start.call(waited).join(budget_ms / 1000.0) unless waited.empty?
      due.to_h { |source| [source["name"], states.fetch(source["name"], :refreshing)] }
    end

    # The sessions source +name+'s rows of an older rule (a sig without
    # RULE's prefix: indexed before a participant's turns were dropped) go,
    # read and deleted under the catalog lock (a refresh's put is too), and
    # its listed_at is cleared: the next listing is a full one, and stays
    # full until one completes.
    def sweep_old_rule(name)
      old = @catalog.lock do
        @store.sigs(name).reject { |_key, sig| SessionsAdapter.current?(sig) }.keys.tap do |keys|
          @store.delete(keys.map { |key| [name, key] }) unless keys.empty?
        end
      end
      return if old.empty?

      @catalog.update { |data| data["sources"].find { |entry| entry["name"] == name }&.delete("listed_at") }
    end

    def one(source, cancel, ctx)
      name = source["name"]
      return :refreshing if @progress.key?(name)

      state = :refreshed
      held = @catalog.with_source_lock(name) do
        @progress[name] = 0.0
        state = refresh(source, cancel, ctx)
      ensure
        @progress.delete(name)
      end
      held ? state : :elsewhere
    end

    # An adapter with #gone lists only what changed since its source's
    # listed_at (the sessions one): #gone says which old keys are gone. An
    # item that couldn't be read keeps listed_at at or before its
    # updated_at, so the next listing reads it again.
    def refresh(source, cancel, ctx)
      name = source["name"]
      listed_at = @clock.call
      @catalog.lock { @store.ensure_schema! }
      adapter = @build.call(source, ctx)
      items = adapter.items
      @catalog.lock { current!(source) }
      old = @store.sigs(name)
      changed = items.reject { |item| old[item.key] == item.sig }
      gone = adapter.respond_to?(:gone) ? adapter.gone(old.keys) : old.keys - items.map(&:key)
      changed.each_slice(GROUP).with_index do |group, index|
        return record(source, error: "cancelled") if cancel&.cancelled?

        rows = group.filter_map do |item|
          row(name, item, adapter).tap { |made| listed_at = [listed_at, item.updated_at.to_i].min if made.nil? && item.updated_at }
        end
        @catalog.lock { current!(source) && @store.put(rows) }
        @progress[name] = ((index + 1) * GROUP.to_f / changed.size).clamp(0.0, 1.0)
      end
      @catalog.lock { current!(source) && @store.delete(gone.map { |key| [name, key] }) } unless gone.empty?
      record(source, skipped: adapter.skipped, listed_at: listed_at)
      :refreshed
    rescue Dropped
      @dropped.call(source)
      :elsewhere
    rescue StandardError => e
      record(source, error: "#{e.class.name.split("::").last}: #{e.message}"[0, 300])
      :failed
    end

    # The item as Store#put takes it, nil when its text can't be read. An
    # adapter with #chunks makes its own (a session's: one line per message).
    def row(name, item, adapter)
      chunks = if adapter.respond_to?(:chunks)
                 adapter.chunks(item)
               else
                 (text = adapter.text(item)) && Chunker.chunks(text, name: File.basename(item.title.to_s))
               end
      return nil if chunks.nil?

      { source: name, key: item.key, title: item.title, ptr: item.ptr, url: item.url, path: item.path,
        updated_at: item.updated_at, sig: item.sig, chunks: chunks }
    end

    # Whether +source+ is still the catalog's at the gen it had when the
    # refresh began (a source from before gens has none: nil == nil). Call
    # under the index lock, which knowledge_add and knowledge_remove take.
    # @raise [Dropped] removed, or added again
    def current!(source)
      now = @catalog.source(source["name"])
      raise Dropped unless now && now["gen"] == source["gen"]

      true
    end

    # Writes the refresh's outcome on the source, only when it is still the
    # one refreshed (#current!): never on a source added again since.
    def record(refreshed, error: nil, skipped: nil, listed_at: nil)
      name = refreshed["name"]
      counts = @store.exists? ? @store.counts.fetch(name, { items: 0, chunks: 0 }) : { items: 0, chunks: 0 }
      @catalog.update do |data|
        source = data["sources"].find { |entry| entry["name"] == name } or next
        next unless source["gen"] == refreshed["gen"]

        if error
          source.merge!("last_error" => error, "last_error_at" => @clock.call)
        else
          source.merge!("refreshed_at" => @clock.call, "listed_at" => listed_at, "last_error" => nil, "last_error_at" => nil)
          source["skipped"] = skipped.transform_keys(&:to_s).reject { |_, n| n.zero? } if skipped
        end
        source.merge!("items" => counts[:items], "chunks" => counts[:chunks])
      end
      error ? :failed : :refreshed
    rescue StandardError
      error ? :failed : :refreshed
    end
  end
end
