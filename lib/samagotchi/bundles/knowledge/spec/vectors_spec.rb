# frozen_string_literal: true

require "samagotchi/testing/rspec"

# The knowledge bundle's vector maths (Vectors: pure functions).
RSpec.describe "The knowledge bundle's vectors", :bundle do
  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:vectors) { load_bundle(bundle_dir).namespace::Plugin::Vectors }

  def unit(*hot, dim: 768)
    Array.new(dim, 0.0).tap { |vec| hot.each { |i| vec[i] = 1.0 / Math.sqrt(hot.size) } }
  end

  def hex(bytes) = bytes.unpack1("H*")

  it "quantises to signed bytes, clamped, and cuts the scan vector to 256 re-normalised" do
    expect(vectors.quantise([1.0, -1.0, 0.5, 2.0, -3.0]).unpack("c*")).to eq([127, -127, 64, 127, -127])
    vec = unit(0, 300)
    expect(vectors.short(vec).bytesize).to eq(256)
    expect(vectors.short(vec).unpack1("c*")).to eq(127) # 0.707 re-normalised to 1.0 without dim 300
    expect(vectors.full(vec).bytesize).to eq(768)
    expect(vectors.head(Array.new(768, 0.0))).to eq(Array.new(256, 0.0))
  end

  it "scans for the best chunks and re-ranks them by the full vectors" do
    rows = [
      { "chunk" => 1, "s" => hex(vectors.short(unit(1))), "f" => hex(vectors.full(unit(1))) },
      { "chunk" => 2, "s" => hex(vectors.short(unit(0, 5))), "f" => hex(vectors.full(unit(0, 5, 400))) },
      { "chunk" => 3, "s" => hex(vectors.short(unit(0))), "f" => hex(vectors.full(unit(0))) }
    ]
    query = unit(0, 400)
    best = vectors.scan(rows, vectors.head(query), keep: 2)
    expect(best).to eq([3, 2])
    expect(vectors.rerank(rows.select { |row| best.include?(row["chunk"]) }, query)).to eq([2, 3])
  end

  it "merges ranked lists by reciprocal rank, equal weights, first met first on a tie" do
    a = [%w[d a.md], %w[d b.md]]
    b = [%w[d c.md], %w[d a.md]]
    expect(vectors.merge([a, b])).to eq([%w[d a.md], %w[d c.md], %w[d b.md]])
    expect(vectors.merge([[], b])).to eq(b)
  end
end
