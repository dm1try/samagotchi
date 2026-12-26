# frozen_string_literal: true

# Required only by rake bundles:specs. Its at_exit hook runs in every rspec
# child, after all spec files have loaded.
at_exit do
  if $LOADED_FEATURES.any? { |feature| feature.end_with?("/spec/spec_helper.rb") }
    warn "rake bundles:specs must run without spec/spec_helper.rb"
    exit 1
  end
end
