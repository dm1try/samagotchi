# frozen_string_literal: true

# The knowledge bundle's vector maths (manifest.yml plugin: parts:), pure
# functions with no I/O: a chunk's embedding stored as signed bytes (its
# first SHORT dimensions re-normalised, for the scan; all DIM, for the
# re-rank), the scan, the re-rank and the rank merge a search with meaning
# search on runs (docs/internals/knowledge.md, Meaning search).
class Plugin
  module Vectors
    # The scan's dimensions (the first of the model's, re-normalised).
    SHORT = 256
    # The model's dimensions (EmbeddingGemma 2).
    DIM = 768
    # The best chunks of the scan the full vectors re-rank.
    RESCORE = 100
    # Reciprocal rank fusion's constant.
    RRF_K = 60

    module_function

    # +floats+ as a packed String of signed bytes (x * 127, clamped).
    def quantise(floats) = floats.map { |x| (x * 127).round.clamp(-127, 127) }.pack("c*")

    # The first SHORT of +floats+, re-normalised to unit length.
    def head(floats)
      head = floats.first(SHORT)
      norm = Math.sqrt(head.sum { |x| x * x })
      norm.zero? ? head : head.map { |x| x / norm }
    end

    # A chunk's scan vector: its head, quantised.
    def short(floats) = quantise(head(floats))

    # A chunk's re-rank vector: all of it, quantised.
    def full(floats) = quantise(floats)

    # The +keep+ best chunk ids of +rows+ ({"chunk", "s" (hex bytes)}) by
    # their dot product with +query+ (the query's head, floats), best first.
    def scan(rows, query, keep:)
      rows.map { |row| [dot([row["s"]].pack("H*").unpack("c*"), query), row["chunk"]] }
          .max_by(keep) { |score, _| score }.map(&:last)
    end

    # The chunk ids of +rows+ ({"chunk", "f" (hex bytes)}) by their dot
    # product with +query+ (all of the query's floats), best first.
    def rerank(rows, query)
      rows.map { |row| [dot([row["f"]].pack("H*").unpack("c*"), query), row["chunk"]] }
          .sort_by { |score, _| -score }.map(&:last)
    end

    # The items of +lists+ (each a ranked list of keys: [source, key]) by
    # reciprocal rank fusion, equal weights, best first (ties: the order
    # they were first met in).
    def merge(lists)
      score = Hash.new(0.0)
      lists.each { |list| list.each_with_index { |key, rank| score[key] += 1.0 / (RRF_K + rank + 1) } }
      score.each_with_index.sort_by { |(_, value), index| [-value, index] }.map { |(key, _), _| key }
    end

    def dot(bytes, floats)
      sum = 0.0
      i = 0
      size = [bytes.size, floats.size].min
      while i < size
        sum += bytes[i] * floats[i]
        i += 1
      end
      sum
    end
  end
end
