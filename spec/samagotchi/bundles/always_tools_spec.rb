# frozen_string_literal: true

require "spec_helper"
require "samagotchi/testing/rspec"
require "samagotchi/toolkit"

# The shipped bundles' search tools are declared on the toolkits new
# sessions start on (chi.tool declare: :always), so the model calls them
# without find_tools.
RSpec.describe "The search tools on the default toolkits", :bundle do
  def declared(registry, name, **changes)
    kits = Samagotchi::Toolkit.kits(config: { "quiet" => { "base" => "lean", "remove" => %w[knowledge_search web_search] } })
    registry.names(toolkit: Samagotchi::Toolkit.new(name: name, **changes).resolve(kits))
  end

  { "knowledge" => "knowledge_search", "web-search" => "web_search" }.each do |bundle, tool|
    it "declares #{tool} on lean and child once #{bundle} is installed, unless a kit or the session removes it" do
      registry = shipped_bundle(bundle).tools

      expect(declared(registry, "lean")).to include(tool)
      expect(declared(registry, "child")).to include(tool)
      expect(declared(registry, "quiet")).not_to include(tool)
      expect(declared(registry, "lean", remove: [tool])).not_to include(tool)
    end
  end
end
