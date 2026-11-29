# frozen_string_literal: true

module Samagotchi
  # A hook's label as what it is attributed to. No requires, so it loads
  # alone (HookRoutes' own requires are too heavy for a page script).
  module HookLabel
    BUNDLE = /\(bundle (.+)\)\z/

    module_function

    # The bundle of a bundle hook's label ("<file> (bundle <name>)"), the
    # label of any other, as a String. HookRoutes#source uses it.
    # @param label [Object]
    # @return [String]
    def source(label)
      label.to_s[BUNDLE, 1] || label.to_s
    end
  end
end
