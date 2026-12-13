# frozen_string_literal: true

require "spec_helper"
require "samagotchi/plugin/api"
require "samagotchi/plugin/reload_ask"
require "samagotchi/reload_command"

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
    expect { api.no_reload(nil) }.to raise_error(ArgumentError, /needs a String/)
    expect { api.no_reload("") }.to raise_error(ArgumentError)
    expect { api.no_reload("two\nlines") }.to raise_error(ArgumentError)
    expect { api.no_reload("two\rlines") }.to raise_error(ArgumentError)
    expect { api.no_reload("x" * 301) }.to raise_error(ArgumentError)
    expect(plugin.counts.values.sum).to eq(0)
    expect(plugin.names).to eq({})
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

  it "validates and stages on_reload once without changing registration facts" do
    plugin = api
    expect(plugin.on_reload { nil }).to be_nil
    expect { plugin.on_reload { nil } }.to raise_error(ArgumentError, /registered twice/)
    expect(plugin.counts.values.sum).to eq(0)
    expect(plugin.names).to eq({})
  end

  it "returns plugin refusals and errors, catches exit, but re-raises signals" do
    change = Samagotchi::Plugin::ReloadChange.new(to: "new", form: :installed, by: :user)
    expect(Samagotchi::Plugin::ReloadAsk.call(->(*) {}, change)).to be_nil
    expect(Samagotchi::Plugin::ReloadAsk.call(->(*) { raise Samagotchi::Plugin::ReloadRefused, "busy" }, change))
      .to have_attributes(kind: :check_refused, detail: "busy")
    expect(Samagotchi::Plugin::ReloadAsk.call(->(*) { raise NotImplementedError, "broken" }, change))
      .to have_attributes(kind: :check_error, detail: "NotImplementedError: broken")
    expect(Samagotchi::Plugin::ReloadAsk.call(->(*) { exit(7) }, change))
      .to have_attributes(kind: :check_error, detail: "SystemExit: exit")
    expect { Samagotchi::Plugin::ReloadAsk.call(->(*) { raise SignalException, "TERM" }, change) }
      .to raise_error(SignalException)
  end

  it "gives each reload-check outcome its own answer and names the new version's source" do
    engine = Struct.new(:session, :plugin_runtime).new(nil, nil)
    command = Samagotchi::ReloadCommand.new(engine: engine)
    line = Samagotchi::ReloadCommand::Line.parse("probe")
    answer = lambda do |kind, detail|
      outcome = Samagotchi::Plugin::Reload::Outcome.new(kind: kind, bundle: "probe", detail: detail, reload_check: true)
      command.send(:answer, outcome, line, nil, again: false).first
    end

    expect(answer.call(:check_refused, "busy")).to eq("probe refused the reload: busy. Nothing changed.")
    expect(answer.call(:check_timeout, 2)).to eq("probe didn't answer its reload check in 2 s. Nothing changed.")
    expect(answer.call(:check_error, "NoMethodError: x"))
      .to eq("probe's reload check failed: NoMethodError: x. Nothing changed.")

    hash = "ab" * 32
    %i[from back to installed].each do |form|
      outcome = Samagotchi::Plugin::Reload::Outcome.new(
        kind: :declined, bundle: "probe", code_hash: hash, detail: { new: true, why: "no hot reload" },
        origin: Samagotchi::Plugin::Origin.new(kind: :folder, path: "/tmp/probe")
      )
      form_line = Samagotchi::ReloadCommand::Line.parse(
        { from: "probe --from /tmp/probe", back: "probe --back", to: "probe --to ab", installed: "probe" }.fetch(form)
      )
      text = command.send(:answer, outcome, form_line, nil, again: false).first
      expect(text).to include("no hot reload", hash[0, 8])
      expect(text).not_to include("version on disk") unless form == :installed
    end
  end

  it "times out at two seconds, logs and leaves a late check alive until it finishes" do
    change = Samagotchi::Plugin::ReloadChange.new(to: "new", form: :installed, by: :user)
    entered = Queue.new
    thread = nil

    allow(Samagotchi::Log).to receive(:warn).and_call_original
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    outcome = Samagotchi::Plugin::ReloadAsk.call(->(*) { entered << true; sleep 5 }, change) # sleep-ok: outlast the fixed timeout
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    expect(entered.pop).to be true

    thread = Samagotchi::BackgroundThread.list(name: "plugin-reload-check").fetch(0)
    expect(outcome).to have_attributes(kind: :check_timeout, detail: 2)
    expect(elapsed).to be < time_bound(4, below: 5)
    expect(thread).to be_alive
    expect(Samagotchi::Log).to have_received(:warn).with(
      :plugins, "plugin_reload_check_late", hash_including(thread: "plugin-reload-check", timeout_s: 2)
    )
    join!(thread, "late plugin reload check", timeout: 5)
  ensure
    thread ||= Samagotchi::BackgroundThread.list(name: "plugin-reload-check").first
    join!(thread, "late plugin reload check", timeout: 5) if thread&.alive?
  end
end
