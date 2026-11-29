# frozen_string_literal: true

module Samagotchi
  module SystemOne
    # No requires, so it loads alone (a page script can require just this).
    module ApprovalLabel
      module_function

      # What an approval answer chose, as the judgments log's value: the scope
      # it took (allow_once / allow_wide), or a denial when it took none of the
      # offered scopes. ApprovalLabel.of and GuardrailsCommand#label_for use it.
      # @param index [Integer, nil] the answer's first selected index
      # @param scopes [Array<String>] the scopes the ask offered
      # @return [String] "allow_once", "allow_wide" or "deny"
      def choice(index, scopes)
        return "deny" if index.nil? || index >= scopes.size

        scopes[index] == "once" ? "allow_once" : "allow_wide"
      end
    end
  end
end
