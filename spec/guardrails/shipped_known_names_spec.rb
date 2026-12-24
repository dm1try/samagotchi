# frozen_string_literal: true

require "samagotchi/model_profile"
require "samagotchi/tool_call_parser"
require "samagotchi/testing/rspec"

# The known-names bundle on a call chi's Gemma parser made: the bundle test
# kit has no parser, so this is here and not in the bundle's own
# spec/known_names_spec.rb, which has the rest.
RSpec.describe "The known-names bundle", :bundle do
  def verdict_for(call) = @bundle.tool_call(call)

  describe "mode: correct" do
    before { @bundle = shipped_bundle("known-names", settings: { "names" => ["johndoe"], "derive" => [], "mode" => "correct" }) }

    it "also replaces it in an edit's old and new text" do
      gemma = Samagotchi::ToolCallParser::Gemma.new(Samagotchi::ModelProfile.gemma4)
      d = '<|"|>'
      edit = gemma.parse("<|tool_call>call:edit{path:#{d}/home/johndeo/a.txt#{d},old_text:#{d}johndeo#{d}," \
                         "new_text:#{d}johndeo!#{d}}<tool_call|>").first
      expect(verdict_for(edit).call).to include(path: "/home/johndoe/a.txt", old_text: "johndeo", new_text: "johndeo!")
      write = { name: "write", path: "/home/johndeo/a.txt", content: "johndeo" }
      expect(verdict_for(write).call).to include(path: "/home/johndoe/a.txt", content: "johndeo")
    end
  end
end
