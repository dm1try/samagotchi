# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "support/fake_provider_server"
require "samagotchi/send_command/vision"
require "samagotchi/session_continue"

# Whether a session's model takes images and the words a turn with images is
# refused with: chi send's check and chi web's image routes (chi send's
# --image examples: spec/send_command_spec.rb).
RSpec.describe Samagotchi::SendCommand::Vision do
  describe ".answer" do
    let(:provider) { FakeProviderServer.start }
    let(:config_home) { Dir.mktmpdir("send-vision") }

    around do |example|
      FakeProviderServer.without_webmock do
        saved = ENV["XDG_CONFIG_HOME"]
        saved_model = ENV.delete("SAMAGOTCHI_DEFAULT_MODEL")
        FileUtils.mkdir_p(File.join(config_home, "samagotchi"))
        File.write(File.join(config_home, "samagotchi", "config.yml"), <<~YAML)
          default: {model: "box:txt"}
          hosts:
            box: {url: "#{provider.base_url}", api: openai}
            down: {url: "http://127.0.0.1:9/v1"}
          model_aliases: {pic: "box:vis", blind: "box:vis"}
          models:
            blind: {vision: false}
        YAML
        ENV["XDG_CONFIG_HOME"] = config_home
        Samagotchi::Config.reload!(cli_overrides: {})
        example.run
      ensure
        ENV["XDG_CONFIG_HOME"] = saved
        ENV["SAMAGOTCHI_DEFAULT_MODEL"] = saved_model
        Samagotchi::Config.reload!(cli_overrides: {})
        provider.stop
        FileUtils.rm_rf(config_home)
      end
    end

    it "asks as the worker does: the host's model list, per-model vision: under an alias, unknown for a host it can't ask" do
      provider.default("/v1/models", json: { data: [{ id: "txt", architecture: { input_modalities: %w[text] } },
                                                    { id: "vis", architecture: { input_modalities: %w[text image] } }] })
      provider.default("/props", status: 404, json: { error: { message: "no" } })

      answers = ["box:txt", "", "pic", "blind", "box:other", "down:gemma"].to_h do |model|
        answer = described_class.answer(model)
        [model, [answer.value, answer.reason]]
      end

      expect(answers).to eq("box:txt" => [false, "host box lists txt as text-only"],
                            "" => [false, "host box lists txt as text-only"],
                            "pic" => [true, nil],
                            "blind" => [false, "models: blind sets vision: false"],
                            "box:other" => [nil, nil],
                            "down:gemma" => [nil, nil])
    end
  end

  describe ".refusal" do
    let(:no) { Samagotchi::VisionSupport::Answer.new(value: false, reason: "host box lists txt as text-only") }

    it "says nothing for a yes or an unknown" do
      expect(described_class.refusal("txt", Samagotchi::VisionSupport::Answer.new(value: true, reason: nil))).to be_nil
      expect(described_class.refusal("txt", described_class::UNKNOWN)).to be_nil
    end

    it "names the model, the reason and what to do for a no" do
      expect(described_class.refusal(" txt ", no))
        .to eq("txt can't take images (host box lists txt as text-only); send text only or switch the model (/model)")
    end

    it "names the configured default for a blank model, else 'the model'" do
      allow(Samagotchi::Config).to receive(:get).with("default.model").and_return("box:txt")
      expect(described_class.refusal("", no)).to start_with("box:txt can't take images")

      allow(Samagotchi::Config).to receive(:get).with("default.model").and_return(nil)
      expect(described_class.refusal(nil, no)).to start_with("the model can't take images")
    end
  end

  describe ".refusal_for" do
    it "asks .answer with the typed name and words its no" do
      no = Samagotchi::VisionSupport::Answer.new(value: false, reason: "models: blind sets vision: false")
      allow(described_class).to receive(:answer).with("box:vis", typed: "blind").and_return(no)

      expect(described_class.refusal_for("box:vis", typed: "blind")).to start_with("box:vis can't take images (models: blind")
    end
  end

  describe "a continuation's image model" do
    let(:previous) { Struct.new(:model_name, :model_typed).new("box:vis", "pic") }

    def choice(model, warning = nil) = Samagotchi::SessionContinue::ModelChoice.new(model: model, warning: warning)

    it "is the given model, untyped" do
      allow(Samagotchi::SessionContinue).to receive(:model_for).with(previous, "box:txt", effects: false).and_return(choice("box:txt"))
      expect(Samagotchi::SessionContinue.image_model(previous, "box:txt")).to eq(["box:txt", nil])
    end

    it "is the previous link's, as typed, when none is given" do
      allow(Samagotchi::SessionContinue).to receive(:model_for).with(previous, nil, effects: false).and_return(choice("pic"))
      expect(Samagotchi::SessionContinue.image_model(previous, nil)).to eq(%w[box:vis pic])
    end

    it "is the default it falls back to when the previous link's can't run" do
      allow(Samagotchi::SessionContinue).to receive(:model_for).and_return(choice("box:txt", "pic can't run"))
      expect(Samagotchi::SessionContinue.image_model(previous, " ")).to eq(["box:txt", nil])
    end
  end
end
