# frozen_string_literal: true

module Samagotchi
  # Text a person or the agent reads as its bytes are: a plugin's label in
  # `chi self plugins NAME`, a folder's path on plugin_reload's card. What
  # can't be seen or would break the line is escaped.
  module ShownText
    # Unicode format characters (direction overrides, zero-width ones),
    # line and paragraph separators, and any space but a plain one (a
    # no-break space looks like one). /reload refuses a path with one
    # (ReloadCommand::Line::UNSEEN).
    UNSEEN = /[\p{Cf}\p{Zl}\p{Zp}[\p{Zs}&&[^ ]]]/

    module_function

    # +text+ on one line as its bytes are: a control character as Ruby
    # writes it ("\n", "\e"), an UNSEEN one as \uXXXX.
    # @return [String]
    def escape(text)
      text.to_s.gsub(/[[:cntrl:]]|#{UNSEEN}/o) do |char|
        char.match?(UNSEEN) ? format("\\u%04X", char.ord) : char.inspect[1..-2]
      end
    end
  end
end
