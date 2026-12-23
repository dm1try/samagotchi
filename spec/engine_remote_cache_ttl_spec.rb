# frozen_string_literal: true

require "samagotchi/engine"
require_relative "support/fake_provider_server"
require_relative "support/effective_model_configs"

# Engine#remote_cache_ttl, the peer mail's cold hold's TTL: the host's cache
# lives cache.ttl only when the session's chat requests carry breakpoints.
RSpec.describe "Engine#remote_cache_ttl" do
  include_context "effective model configs"

  def ttl_for(model) = Samagotchi::Engine.new(host_registry: registry, model_name: model).remote_cache_ttl

  it "is nil for a local model, a non-Claude model behind an openai host and a dialect that sends no breakpoints" do
    allow(Samagotchi::Log).to receive(:warn).and_call_original

    expect(%w[box:qwen-small oai:gpt-x ant:claude-x].map { |model| ttl_for(model) }).to eq([nil, nil, nil])
    expect(Samagotchi::Log).not_to have_received(:warn).with(:model, "remote_cache_ttl_unknown", any_args)
  end

  it "is nil for a local api: anthropic host and a non-Claude model on a remote one" do
    rewrite_config do |config|
      config["hosts"]["ant"].delete("dialect")
      config["hosts"]["local"] = { "url" => server.root_url, "api" => "anthropic", "models" => ["claude-x"] }
      config["hosts"]["ant"]["models"] = %w[claude-x glm-5]
    end
    expect([ttl_for("local:claude-x"), ttl_for("ant:glm-5"), ttl_for("ant:claude-x")]).to eq([nil, nil, 300])
  end

  it "is cache.ttl in seconds for a Messages host that sends breakpoints and a remote openai host's Claude model" do
    rewrite_config do |config|
      config["hosts"]["ant"].delete("dialect")
      config["hosts"]["oai"]["models"]["anthropic/claude-sonnet-4"] = {}
    end
    expect([ttl_for("ant:claude-x"), ttl_for("oai:anthropic/claude-sonnet-4")]).to eq([300, 300])
    with_env("SAMAGOTCHI_CACHE_TTL" => "1h") { expect(ttl_for("ant:claude-x")).to eq(3600) }
  end
end
