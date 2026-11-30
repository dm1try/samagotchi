# frozen_string_literal: true

# The knowledge bundle's refresh (manifest.yml plugin: parts:): a source is
# re-read only when a search (or knowledge_add, for its new source) finds
# it stale, never between searches. The stale sources refresh on a thread
# the caller waits for at most its budget; past that, the answer is read
# from the index as it is and the thread finishes in the background (it is
# not joined at worker exit: a killed sqlite3 child is safe under WAL, and
# the next refresh redoes that batch). Each source refreshes under its own
# lock, taken without waiting: one held elsewhere is skipped.
class Plugin
  class Refresh
    # Items per index write (each one transaction under the index lock).
    GROUP = 200

    # @param build [#call] (source Hash) → its adapter
    def initialize(catalog, store, build:, clock: -> { Time.now.to_i })
      @catalog = catalog
      @store = store
      @build = build
      @clock = clock
      @progress = {}
    end

    # Refresh the +sources+ (records) that are stale, or every one of
    # +force+ (names), waiting at most +budget_ms+. +cancel+
    # (#cancelled?: ctx.cancel_controller) ends one between groups.
    # @return [Hash{String => Symbol}] name => :refreshed, :failed,
    #   :elsewhere (another refresh holds it) or :refreshing (still running)
    def run(sources, budget_ms:, force: [], cancel: nil)
      now = @clock.call
      due = sources.select { |source| force.include?(source["name"]) || Catalog.stale?(source, now) }
      return {} if due.empty?

      states = {}
      thread = Thread.new do
        Thread.current.report_on_exception = false
        due.each { |source| states[source["name"]] = one(source, cancel) }
      end
      thread.join(budget_ms / 1000.0)
      due.to_h { |source| [source["name"], states.fetch(source["name"], :refreshing)] }
    end

    # The share of +name+'s changed items written so far (0..1), nil when
    # it isn't running here.
    def progress(name) = @progress[name]

    private

    def one(source, cancel)
      name = source["name"]
      return :refreshing if @progress.key?(name)

      state = :refreshed
      held = @catalog.with_source_lock(name) do
        @progress[name] = 0.0
        state = refresh(source, cancel)
      ensure
        @progress.delete(name)
      end
      held ? state : :elsewhere
    end

    def refresh(source, cancel)
      name = source["name"]
      adapter = @build.call(source)
      @catalog.lock { @store.ensure_schema! }
      items = adapter.items
      old = @store.sigs(name)
      changed = items.reject { |item| old[item.key] == item.sig }
      gone = old.keys - items.map(&:key)
      changed.each_slice(GROUP).with_index do |group, index|
        return record(name, error: "cancelled") if cancel&.cancelled?

        rows = group.filter_map { |item| row(name, item, adapter) }
        @catalog.lock { @store.put(rows) }
        @progress[name] = ((index + 1) * GROUP.to_f / changed.size).clamp(0.0, 1.0)
      end
      @catalog.lock { @store.delete(gone.map { |key| [name, key] }) } unless gone.empty?
      record(name, skipped: adapter.skipped)
      :refreshed
    rescue StandardError => e
      record(name, error: "#{e.class.name.split("::").last}: #{e.message}"[0, 300])
      :failed
    end

    # The item as Store#put takes it, nil when its text can't be read.
    def row(name, item, adapter)
      text = adapter.text(item)
      return nil if text.nil?

      { source: name, key: item.key, title: item.title, ptr: item.ptr, url: item.url, path: item.path,
        updated_at: item.updated_at, sig: item.sig, chunks: Chunker.chunks(text, name: File.basename(item.title.to_s)) }
    end

    def record(name, error: nil, skipped: nil)
      counts = @store.exists? ? @store.counts.fetch(name, { items: 0, chunks: 0 }) : { items: 0, chunks: 0 }
      @catalog.update do |data|
        source = data["sources"].find { |entry| entry["name"] == name } or next
        if error
          source.merge!("last_error" => error, "last_error_at" => @clock.call)
        else
          source.merge!("refreshed_at" => @clock.call, "last_error" => nil, "last_error_at" => nil)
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
