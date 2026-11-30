# frozen_string_literal: true

# The knowledge bundle's FTS5 query (manifest.yml plugin: parts:): the
# model's words become a MATCH string the bundle builds, never one it
# passes on. A word with no letter or digit is dropped (`"login" AND "--"`
# finds nothing, and an empty MATCH is a syntax error); each kept word is
# quoted (a quote in it doubled), the last also as a prefix ("sqli"*).
class Plugin
  module Query
    # Words past this are left out.
    MAX_WORDS = 16

    module_function

    # The words of +text+ that have a letter or a digit.
    # @return [Array<String>]
    def words(text)
      text.to_s.split(/\s+/).select { |word| word.match?(/[\p{L}\p{N}]/) }.first(MAX_WORDS)
    end

    # The MATCH string joining +words+ by +op+ ("AND", "OR"); nil for none.
    def build(words, op: "AND")
      return nil if words.empty?

      quoted = words.map { |word| %("#{word.gsub('"', '""')}") }
      quoted[-1] = "#{quoted[-1]}*"
      quoted.join(" #{op} ")
    end
  end
end
