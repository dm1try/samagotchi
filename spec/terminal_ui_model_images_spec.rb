# frozen_string_literal: true

require "tmpdir"
require "samagotchi/terminal_ui"

RSpec.describe Samagotchi::TerminalUI, "one-shot --model image notices" do
  let(:registry) do
    Samagotchi::HostRegistry.new(hosts_config: {
      "openrouter" => { host: "openrouter.test", port: 443, api: :openai, remote: true }
    })
  end
  let(:models_url) { "http://openrouter.test:443/v1/models" }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "openrouter:current", working_directory: Dir.pwd)
  end
  let(:line) do
    "openrouter:text-only can't see images (models: text-only sets vision: false): " \
      "the 1 image in this conversation will be sent as text lines saying 'not sent'."
  end

  around do |example|
    Dir.mktmpdir("one-shot-images") do |dir|
      with_env("XDG_STATE_HOME" => dir, "SAMAGOTCHI_DEFAULT_MODEL" => "openrouter:current") { example.run }
    end
  end

  before do
    allow_any_instance_of(Samagotchi::Client).to receive(:server_props).and_return(nil)
    allow(Samagotchi::ModelSettings).to receive(:all).and_return(
      "text-only" => Samagotchi::ModelSettings.new(vision: false),
      "current" => Samagotchi::ModelSettings.new(vision: true),
      "old-alias" => Samagotchi::ModelSettings.new(vision: true)
    )
    stub_request(:get, models_url).to_return(status: 500, body: "down")
  end

  def run_resumed
    session.save
    ui = described_class.new(host_registry: registry, session_id: session.id,
                             model_name: "openrouter:text-only", prompt: "next")
    allow(ui).to receive(:run_one_shot_turn)
    ui.run
  end

  it "posts the image notice to stderr when the saved model could see images" do
    session.model_typed = "old-alias"
    session.messages = [{ role: "user", content: "look", images: [{ name: "one.png" }] }]

    expect { run_resumed }.to output(include(line)).to_stderr
    expect(a_request(:get, models_url)).not_to have_been_made
  end

  it "does not post an image line or read a model list without images" do
    session.messages = [{ role: "user", content: "text" }]

    expect { run_resumed }.not_to output(/can't see images/).to_stderr
    expect(a_request(:get, models_url)).not_to have_been_made
  end

  it "uses the saved typed alias to suppress a no-to-no warning" do
    session.model_typed = "old-alias"
    session.messages = [{ role: "user", content: "look", images: [{ name: "one.png" }] }]
    allow(Samagotchi::ModelSettings).to receive(:all).and_return(
      "text-only" => Samagotchi::ModelSettings.new(vision: false),
      "current" => Samagotchi::ModelSettings.new(vision: true),
      "old-alias" => Samagotchi::ModelSettings.new(vision: false)
    )

    expect { run_resumed }.not_to output(/can't see images/).to_stderr
    expect(a_request(:get, models_url)).not_to have_been_made
  end

  it "still warns when the saved model's host no longer exists" do
    session.model_name = "removed:current"
    session.messages = [{ role: "user", content: "look", images: [{ name: "one.png" }] }]

    expect { run_resumed }.to output(include(line)).to_stderr
  end
end
