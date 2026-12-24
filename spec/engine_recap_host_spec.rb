# frozen_string_literal: true

require "tmpdir"
require "samagotchi/engine"

# recap.host_ref points the recap at a configured host: its OpenAI base
# (the url as written, else root/v1) and its API key variable.
RSpec.describe "Engine recap on a configured host", :recap do
  let(:registry) do
    Samagotchi::HostRegistry.new(hosts_config: {
      "box" => { name: "box", host: "box.test", port: 8081 },
      "fw" => { name: "fw", host: "api.example.test", port: 443, scheme: "https", api: :openai,
                url: "https://api.example.test/inference/v1", api_key_env: "FW_KEY" }
    })
  end

  def recap_for(host)
    Samagotchi::Engine.new(host_registry: registry, model_name: "box:m",
                           recap: { host_ref: host, model: "#{host}:small" }).recap.target
  end

  it "uses a remote host's url and key variable" do
    expect(recap_for("fw")).to have_attributes(base_url: "https://api.example.test/inference/v1", api_key_env: "FW_KEY", model: "small")
  end

  it "says in the session state whether recap is on, and when it would run (for an attached /recap)" do
    engine = Samagotchi::Engine.new(host_registry: registry, model_name: "box:m",
                                    recap: { host_ref: "box", model: "box:small" })
    off = Samagotchi::Engine.new(host_registry: registry, model_name: "box:m", recap: false)

    expect(engine.session_state_snapshot).to include(recap_enabled: true, recap_min_user_turns: engine.recap.min_user_turns,
                                                     recap_inactivity_seconds: engine.recap.inactivity.to_i)
    expect(off.session_state_snapshot).to include(recap_enabled: false, recap_min_user_turns: nil)
  end

  it "uses an explicit recap host and model for every attempt" do
    engine = Samagotchi::Engine.new(host_registry: registry, model_name: "box:m",
                                    recap: { host_ref: "fw", model: "fw:small" })
    expect(engine.recap.target.to_h).to eq(base_url: "https://api.example.test/inference/v1", api_key_env: "FW_KEY",
                                           model: "small", label: "fw:small", api: :openai, auth: nil, dialect: nil, price: nil, control_tokens: :keep)
  end

  # The idle jobs read the Engine's own TurnState (Engine#build_recap,
  # #build_reminders): a turn it begins holds both, and a recap job built
  # again (Engine#rebuild_recap!) reads the same one.
  describe "the idle jobs' turn state" do
    let(:engine) do
      Samagotchi::Engine.new(host_registry: registry, model_name: "box:m",
                             recap: { host_ref: "box", model: "box:small", inactivity: 0.0 })
    end

    after { engine.turn_state.finish! }

    def begin_turn = engine.turn_state.begin!(controller: Samagotchi::CancellationController.new, sink: nil)

    it "holds the recap while the Engine's turn runs, built again too" do
      expect(engine.recap.should_fire?).to be true
      begin_turn
      expect(engine.recap.should_fire?).to be false
      expect(engine.send(:build_recap).should_fire?).to be false
    end

    it "holds the reminders while the Engine's turn runs" do
      reminders = engine.send(:build_reminders)
      engine.turn_state.record_activity(engine.turn_state.last_activity_at - reminders.inactivity - 1)
      expect(reminders.should_check?).to be true
      begin_turn
      expect(reminders.should_check?).to be false
    end
  end

  describe "with no recap config" do
    it "recaps with the session's own model on its host" do
      engine = Samagotchi::Engine.new(host_registry: registry, model_name: "fw:big")
      expect(engine.recap).not_to be_nil
      expect(engine.recap.target.to_h).to eq(base_url: "https://api.example.test/inference/v1", api_key_env: "FW_KEY",
                                             model: "big", label: "fw:big", api: :openai, auth: nil, dialect: nil, price: nil, control_tokens: :keep)
    end

    it "follows a /model switch at the next attempt" do
      engine = Samagotchi::Engine.new(host_registry: registry, model_name: "fw:big")
      engine.switch_model!("box:m")
      expect(engine.recap.target).to have_attributes(base_url: "http://box.test:8081/v1", api_key_env: nil, model: "m")
    end

    it "honours a scalar `recap: false` in the config file (the worker passes no recap:)" do
      Dir.mktmpdir("samagotchi-config") do |dir|
        FileUtils.mkdir_p(File.join(dir, "samagotchi"))
        File.write(File.join(dir, "samagotchi", "config.yml"), "default:\n  model: spec-model\nrecap: false\n")
        old = ENV["XDG_CONFIG_HOME"]
        ENV["XDG_CONFIG_HOME"] = dir
        engine = Samagotchi::Engine.new(host_registry: registry, model_name: "box:m")
        expect(engine.recap).to be_nil
      ensure
        ENV["XDG_CONFIG_HOME"] = old
      end
    end

    it "takes recap.inactivity from the config without a host or model" do
      old = ENV["SAMAGOTCHI_RECAP_INACTIVITY"]
      ENV["SAMAGOTCHI_RECAP_INACTIVITY"] = "7"
      engine = Samagotchi::Engine.new(host_registry: registry, model_name: "box:m")
      expect(engine.recap.inactivity).to eq(7.0)
    ensure
      old.nil? ? ENV.delete("SAMAGOTCHI_RECAP_INACTIVITY") : ENV["SAMAGOTCHI_RECAP_INACTIVITY"] = old
    end

    it "takes recap.sentences from the environment without a host or model" do
      old = ENV["SAMAGOTCHI_RECAP_SENTENCES"]
      ENV["SAMAGOTCHI_RECAP_SENTENCES"] = "5-7"
      engine = Samagotchi::Engine.new(host_registry: registry, model_name: "box:m")
      expect(engine.recap.sentences).to eq([5, 7])
    ensure
      old.nil? ? ENV.delete("SAMAGOTCHI_RECAP_SENTENCES") : ENV["SAMAGOTCHI_RECAP_SENTENCES"] = old
    end

    it "takes recap.sentences from the TUI's recap hash, a YAML integer too" do
      engine = Samagotchi::Engine.new(host_registry: registry, model_name: "box:m",
                                      recap: { host_ref: "box", model: "box:small", sentences: 3 })
      expect(engine.recap.sentences).to eq([3, 3])
    end

    it "warns about an invalid recap.sentences and keeps the recap on with 2-4" do
      engine = nil
      expect do
        engine = Samagotchi::Engine.new(host_registry: registry, model_name: "box:m",
                                        recap: { host_ref: "box", model: "box:small", sentences: "12" })
      end.to output(/invalid value for recap.sentences: "12" — using 2-4/).to_stderr
      expect(engine.recap.sentences).to eq([2, 4])
    end

    it "still warns and stays off for an incomplete explicit config" do
      expect do
        engine = Samagotchi::Engine.new(host_registry: registry, model_name: "box:m", recap: { host_ref: "box" })
        expect(engine.recap).to be_nil
      end.to output(%r{base_url/model are missing}).to_stderr
    end
  end

  describe "with a bare recap model id (no host)" do
    it "sends it to the host a bare --model goes to (the default host)" do
      engine = nil
      expect do
        engine = Samagotchi::Engine.new(host_registry: registry, model_name: "fw:big", recap: { model: "small" })
      end.not_to output.to_stderr
      expect(engine.recap.target.to_h).to eq(base_url: "http://box.test:8081/v1", api_key_env: nil, model: "small", label: "small",
                                             api: :openai, auth: nil, dialect: nil, price: nil, control_tokens: :ask)
    end

    it "takes recap.model from the environment the same way" do
      old = ENV["SAMAGOTCHI_RECAP_MODEL"]
      ENV["SAMAGOTCHI_RECAP_MODEL"] = "small"
      engine = Samagotchi::Engine.new(host_registry: registry, model_name: "fw:big")
      expect(engine.recap.target).to have_attributes(base_url: "http://box.test:8081/v1", model: "small")
    ensure
      old.nil? ? ENV.delete("SAMAGOTCHI_RECAP_MODEL") : ENV["SAMAGOTCHI_RECAP_MODEL"] = old
    end
  end

  it "uses a local host's /v1" do
    expect(recap_for("box")).to have_attributes(base_url: "http://box.test:8081/v1", api_key_env: nil)
  end
end
