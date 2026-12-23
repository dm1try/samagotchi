# frozen_string_literal: true

module RuboCop
  module Cop
    module Samagotchi
      # A read of one hash by a key as a symbol, else as a string, says
      # nobody knows which one it has. A session's messages have symbol keys
      # (SessionMessages.restore, where they enter lib), a web body and a
      # config section strings: read the one there is. The unused half hides
      # a caller that skipped the conversion.
      #
      #   # bad
      #   (message[:role] || message["role"]).to_s
      #
      #   # good
      #   message[:role].to_s
      #   # both-keys: a nested hash, symbols when made and strings after a reload
      #   change[:add] || change["add"]
      #
      # Flagged: a symbol and a string literal of the same name read from the
      # same receiver in one `||` chain, in either order. Not flagged: the
      # helper forms (key?, `key.to_s`). A hash that really comes both ways
      # carries "# both-keys: who writes which" on its line or the line above.
      class BothKeyRead < Base
        MSG = "Reads %<receiver>s by :%<key>s and \"%<key>s\": read the key type it has (a session's messages: " \
              "symbols), or tag a hash that comes both ways \"# both-keys: who writes which\"."
        TAG = /#\s*both-keys:\s*\S/

        # @!method key_read(node)
        def_node_matcher :key_read, <<~PATTERN
          (send $!nil? :[] ${sym str})
        PATTERN

        def on_or(node)
          return if node.parent&.or_type?

          reads = chain(node).filter_map { |part| read_of(part) }
          reads.group_by { |read| read.first(2) }.each_value do |same|
            next if same.map { |read| read[2] }.uniq.size < 2
            next if tagged?(same.first.last) || tagged?(node)

            add_offense(same.first.last, message: format(MSG, receiver: same.first[0], key: same.first[1]))
          end
        end

        private

        # The operands of a `||` chain, parentheses taken off.
        def chain(node)
          node = node.children.first while node.begin_type? && node.children.one?
          node.or_type? ? node.children.flat_map { |child| chain(child) } : [node]
        end

        # [receiver's source, key, key's type, the read], nil for anything else.
        def read_of(node)
          key_read(node) { |receiver, key| [receiver.source, key.value.to_s, key.type, node] }
        end

        def tagged?(node)
          lines = [node.first_line, node.first_line - 1]
          processed_source.comments.any? { |comment| lines.include?(comment.loc.line) && comment.text.match?(TAG) }
        end
      end
    end
  end
end
