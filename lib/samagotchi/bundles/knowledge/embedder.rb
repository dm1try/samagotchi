# frozen_string_literal: true

# The knowledge bundle's embedder (manifest.yml plugin: parts:): meaning
# search's one door to the embedding server (the embed_url setting, a local
# `llama-server --embeddings`; chi never starts it), and the embedding pass
# that gives a catalog's chunks their vectors (docs/internals/knowledge.md,
# Meaning search).
#
# The server is loopback only: indexed text is third-party and private and
# never leaves the machine. Its refusal texts and failure messages are
# this class's (one message per condition); the plugin adds where it shows
# them.
#
# The pass runs one per catalog at a time across workers (embed.lock, taken
# without waiting). Catalog#lock is blocking and not re-entrant: it is held
# only around a Store write, never around an HTTP call, never nested.
require "fileutils"
require "uri"

class Plugin
  class Embedder
    # The server failed: what, and its host and port. +unreachable?+: it
    # didn't answer at all (refused, timed out, cancelled), as opposed to
    # answering with an error or a wrong shape.
    class Error < StandardError
      def initialize(message, unreachable: false)
        super(message)
        @unreachable = unreachable
      end

      def unreachable? = @unreachable

      # It didn't answer in time (unreachable, or one slow text).
      def timed_out? = @unreachable && message.include?("timed out")
    end

    DEFAULT_MODEL = "embeddinggemma-2"
    LOOPBACK = %w[127.0.0.1 ::1 localhost].freeze
    LOCK = "embed.lock"
    # Texts per request, the pending chunks read per round (their requests
    # run at once: the server's slots), and a request's timeout.
    BATCH = 16
    ROUND = 64
    PASS_TIMEOUT = 30
    # A search's query embedding: the turn waits on it.
    QUERY_TIMEOUT = 2
    # A text any working server embeds: asked before a chunk is recorded
    # as rejected, so a server that rejects everything (no --embeddings,
    # another model's dimensions) never marks the index done.
    CHECK_TEXT = "title: check | text: a short note."

    # nil when +url+ may be the embedding server, else why not.
    def self.refusal(url)
      uri = URI.parse(url.to_s.strip)
      return "embed_url #{url.to_s[0, 100].inspect} isn't an http:// URL with a host" unless uri.is_a?(URI::HTTP) && uri.hostname

      host = uri.hostname
      return nil if LOOPBACK.include?(host)

      "embed_url's host #{host} isn't this machine (127.0.0.1, ::1 or localhost): indexed text never leaves it"
    rescue URI::InvalidURIError
      "embed_url #{url.to_s[0, 100].inspect} isn't a URL"
    end

    # Why meaning search is off on a sqlite3 without the CLI's sha3().
    def self.no_sha3(sqlite, why) = "meaning search needs the sqlite3 CLI's sha3(); #{sqlite}: #{why}"

    # @param url [String] the server (a refusal-free one)
    # @param model [String, nil] the vectors' label (a change rebuilds them)
    def initialize(url, model: nil)
      @url = url.to_s.strip.chomp("/")
      @model = model.to_s.strip.empty? ? DEFAULT_MODEL : model.to_s.strip
      uri = URI.parse(@url)
      @where = "#{uri.hostname.include?(":") ? "[#{uri.hostname}]" : uri.hostname}:#{uri.port}"
    end

    attr_reader :model

    # A search's query as a vector (the model card's query form), within
    # QUERY_TIMEOUT and the turn's cancel.
    # @raise [Error]
    def query(text, ctx:)
      texts(["task: search result | query: #{text}"], ctx: ctx, timeout: QUERY_TIMEOUT, cancel: ctx.cancel_controller).first
    end

    # The vectors of +inputs+, in their order.
    # @raise [Error] the server didn't answer, answered an error, or not
    #   data[].embedding of Vectors::DIM numbers per input
    def texts(inputs, ctx:, timeout:, cancel: nil)
      response = ctx.http.post_json("#{@url}/v1/embeddings", { input: inputs }, timeout: timeout, cancel: cancel)
      raise Error, "the embedding server at #{@where} answered #{response.status}" unless response.ok?

      vectors(response, inputs.size)
    rescue Samagotchi::Plugin::HttpError => e
      raise Error.new("the embedding server at #{@where} is not reachable (#{e.message.sub(/\A[A-Z]+ \S+: /, "")})",
                      unreachable: true)
    end

    # The embedding pass over +catalog+'s index: every chunk without a
    # vector gets one. Skipped when another holds embed.lock.
    # @return [Symbol] :done, :failed (the error recorded in the db) or
    #   :elsewhere
    def pass(catalog, store, ctx)
      FileUtils.mkdir_p(catalog.dir, mode: 0o700)
      File.open(File.join(catalog.dir, LOCK), File::RDWR | File::CREAT, 0o600) do |file|
        return :elsewhere unless file.flock(File::LOCK_EX | File::LOCK_NB)

        run_pass(catalog, store, ctx)
      end
    end

    private

    def run_pass(catalog, store, ctx)
      catalog.lock { store.ensure_schema! }
      catalog.lock { store.ensure_vectors! } unless store.vectors?
      meta = store.vector_meta
      catalog.lock { store.reset_vectors(@model) } if meta["vec_model"] != @model
      catalog.lock { store.hash_chunks }
      seen = {}
      loop do
        rows = store.pending(ROUND)
        # Each round writes a row per pending hash; one met again means a
        # write was lost: stop rather than ask again forever.
        break if rows.empty? || rows.all? { |row| seen.key?(row["hash"]) }

        rows.each { |row| seen[row["hash"]] = true }
        vectors, error = embed(rows, ctx)
        catalog.lock { store.put_vectors(vectors) } unless vectors.empty?
        raise error if error
      end
      catalog.lock do
        # Hashed again first: an item re-put during the pass has new chunks
        # (hash NULL) whose text may still have its vec row.
        store.hash_chunks
        store.sweep_vectors
        store.vec_error = nil if meta.key?("vec_error")
      end
      :done
    rescue Store::NewerSchema
      :failed # a newer chi's index: nothing written in it, not even the error (ensure_schema! logged it)
    rescue Error, Store::Error => e
      record(catalog, store, e.message)
      :failed
    end

    def record(catalog, store, message)
      Samagotchi::Log.warn(:plugins, "knowledge_embed_failed", bundle: "knowledge", msg: message)
      catalog.lock { store.vec_error = message }
    rescue Store::Error
      nil
    end

    # [the vectors ({hash:, short:, full:}) of the slices that got them,
    # the first slice's Error or nil]: the requests run at once, and every
    # one is waited for (none outlives the pass's embed.lock).
    def embed(rows, ctx)
      threads = rows.each_slice(BATCH).map do |slice|
        Thread.new do
          Thread.current.report_on_exception = false
          embed_slice(slice, ctx)
        end
      end
      vectors = []
      error = nil
      threads.each do |thread|
        vectors.concat(thread.value)
      rescue Error => e
        error ||= e
      end
      [vectors, error]
    end

    # A slice's vectors; a request that fails is asked again one text at a
    # time, and a text the server rejects or times out on alone, while it
    # embeds CHECK_TEXT, is done without a vector (never asked again). A
    # server that doesn't answer, or fails CHECK_TEXT too, ends the pass.
    def embed_slice(slice, ctx)
      found = begin
        texts(slice.map { |row| document(row) }, ctx: ctx, timeout: PASS_TIMEOUT)
      rescue Error
        checked = { done: false }
        slice.map { |row| alone(row, ctx, checked) }
      end
      slice.zip(found).map do |row, vector|
        { hash: row["hash"], short: vector && Vectors.short(vector), full: vector && Vectors.full(vector) }
      end
    end

    def alone(row, ctx, checked)
      texts([document(row)], ctx: ctx, timeout: PASS_TIMEOUT).first
    rescue Error => e
      raise if e.unreachable? && !e.timed_out?

      unless checked[:done]
        texts([CHECK_TEXT], ctx: ctx, timeout: PASS_TIMEOUT)
        checked[:done] = true
      end
      nil
    end

    # A chunk in the model card's document form.
    def document(row) = "title: #{row["title"]} | text: #{row["body"]}"

    def vectors(response, count)
      data = begin
        response.json
      rescue Samagotchi::Plugin::HttpError
        nil
      end
      data = data["data"] if data.is_a?(Hash)
      shaped = data.is_a?(Array) && data.size == count && data.all? do |entry|
        entry.is_a?(Hash) && entry["index"].is_a?(Integer) && entry["embedding"].is_a?(Array) &&
          entry["embedding"].size == Vectors::DIM && entry["embedding"].all?(Numeric)
      end
      unless shaped
        raise Error, "the embedding server at #{@where} answered without #{count} vectors of #{Vectors::DIM} numbers"
      end

      data.sort_by { |entry| entry["index"] }.map { |entry| entry["embedding"] }
    end
  end
end
