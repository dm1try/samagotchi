# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/turn_context"
require "samagotchi/engine"
require_relative "../support/engine_turn_context"

# A config.yml that stops parsing while a session runs: the session keeps the
# last good settings and rules, and says so once per broken version.
RSpec.describe "Guardrails with a config.yml that doesn't parse" do
  around do |example|
    Dir.mktmpdir("broken-config-") do |dir|
      @path = File.join(dir, "samagotchi", "config.yml")
      with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { with_config_home(dir) { example.run } }
    ensure
      File.chmod(0o600, @path) if File.exist?(@path)
      Samagotchi::ConfigFile.clear_yaml_cache!(@path)
    end
  end

  let(:good) do
    <<~YAML
      guardrails:
        mode: strict
        disable: [no-sudo]
        rules:
          - {id: no-touch, tool: shell, command: '\\btouch\\b', verdict: deny, reason: no touch}
          - {id: no-sudo, tool: shell, command: '\\bsudo\\b', verdict: deny, reason: no sudo}
    YAML
  end
  let(:other) { good.sub("no-touch", "no-mkdir").sub("touch", "mkdir") }
  let(:events) { [] }
  let(:kept_line) do
    "config.yml doesn't parse near line 7 (did not find expected node content). This session keeps the last good settings " \
      "and guardrail rules. Fix the file in an editor; chi reads it again by itself"
  end

  # Each version a second later than the last, so a same-sized one counts.
  def write(text)
    File.write(@path, text)
    @at = (@at || Time.now) + 1
    File.utime(@at, @at, @path)
  end

  def start
    Samagotchi::Engine.new(client: instance_double(Samagotchi::Client)).tap do |engine|
      engine.subscribe(observer: ->(event) { events << event })
    end
  end

  def verdict(engine, command)
    gate = engine.instance_variable_get(:@tool_host).guardrail_gate
    v = gate.evaluate({ name: "execute", content: command }, context: engine_turn_context(engine), iteration: 1, params: "")
    [v.decision, v.rule]
  end

  def warnings = events.select { |event| event[:type] == :guardrail_warning }.map { |event| event[:message] }

  describe "that a running session read before" do
    it "keeps the rules, the mode and disable:, says so once, and takes the fixed file at once" do
      write(good)
      engine = start
      expect(verdict(engine, "touch x")).to eq([:deny, "no-touch"])

      write("#{good}  oops: [\n")
      expect(verdict(engine, "touch x")).to eq([:deny, "no-touch"])
      expect(verdict(engine, "sudo ls").first).to eq(:allow)
      expect(engine.guardrail_rules.mode).to eq("strict")
      expect(Samagotchi::Config.get("guardrails.mode")).to eq("strict")
      expect(warnings).to eq([kept_line])
      expect(engine.guardrail_failures.required).to eq([])

      # Broken in another way: said once more.
      write("#{good}  oops: {\n\n")
      2.times { expect(verdict(engine, "touch x")).to eq([:deny, "no-touch"]) }
      expect(warnings.size).to eq(2)

      write(other)
      expect(verdict(engine, "touch x").first).to eq(:allow)
      expect(verdict(engine, "mkdir x")).to eq([:deny, "no-mkdir"])
      expect(warnings.size).to eq(2)
      expect(engine.guardrail_failures.list).to eq([])
    end

    it "keeps them for a file that can't be read, and reads it again when only its mode changes" do
      skip "root reads every file" if Process.uid.zero?
      write(good)
      engine = start
      write(other)
      File.chmod(0o000, @path)
      expect(verdict(engine, "touch x")).to eq([:deny, "no-touch"])
      expect(warnings).to match([start_with("config.yml can't be read (Permission denied). This session keeps")])

      File.chmod(0o600, @path)
      expect(verdict(engine, "mkdir x")).to eq([:deny, "no-mkdir"])
      expect(warnings.size).to eq(1)
    end

    { "missing" => ->(path) { File.delete(path) }, "empty" => ->(path) { File.write(path, "") } }.each do |what, change|
      it "has no rules while the file is #{what} (as ever), and the last good ones when it comes back broken" do
        write(good)
        engine = start
        expect(verdict(engine, "touch x").first).to eq(:deny)

        change.call(@path)
        expect(verdict(engine, "touch x").first).to eq(:allow)
        expect(warnings).to eq([])

        write("#{good}  oops: [\n")
        expect(verdict(engine, "touch x")).to eq([:deny, "no-touch"])
        expect(warnings).to eq([kept_line])
      end
    end

    it "still denies every call when the last good file had a rule that doesn't load" do
      write(good.sub("verdict: deny", "verdict: maybe"))
      engine = nil
      expect { engine = start }.to output(/verdict must be ask or deny/).to_stderr
      write("oops: [\n")
      expect { expect(verdict(engine, "ls")).to eq([:deny, "guardrail-load"]) }.to output(/verdict must be ask or deny/).to_stderr
    end
  end

  describe "that the process never read whole" do
    let(:start_line) do
      "config.yml doesn't parse near line 7 (did not find expected node content), so none of its settings and guardrail rules " \
        "are loaded. Fix it in an editor, then restart the session"
    end

    it "says at the start that nothing of it is loaded, denies nothing, and loads the rules once it parses" do
      write("#{good}  oops: [\n")
      Samagotchi::ConfigFile.clear_yaml_cache!(@path)
      engine = start
      engine.announce_load_events!
      2.times { expect(verdict(engine, "touch x").first).to eq(:allow) }
      expect(warnings).to eq([start_line])
      expect(engine.guardrail_warning).to eq(start_line)
      expect(engine.guardrail_failures.required).to eq([])

      write(good)
      expect(verdict(engine, "touch x")).to eq([:deny, "no-touch"])
      expect(engine.guardrail_warning).to be_nil
      expect(warnings.size).to eq(1)
    end

    it "says once more when it breaks in another way" do
      write("#{good}  oops: [\n")
      Samagotchi::ConfigFile.clear_yaml_cache!(@path)
      engine = start
      engine.announce_load_events!
      write("#{good}  oops: {\n\n")
      2.times { verdict(engine, "ls") }

      expect(warnings.size).to eq(2)
      expect(warnings.last).to start_with("config.yml doesn't parse near line ").and end_with(start_line[/, so none of its .*/])
    end

    { "missing" => nil, "empty" => "", "only comments" => "# later\n" }.each do |what, text|
      it "says so once when a file that was #{what} at the start breaks" do
        text ? write(text) : File.delete(@path)
        Samagotchi::ConfigFile.clear_yaml_cache!(@path)
        engine = start
        engine.announce_load_events!
        verdict(engine, "ls")
        expect(warnings).to eq([])

        write("#{good}  oops: [\n")
        2.times { expect(verdict(engine, "touch x").first).to eq(:allow) }
        expect(warnings).to eq([start_line])
      end
    end

    it "takes the file as a save in progress leaves it a moment later" do
      write("#{good}  oops: [\n")
      Samagotchi::ConfigFile.clear_yaml_cache!(@path)
      expect(Samagotchi::ConfigFile).to(receive(:sleep).once { write(good) })
      engine = start
      engine.announce_load_events!

      expect(verdict(engine, "touch x")).to eq([:deny, "no-touch"])
      expect(warnings).to eq([])
    end
  end

  it "says so at the first turn when it broke before the session's rules were loaded" do
    write(good)
    Samagotchi::ConfigFile.read_yaml(path: @path)
    write("#{good}  oops: [\n")
    engine = start
    engine.announce_load_events!

    expect(verdict(engine, "touch x")).to eq([:deny, "no-touch"])
    expect(warnings).to eq([kept_line])
  end

  it "says nothing with a valid, a missing or an empty file" do
    write(good)
    engine = start
    [other, "", "# only a comment\n", good].each do |text|
      write(text)
      verdict(engine, "ls")
    end
    File.delete(@path)
    verdict(engine, "ls")

    expect(warnings).to eq([])
    expect(engine.guardrail_failures.list).to eq([])
  end
end
