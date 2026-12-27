# frozen_string_literal: true

require "spec_helper"
require_relative "../../support/api_surface"

# The plugin API is a checked-in list (spec/fixtures/plugin_api_surface.txt),
# so a change to it is a line in the diff. After a change on purpose
# (docs/testing.md, The plugin API list):
#   UPDATE_PROMPTS=1 bundle exec rspec spec/samagotchi/plugin/api_surface_spec.rb
RSpec.describe ApiSurface do
  it "is what spec/fixtures/plugin_api_surface.txt says" do
    File.write(described_class::FILE, described_class.text) if ENV["UPDATE_PROMPTS"] == "1"
    now = described_class.lines
    saved = described_class.saved
    changed = (saved - now).map { |line| "- #{line}" } + (now - saved).map { |line| "+ #{line}" }

    expect(changed).to be_empty, "the plugin API changed:\n#{changed.join("\n")}\n" \
                                 "On purpose? Then run: #{described_class::COMMAND}"
    expect(File.read(described_class::FILE)).to eq(described_class.text), "run: #{described_class::COMMAND}"
  end

  it "lists what a block is handed: the service, the verdict's votes and a message's keys" do
    service = described_class.lines.filter_map { |line| line[/\Achi\.service\.(\S+)\z/, 1] }
    vote = "event.before_tool_call.guardrail"

    expect(service).to eq(%w[on_stop process= running? state stop value])
    expect(described_class.lines.grep(/\A#{vote}\./)).to eq(
      ["#{vote}.allow?", "#{vote}.ask!", "#{vote}.ask!(arg 1) required", "#{vote}.ask!(rule:)", "#{vote}.ask!(scopes:)", "#{vote}.ask!(source:)",
       "#{vote}.ask?", "#{vote}.deny!", "#{vote}.deny!(advice:)", "#{vote}.deny!(arg 1) required", "#{vote}.deny!(rule:)", "#{vote}.deny!(source:)",
       "#{vote}.deny?"]
    )
    expect(described_class.lines.grep(/\Amessage\./)).to eq(["message.content", "message.kind sometimes", "message.role"])
  end

  it "has every event key in docs/hooks.md, in the event's row" do
    rows = File.readlines(File.expand_path("../../../docs/hooks.md", __dir__)).grep(/\A\| `:\w+` \|/)
    payloads = Samagotchi::Hooks::Payloads
    missing = payloads::BUILDERS.to_h do |event|
      row = rows.find { |line| line.start_with?("| `:#{event}` |") }.to_s
      [event, payloads.keys(event).reject { |key| row.match?(/\b#{key}:/) }]
    end

    expect(missing.reject { |_, keys| keys.empty? }).to eq({})
  end
end
