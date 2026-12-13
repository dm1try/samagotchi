# frozen_string_literal: true

require "spec_helper"
require "samagotchi/plugin/api"
require "samagotchi/plugin/reload_ask"

RSpec.describe "plugin reload signal" do
  Registries = Struct.new(:marker)

  def api
    Samagotchi::Plugin::Api.new(bundle: "probe", label: "plugin.rb (bundle probe)", registries: instance_double(Registries))
  end

  it "validates and stages no_reload once without changing registration facts" do
    plugin = api
    expect(plugin.counts.values.sum).to eq(0)
    expect(plugin.names).to eq({})
    expect(plugin.no_reload("a live connection")).to be_nil
    expect(plugin.no_reload_why).to eq("a live connection")
    expect { plugin.no_reload("again") }.to raise_error(ArgumentError, /registered twice/)
    expect { api.no_reload("") }.to raise_error(ArgumentError)
    expect { api.no_reload("two\nlines") }.to raise_error(ArgumentError)
    expect { api.no_reload("x" * 301) }.to raise_error(ArgumentError)
  end

  it "stages one reload check and binds the plugin context" do
    context = Object.new
    plugin = Samagotchi::Plugin::Api.new(bundle: "probe", label: "plugin.rb", registries: instance_double(Registries),
                                         context: context)
    seen = []
    plugin.on_reload { |change, ctx| seen << [change, ctx] }
    change = Samagotchi::Plugin::ReloadChange.new(to: "new", form: :installed, by: :user)

    plugin.on_reload_check.call(change)

    expect(seen).to eq([[change, context]])
    expect { plugin.on_reload { nil } }.to raise_error(ArgumentError, /registered twice/)
  end

  it "returns plugin refusals and errors, but re-raises signals" do
    change = Samagotchi::Plugin::ReloadChange.new(to: "new", form: :installed, by: :user)
    expect(Samagotchi::Plugin::ReloadAsk.call(->(*) { raise Samagotchi::Plugin::ReloadRefused, "busy" }, change))
      .to have_attributes(kind: :refused, detail: "busy")
    expect(Samagotchi::Plugin::ReloadAsk.call(->(*) { raise NotImplementedError, "broken" }, change))
      .to have_attributes(kind: :error, detail: "NotImplementedError: broken")
    expect(Samagotchi::Plugin::ReloadAsk.call(->(*) { sleep 0.1 }, change, limit: 0.01)) # sleep-ok: timeout behavior
      .to have_attributes(kind: :timeout)
  end
end
