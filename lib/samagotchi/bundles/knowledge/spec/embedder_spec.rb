# frozen_string_literal: true

require "fileutils"
require "samagotchi/testing/rspec"

# The knowledge bundle's embedder and its embedding pass, on the kit's fake
# ctx.http (no server, no socket) and the real sqlite3 CLI.
RSpec.describe "The knowledge bundle's embedder", :bundle do
  before { skip "SAMAGOTCHI_SKIP_SQLITE=1" if ENV["SAMAGOTCHI_SKIP_SQLITE"] == "1" }

  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:url) { "http://127.0.0.1:18089" }
  let(:endpoint) { "#{url}/v1/embeddings" }
  let(:bundle) { load_bundle(bundle_dir) }
  let(:ns) { bundle.namespace::Plugin }
  let(:embedder) { ns::Embedder.new(url) }
  let(:dir) { File.join(sandbox.state_dir, "plugins", "knowledge", "catalogs", "c") }
  let(:catalog) { ns::Catalog.new(dir, kind: :named, label: "catalog c", name: "c") }
  let(:store) { ns::Store.new(dir, sqlite: bundle.plugin.sqlite).tap { |store| catalog.lock { store.ensure_schema! } } }

  # A text's vector: one axis per known word in it.
  AXES = { "alpha" => 0, "beta" => 1, "gamma" => 2 }.freeze

  def vector(text)
    Array.new(768, 0.0).tap do |vec|
      AXES.each { |word, axis| vec[axis] = 1.0 if text.include?(word) }
      vec[767] = 1.0 if vec.none?(&:positive?)
    end
  end

  def serve(reject: nil)
    bundle.http.stub(:post, endpoint) do |request|
      inputs = request.json["input"]
      next { status: 400, body: "too long" } if reject && inputs.any? { |input| input.include?(reject) }

      { json: { data: inputs.each_with_index.map { |input, index| { index: index, embedding: vector(input) } }.reverse } }
    end
  end

  def item(key, body)
    { source: "docs", key: key, title: key, ptr: key, url: nil, path: key, updated_at: 1, sig: body.size.to_s,
      chunks: [{ title: key, body: body, line: 1 }] }
  end

  def coverage = store.vector_coverage(sources: %w[docs])

  describe ".refusal" do
    it "takes a loopback URL only" do
      %w[http://127.0.0.1:18089 http://[::1]:18089 http://localhost:1/ https://localhost:9].each do |ok|
        expect(ns::Embedder.refusal(ok)).to be_nil, ok
      end
      expect(ns::Embedder.refusal("http://10.0.0.5:8080")).to eq(
        "embed_url's host 10.0.0.5 isn't this machine (127.0.0.1, ::1 or localhost): indexed text never leaves it"
      )
      expect(ns::Embedder.refusal("http://localhost.evil.com:80")).to include("isn't this machine")
      expect(ns::Embedder.refusal("ftp://127.0.0.1")).to include("isn't an http:// URL")
      expect(ns::Embedder.refusal("not a url")).to include("isn't a URL")
    end
  end

  describe "#texts" do
    it "posts the inputs and returns their vectors in input order" do
      serve
      expect(embedder.texts(%w[beta alpha], ctx: bundle.ctx, timeout: 1)).to eq([vector("beta"), vector("alpha")])
      expect(bundle.http.requests.map { |request| [request.url, request.json] }).to eq([[endpoint, { "input" => %w[beta alpha] }]])
    end

    it "embeds a query in the model card's query form" do
      serve
      embedder.query("alpha?", ctx: bundle.ctx)
      expect(bundle.http.requests.last.json).to eq("input" => ["task: search result | query: alpha?"])
    end

    it "raises one message per failure: refused (unreachable), an error status, a wrong shape" do
      bundle.http.stub(:post, endpoint, error: :refused)
      expect { embedder.texts(["x"], ctx: bundle.ctx, timeout: 1) }.to raise_error(ns::Embedder::Error) { |error|
        expect(error.message).to eq("the embedding server at 127.0.0.1:18089 is not reachable (connection refused)")
        expect(error).to be_unreachable
      }
      bundle.http.stub(:post, endpoint, status: 500, body: "oops")
      expect { embedder.texts(["x"], ctx: bundle.ctx, timeout: 1) }.to raise_error(ns::Embedder::Error) { |error|
        expect(error.message).to eq("the embedding server at 127.0.0.1:18089 answered 500")
        expect(error).not_to be_unreachable
      }
      [{ json: { data: [{ index: 0, embedding: [0.1] * 3 }] } }, { body: "<html>" }, { json: { data: [] } }].each do |answer|
        bundle.http.stub(:post, endpoint, **answer)
        expect { embedder.texts(["x"], ctx: bundle.ctx, timeout: 1) }
          .to raise_error(ns::Embedder::Error, "the embedding server at 127.0.0.1:18089 answered without 1 vectors of 768 numbers")
      end
    end
  end

  describe "#pass" do
    it "adds the vectors' tables to a db that has none, embeds every chunk, and sweeps the gone ones" do
      store.put([item("a.md", "alpha"), item("b.md", "beta"), item("c.md", "gamma")])
      serve
      expect(store.vectors?).to be(false)
      expect(embedder.pass(catalog, store, bundle.ctx)).to eq(:done)
      expect(coverage).to eq(total: 3, done: 3)
      expect(store.vector_meta).to eq("vec_model" => "embeddinggemma-2")
      expect(bundle.http.requests.first.json["input"]).to include("title: a.md | text: alpha")

      store.delete([%w[docs c.md]])
      embedder.pass(catalog, store, bundle.ctx)
      expect(store.select("select count(*) as n from vec;").first["n"]).to eq(2)
    end

    it "embeds in requests of 16, and nothing again once done" do
      store.put((1..40).map { |n| item("n#{n}.md", "note #{n}") })
      serve
      embedder.pass(catalog, store, bundle.ctx)
      expect(bundle.http.requests.map { |request| request.json["input"].size }.sort).to eq([8, 16, 16])
      embedder.pass(catalog, store, bundle.ctx)
      expect(bundle.http.requests.size).to eq(3)
    end

    it "records a text the server rejects alone as done without a vector, and finishes" do
      store.put([item("a.md", "alpha"), item("b.md", "beta poison"), item("c.md", "gamma")])
      serve(reject: "poison")
      expect(embedder.pass(catalog, store, bundle.ctx)).to eq(:done)
      expect(coverage).to eq(total: 3, done: 3)
      expect(store.short_vectors(sources: %w[docs]).map { |row| row["key"] }).to contain_exactly("a.md", "c.md")
      expect(bundle.http.requests.map { |request| request.json["input"].size }).to eq([3, 1, 1, 1, 1])
    end

    it "ends at a server that rejects every text (500, or another model's vectors), recording nothing as done" do
      store.put([item("a.md", "alpha"), item("b.md", "beta")])
      [{ status: 500, body: "no --embeddings" }, { json: { data: [{ index: 0, embedding: [0.1] * 1024 }] } }].each do |answer|
        bundle.http.stub(:post, endpoint, **answer)
        expect(embedder.pass(catalog, store, bundle.ctx)).to eq(:failed)
        expect(coverage).to eq(total: 2, done: 0)
        expect(store.vector_meta["vec_error"]).to start_with("the embedding server at 127.0.0.1:18089 answered")
      end
      serve
      expect(embedder.pass(catalog, store, bundle.ctx)).to eq(:done)
      expect(store.short_vectors(sources: %w[docs]).size).to eq(2)
    end

    it "ends at a server that doesn't answer, writing nothing, the error recorded for every worker; a pass that finishes clears it" do
      store.put([item("a.md", "alpha"), item("b.md", "beta")])
      bundle.http.stub(:post, endpoint, error: :refused)
      expect(embedder.pass(catalog, store, bundle.ctx)).to eq(:failed)
      expect(coverage).to eq(total: 2, done: 0)
      expect(store.vector_meta["vec_error"]).to eq("the embedding server at 127.0.0.1:18089 is not reachable (connection refused)")

      serve
      expect(embedder.pass(catalog, store, bundle.ctx)).to eq(:done)
      expect(coverage).to eq(total: 2, done: 2)
      expect(store.vector_meta).not_to have_key("vec_error")
    end

    it "writes what the round's other requests got when one fails, waiting for all of them" do
      store.put([*(1..16).map { |n| item("n#{n}.md", "note #{n}") }, item("down.md", "down here")])
      bundle.http.stub(:post, endpoint) do |request|
        inputs = request.json["input"]
        next { error: :refused } if inputs.any? { |input| input.include?("down here") }

        { json: { data: inputs.each_with_index.map { |input, index| { index: index, embedding: vector(input) } } } }
      end
      expect(embedder.pass(catalog, store, bundle.ctx)).to eq(:failed)
      done = coverage[:done]
      expect(done).to be_between(1, 16) # the slice without down.md, whichever it was
      expect(store.short_vectors(sources: %w[docs]).map { |row| row["key"] }).not_to include("down.md")
      expect(store.vector_meta["vec_error"]).to include("not reachable (connection refused)")
    end

    it "records a text the server times out on alone as done without a vector, while it answers the check" do
      store.put([item("a.md", "alpha"), item("b.md", "beta slow"), item("c.md", "gamma")])
      bundle.http.stub(:post, endpoint) do |request|
        inputs = request.json["input"]
        next { error: :timeout } if inputs.any? { |input| input.include?("slow") }

        { json: { data: inputs.each_with_index.map { |input, index| { index: index, embedding: vector(input) } } } }
      end
      expect(embedder.pass(catalog, store, bundle.ctx)).to eq(:done)
      expect(coverage).to eq(total: 3, done: 3)
      expect(store.short_vectors(sources: %w[docs]).map { |row| row["key"] }).to contain_exactly("a.md", "c.md")

      store.put([item("d.md", "delta")])
      bundle.http.stub(:post, endpoint, error: :timeout)
      expect(embedder.pass(catalog, store, bundle.ctx)).to eq(:failed)
      expect(coverage).to eq(total: 4, done: 3)
    end

    it "keeps the vector of an item re-put during the pass (hashed again before the sweep)" do
      store.put([item("a.md", "alpha")])
      reput = false
      bundle.http.stub(:post, endpoint) do |request|
        unless reput
          reput = true
          store.put([item("a.md", "alpha")]) # new chunk ids, hash NULL: what another worker's refresh does
        end
        { json: { data: request.json["input"].each_with_index.map { |input, index| { index: index, embedding: vector(input) } } } }
      end
      expect(embedder.pass(catalog, store, bundle.ctx)).to eq(:done)
      expect(store.select("select count(*) as n from vec;").first["n"]).to eq(1)
      expect(coverage).to eq(total: 1, done: 1)
      expect(bundle.http.requests.size).to eq(1)
    end

    it "drops and rebuilds the vectors when the model label changes" do
      store.put([item("a.md", "alpha")])
      serve
      embedder.pass(catalog, store, bundle.ctx)
      ns::Embedder.new(url, model: "embeddinggemma-2-q4").pass(catalog, store, bundle.ctx)
      expect(store.vector_meta).to eq("vec_model" => "embeddinggemma-2-q4")
      expect(coverage).to eq(total: 1, done: 1)
      expect(bundle.http.requests.size).to eq(2)
    end

    it "skips while another process runs one (embed.lock)" do
      store.put([item("a.md", "alpha")])
      lock = File.join(catalog.dir, "embed.lock")
      holder = IO.popen([RbConfig.ruby, "-e", "f = File.open(ARGV[0], File::RDWR | File::CREAT); f.flock(File::LOCK_EX); " \
                                              "puts :held; $stdout.flush; sleep 5", lock])
      expect(holder.gets).to eq("held\n")
      expect(embedder.pass(catalog, store, bundle.ctx)).to eq(:elsewhere)
      expect(bundle.http.requests).to eq([])
    ensure
      Process.kill("KILL", holder.pid) if holder
      holder&.close
    end
  end
end
