# frozen_string_literal: true

require "spec_helper"
require "digest"
require "fileutils"
require "open3"
require "rbconfig"
require "stringio"
require "tmpdir"
require "yaml"
require "samagotchi/bundle_command"
require "samagotchi/bundle_command/run"
require "samagotchi/memory_bundle/installer"

# `chi bundle run NAME [words…]`: the installed bundle's command:, loaded here.
RSpec.describe Samagotchi::BundleCommand::Run do
  let(:tmp) { File.realpath(Dir.mktmpdir("bundle-run")) }
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:kept) { File.join(tmp, "cfg", "samagotchi", "memories", ".bundles", "tool") }
  let(:touch) { "File.write(#{File.join(tmp, "ran").inspect}, 'x')\n" }

  around do |example|
    saved = ENV.fetch("XDG_CONFIG_HOME", nil)
    ENV["XDG_CONFIG_HOME"] = File.join(tmp, "cfg")
    example.run
  ensure
    ENV["XDG_CONFIG_HOME"] = saved
    FileUtils.rm_rf(tmp)
  end

  def install(files, command: "tool.rb", force: false, **extra)
    src = File.join(tmp, "src")
    FileUtils.rm_rf(src)
    FileUtils.mkdir_p(File.join(src, "scripts"))
    files.each { |file, body| File.write(File.join(src, "scripts", file), body) }
    manifest = { "name" => "tool", "version" => "1.0.0", "files" => {},
                 "scripts" => files.transform_values { |body| "sha256:#{Digest::SHA256.hexdigest(body)}" } }
    manifest["command"] = command if command
    File.write(File.join(src, "manifest.yml"), YAML.dump(manifest.merge(extra.transform_keys(&:to_s))))
    Samagotchi::MemoryBundle::Installer.new(source: src, name: "tool", scope: "system", strict: true, force: force).run
  end

  def chi(*words) = Samagotchi::BundleCommand.new(["run", *words], stdout: out, stderr: err).run

  # Each refusal is one line and exit 1, and the script never ran.
  def expect_refusal(line)
    expect([chi("tool"), err.string]).to eq([1, "chi bundle run: #{line}\n"])
    expect(File.exist?(File.join(tmp, "ran"))).to be(false)
  end

  describe "what runs" do
    it "gives the script every word after the name unread, and its exit status" do
      install({ "tool.rb" => "File.write(#{File.join(tmp, "words").inspect}, args.inspect)\nexit 3\n" })
      expect(chi("tool", "go", "--help", "-h", "--force", "--")).to eq(3)
      expect(File.read(File.join(tmp, "words"))).to eq(%w[go --help -h --force --].inspect)
      expect(err.string).to eq("")
    end

    it "is 0 when the script just ends, its own status for abort, and 130 on Ctrl-C" do
      { "1 + 1" => 0, "exit" => 0, "exit false" => 1, "raise Interrupt" => 130 }.each do |body, status|
        install({ "tool.rb" => body }, force: true)
        expect(chi("tool")).to eq(status), body
      end
      expect(err.string).to eq("")
    end

    it "shows runtime and args at the script's top level only: neither to a file it requires, nor to later code" do
      install({ "tool.rb" => "require_relative 'other'\nexit(BundleRunSpecOther.new.sees? ? 1 : (runtime && args == ['a'] ? 0 : 2))\n",
                "other.rb" => "class BundleRunSpecOther\n  def sees? = respond_to?(:runtime, true) || respond_to?(:args, true)\nend\n" })
      expect(chi("tool", "a")).to eq(0)
      expect(Object.new.respond_to?(:runtime, true)).to be(false)
    ensure
      Object.send(:remove_const, :BundleRunSpecOther) if Object.const_defined?(:BundleRunSpecOther)
    end

    it "says a script's own error in one line with its place, exit 1" do
      { "\nraise 'no luck'\nputs 1" => "no luck (tool.rb:2)",
        "raise ArgumentError, \"one\\ntwo\"" => "one (tool.rb:1)",
        "def x(" => /\Atool\.rb:1: /,
        "require 'no_such_file_here'" => "cannot load such file -- no_such_file_here (tool.rb:1)",
        "def deep = deep\ndeep" => "stack level too deep (tool.rb:1)" }.each do |body, words|
        install({ "tool.rb" => body }, force: true)
        err.truncate(0)
        err.rewind
        expect(chi("tool")).to eq(1), body
        expect(err.string.lines.size).to eq(1), err.string
        expect(err.string.delete_prefix("chi bundle run: bundle tool's command failed: ").chomp).to match(words)
      end
    end

    it "runs through bin/chi with the terminal's own streams and folder" do
      install({ "tool.rb" => "puts Dir.pwd, $stdin.read, args\nwarn 'to stderr'\nexit 4\n" })
      env = { "XDG_CONFIG_HOME" => File.join(tmp, "cfg"), "XDG_STATE_HOME" => File.join(tmp, "state") }
      result = Open3.capture3(env, RbConfig.ruby, File.expand_path("../../../bin/chi", __dir__), "bundle", "run", "tool", "--help",
                              stdin_data: "typed", chdir: tmp)
      expect([*result.first(2), result.last.exitstatus]).to eq(["#{tmp}\ntyped\n--help\n", "to stderr\n", 4])
    end
  end

  describe "what is refused" do
    it "without a name is a usage error; --help before it prints the help" do
      expect([chi, chi("--nope"), chi("../x"), err.string]).to eq([2, 2, 2, "Usage: chi bundle run NAME [WORDS...]\n" * 3])
      expect([chi("--help"), out.string]).to match([0, start_with("Usage: chi bundle run NAME [WORDS...]\n")])
    end

    it "a bundle that isn't installed, with the command that installs it" do
      expect_refusal("bundle tool isn't installed: chi bundle install tool")
    end

    it "a bundle without a command" do
      install({ "tool.rb" => touch }, command: nil)
      expect_refusal("bundle tool has no command")
    end

    it "a bundle this chi is too old for, in its standing's words" do
      install({ "tool.rb" => touch }, force: true, requires_chi: ">= 99.0")
      expect_refusal("bundle tool: #{Samagotchi::InstalledBundles.standing("tool").refusal.text}")
      expect(err.string).to include("99.0")
    end

    it "a kept manifest.yml that is gone, was edited, or isn't this version's" do
      install({ "tool.rb" => touch })
      yml = File.join(kept, "manifest.yml")
      text = File.read(yml)
      File.write(yml, "#{text}# mine\n")
      expect_refusal("bundle tool's manifest.yml differs from the installed one (reinstall the bundle)")

      err.string = +""
      File.delete(yml)
      expect_refusal("bundle tool's manifest.yml is missing (reinstall the bundle)")

      err.string = +""
      File.write(yml, text)
      record = File.join(kept, "manifest.json")
      File.write(record, JSON.generate(JSON.parse(File.read(record)).except("manifest_sha")))
      expect_refusal("bundle tool's manifest.yml may be another version's (reinstall the bundle)")
    end

    it "a command: this chi can't read, though the rest of the manifest is fine" do
      install({ "tool.rb" => touch })
      yml = File.join(kept, "manifest.yml")
      record = File.join(kept, "manifest.json")
      sha = "sha256:#{Digest::SHA256.file(yml).hexdigest}"
      File.write(yml, File.read(yml).sub("command: tool.rb", "command: gone.rb"))
      # As an install by a chi that reads another shape of the key records it.
      File.write(record, File.read(record).sub(sha, "sha256:#{Digest::SHA256.file(yml).hexdigest}"))
      expect_refusal("bundle tool's manifest.yml: command: gone.rb isn't under scripts: (reinstall the bundle)")
    end

    it "any script of the bundle that changed since the install, or is gone" do
      install({ "tool.rb" => touch, "other.rb" => "1\n" })
      other = File.join(kept, "scripts", "other.rb")
      File.write(other, "2\n")
      expect(chi("tool")).to eq(1)
      expect(err.string).to include("other.rb")
      File.delete(other)
      expect(chi("tool")).to eq(1)
      expect(err.string.lines.size).to eq(2)
      expect(File.exist?(File.join(tmp, "ran"))).to be(false)
    end
  end
end

RSpec.describe Samagotchi::BundleCommand::Runtime do
  let(:tmp) { File.realpath(Dir.mktmpdir("bundle-runtime")) }

  after { FileUtils.rm_rf(tmp) }

  def runtime(env = {}) = described_class.new(scripts_dir: File.join(tmp, "scripts"), env: { "HOME" => tmp }.merge(env))

  it "chi is how to start this chi outside a shell: absolute paths, and the env it needs" do
    allow(Samagotchi::ChiHome).to receive(:current).and_return(nil)
    chi = runtime("XDG_STATE_HOME" => "state", "GEM_HOME" => "/gems", "OPENAI_API_KEY" => "sk-1", "XDG_CONFIG_HOME" => "").chi
    expect(chi).to have_attributes(argv: [RbConfig.ruby, File.join(Samagotchi::InstalledGem::ROOT, "bin", "chi")],
                                   source_dir: Samagotchi::InstalledGem::ROOT,
                                   env: { "XDG_STATE_HOME" => File.expand_path("state"), "GEM_HOME" => "/gems" })
  end

  it "chi boots the chi home when there is one, with no GEM_*" do
    home = instance_double(Samagotchi::ChiHome::Record, boot_argv: ["/r/ruby", "-e", "boot"])
    allow(Samagotchi::ChiHome).to receive(:current).and_return(home)
    expect(runtime("GEM_HOME" => "/gems", "XDG_CONFIG_HOME" => "/cfg").chi)
      .to have_attributes(argv: ["/r/ruby", "-e", "boot", "--"], env: { "XDG_CONFIG_HOME" => "/cfg" })
  end

  it "chi runs an installed gem's RubyGems wrapper, not the versioned bin/chi inside the gem" do
    allow(Samagotchi::ChiHome).to receive(:current).and_return(nil)
    FileUtils.mkdir_p(File.join(tmp, "bin"))
    File.write(File.join(tmp, "bin", "chi"), "")
    spec = Gem::Specification.new { |s| s.name = "samagotchi"; s.version = "9.9.9" }
    spec.loaded_from = File.join(tmp, "specifications", "samagotchi-9.9.9.gemspec")
    allow(spec).to receive(:full_gem_path).and_return(Samagotchi::InstalledGem::ROOT)
    allow(Gem).to receive(:loaded_specs).and_return("samagotchi" => spec)
    expect(runtime.chi.argv).to eq([RbConfig.ruby, File.join(tmp, "bin", "chi")])
  end

  it "launch compares the installed app with the sources in the bundle's own scripts/" do
    FileUtils.mkdir_p(File.join(tmp, "scripts"))
    File.write(File.join(tmp, "scripts", "App.swift"), "x")
    launch = runtime.launch
    expect(launch.swift_files).to eq([File.join(tmp, "scripts", "App.swift")])
    expect(launch.path).to start_with(tmp)
  end

  it "host_keys has names, hosts and the store command, never a key; inspect shows no value either" do
    allow(Samagotchi::HostKeys).to receive(:listing).with(config_home: "/cfg", env: hash_including("K" => "sk-1"))
                                                    .and_return([{ name: "K", hosts: ["h"], state: :shell_only }])
    keys = runtime("K" => "sk-1").host_keys(config_home: "/cfg")
    expect(keys.map(&:to_h)).to eq([{ name: "K", hosts: ["h"], state: :shell_only, store_command: Samagotchi::HostKeys.store_command("K") }])
    expect(runtime("K" => "sk-1").inspect).not_to include("sk-1")
  end
end
