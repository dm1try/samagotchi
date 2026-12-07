# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/testing"
require "samagotchi/testing/audience"
require "samagotchi/participant_audience"

# The pure audience harness (Testing::Audience, Bundle#audience): what a
# role sees through a bundle's audience, core's input filter and stages
# around its projector, and the probes every projector must pass.
RSpec.describe Samagotchi::Testing::Audience do
  # A participant audience whose projector is given: as a bundle would
  # declare it (chi.audience), the fold the participant's.
  def declared(projector)
    Samagotchi::ParticipantAudience.declaration.with(bundle: "mine", projector: ->(_viewer) { projector })
  end

  it "passes every probe with the participant audience (core's registration, through the seam)" do
    expect(described_class.new(Samagotchi::ParticipantAudience.declaration).probe).to eq([])
  end

  it "shows the viewer their own turn and the reply, the key block withheld" do
    audience = described_class.new(Samagotchi::ParticipantAudience.declaration)
    probe = Samagotchi::Testing::AudienceProbes.key_block_chunks(audience.author)
    seen = audience.sees(events: probe.events)

    expect(seen.events.first).to include(type: :turn_started, mine: true, prompt: "show me")
    expect(seen.events.select { |event| event[:type] == :generation_chunk }.map { |event| event[:text] })
      .to eq(["Here:\n[redacted]\n", "after-key\n"])
    expect(seen.include?("KEYBODYTWO")).to be(false)
  end

  # Reply text outside the contract's fields (AudienceContract::REPLY_TEXT)
  # gets only the gate's Redact: the probes catch it.
  it "finds a projector that copies the reply's text out of the guarded fields" do
    rogue = Class.new(Samagotchi::ParticipantProjector) do
      def event(event) = super.map { |out| out[:text] ? out.merge(note: out[:text]) : out }

      def turn_items(items) = super.map { |item| item[:content] ? item.merge(summary: item[:content]) : item }
    end
    findings = described_class.new(declared(rogue.new)).probe

    expect(findings.map(&:probe)).to include("a private key block streamed over two chunks",
                                             "a private key block across a finished turn's two replies")
    expect(findings.flat_map(&:leaked)).to include("KEYBODYTWO", "KEYITEMTWO")
  end

  it "finds a projector that shows nothing: every probe has text it must show" do
    silent = Class.new(Samagotchi::ParticipantProjector) do
      def event(_event) = []

      def turn_items(_items) = []
    end
    findings = described_class.new(declared(silent.new)).probe

    expect(findings.size).to eq(Samagotchi::Testing::AudienceProbes.all(author: "a", owner_secret: "s").size)
    expect(findings.flat_map(&:leaked)).to eq([])
  end

  it "strips owner-only fields a projector adds (core's never-list), and the gate drops a type outside its outputs" do
    leaky = Class.new(Samagotchi::ParticipantProjector) do
      def event(event) = super.map { |out| out.merge(cost_usd: 1.25, model: "OWNER-MODEL") } + [{ type: :command_ran, line: "/x" }]
    end
    audience = described_class.new(declared(leaky.new))
    seen = audience.sees(events: Samagotchi::Testing::AudienceProbes.tool_rows(audience.author).events)

    expect(seen.include?("OWNER-MODEL")).to be(false)
    expect(seen.events).not_to include(a_hash_including(:cost_usd))
    expect(seen.events.map { |event| event[:type] }).not_to include(:command_ran, "command_ran")
  end

  describe "Bundle#audience" do
    let(:dir) do
      Dir.mktmpdir("audience-bundle").tap do |root|
        File.write(File.join(root, "manifest.yml"), <<~YAML)
          name: participants
          version: 1.0.0
          description: "draws the participant audience"
          files: {}
          plugin:
            file: plugin.rb
          requires_chi: ">= 0.1.0"
        YAML
        File.write(File.join(root, "plugin.rb"), <<~RUBY)
          class Plugin
            def initialize(_settings); end

            def register(chi)
              Samagotchi::ParticipantAudience.register(chi)
            end
          end
        RUBY
      end
    end

    after { FileUtils.rm_rf(dir) }

    it "is what the role sees through the audience the bundle declared" do
      bundle = Samagotchi::Testing::Bundle.load(dir)
      audience = bundle.audience(:participant)

      expect(audience.registration.role).to eq(:participant)
      expect(audience.probe).to eq([])
      expect { bundle.audience(:owner) }.to raise_error(ArgumentError, "no role owner reads an audience")
    ensure
      bundle&.shutdown
    end

    # The link P5.3 rests on: an installed bundle's chi.audience reaches a
    # real Engine's declarations (Worker#audiences reads them), as installed.
    it "lands in an Engine's audience_declarations when installed" do
      Samagotchi::Testing::Sandbox.with do
        expect(Samagotchi::Testing::Install.run(dir).registered.audiences).to eq(["participant"])

        require "samagotchi/engine"
        engine = with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { Samagotchi::Engine.new(client: instance_double(Samagotchi::Client)) }
        expect(engine.audience_declarations.fetch("participant")).to have_attributes(bundle: "participants", role: :participant)
        engine.shutdown
      end
    end
  end
end
