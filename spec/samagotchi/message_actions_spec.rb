# frozen_string_literal: true

require "spec_helper"
require "yaml"
require "samagotchi/message_actions"

RSpec.describe Samagotchi::MessageActions do
  let(:aside) do
    { "name" => "aside", "on" => "answer", "label" => "Ask aside", "title" => "Ask a side question",
      "command" => "/btw about {turn}" }
  end

  def parse(*items) = described_class.parse_list(items)

  def refusal(*items)
    parse(*items)
    nil
  rescue described_class::Invalid => e
    e.message
  end

  it "reads the entry as YAML gives it: a bare on: is a key named true there" do
    parsed = described_class.parse_list(YAML.safe_load(<<~YAML))
      - name: aside
        on: answer
        label: Ask aside
        title: Ask a side question
        command: /btw about {turn}
    YAML
    expect(parsed.actions.map(&:to_h)).to eq([aside])
    expect(parsed.actions.first.command_name).to eq("/btw")
    expect(parsed.left_out).to eq([])
  end

  it "is empty when absent, and a title is optional" do
    expect(described_class.parse_list(nil)).to eq(described_class::EMPTY)
    expect(parse(aside.except("title")).actions.first.to_h).to eq(aside.except("title"))
  end

  it "leaves out an entry of a newer chi alone: an unknown place, whatever its value, or an unknown key" do
    prompt = aside.merge("name" => "p", "on" => "prompt", "label" => "a label longer than twenty characters")
    several = aside.merge("name" => "s", "on" => %w[answer prompt])
    styled = aside.merge("name" => "x", "style" => "icon")
    parsed = parse(prompt, aside, several, styled)

    expect(parsed.actions.map(&:name)).to eq(["aside"])
    expect(parsed.left_out.map(&:entry)).to eq([prompt, several, styled])
    expect(parsed.left_out.map(&:why)).to eq([
      %(this chi (#{Samagotchi::VERSION}) doesn't know on: prompt in the message_actions: entry "p", so it leaves that button out),
      %(this chi (#{Samagotchi::VERSION}) doesn't know on: ["answer", "prompt"] in the message_actions: entry "s", so it leaves that button out),
      %(this chi (#{Samagotchi::VERSION}) doesn't know style: in the message_actions: entry "x", so it leaves that button out)
    ])
  end

  it "refuses a wrong value of a known key" do
    expect(refusal("aside")).to include("each item must be a mapping")
    expect(refusal(aside.except("on"))).to eq('message_actions: "aside" needs on: answer')
    expect(refusal(aside.merge("name" => "Aside"))).to include("isn't a button's name")
    expect(refusal(aside.except("label"))).to eq("message_actions: aside needs a label")
    expect(refusal(aside.merge("label" => "x" * 21))).to include("aside: label must be one line of at most 20 characters")
    expect(refusal(aside.merge("title" => "a\nb"))).to include("aside: title must be one line of at most 200 characters")
    expect { described_class.parse_list({ "aside" => aside }) }.to raise_error(described_class::Invalid, /must be a list/)
  end

  it "takes one line that ends in {turn} as the command, with no other braces" do
    expect(refusal(aside.merge("command" => "/btw {turn}"))).to be_nil
    ["/btw about", "btw {turn}", "/btw {turn} about", "/btw {turn} {turn}", "/btw {text} {turn}", "/btw\nabout {turn}", "/btw about{turn}",
     "/btw about {turn}\n", nil, 3].each do |bad|
      expect(refusal(aside.merge("command" => bad))).to include("command must be one line"), bad.inspect
    end
  end

  it "takes at most 3, each name once, counting only what it draws" do
    named = ->(name) { aside.merge("name" => name) }
    expect(refusal(*%w[a b c d].map(&named))).to eq("message_actions: lists 4 buttons, at most 3")
    expect(refusal(named["a"], named["a"])).to eq("message_actions: a listed more than once")
    expect(refusal(*%w[a b c].map(&named), named["c"].merge("on" => "prompt"))).to be_nil
  end
end
