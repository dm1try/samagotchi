# frozen_string_literal: true

require "json"
require "spec_helper"
require "samagotchi/pages"

# The block types a page script can make (Pages::Builder's `ui` methods) each
# have a text form (Pages::TextForm::TYPES) and a sample as output.json stores
# it, which the web's own check draws too
# (spec/web/public/page_block_types.test.js): a new type can't be added to one
# side only.
RSpec.describe "A page's block types" do
  let(:samples) { JSON.parse(File.read(File.expand_path("fixtures/page_block_samples.json", __dir__))) }
  let(:text_form) { Samagotchi::Pages::TextForm }

  it "are the same list in ui, in the text forms and in the samples" do
    ui = Samagotchi::Pages::Builder.public_instance_methods(false).map(&:to_s) - %w[title data]
    expect(text_form::TYPES.keys).to match_array(ui)
    expect(samples.keys).to match_array(ui)
  end

  it "have samples as the builder stores them, each under its type" do
    samples.each { |type, sample| expect(sample["type"]).to eq(type) }
    expect(Samagotchi::InlineWidgets.check("walk", samples["walk"]["data"]).data).to eq(samples["walk"]["data"])
  end

  it "each print a summary, their lines and a node" do
    samples.each do |type, sample|
      { summary: text_form.summary(sample), lines: text_form.block_lines(sample),
        node: text_form.node(sample, 1) }.each do |form, lines|
        expect(lines).to be_an(Array).and(all(be_a(String))), "#{type} #{form}"
        expect(lines).not_to be_empty, "#{type} #{form}"
      end
    end
  end
end
