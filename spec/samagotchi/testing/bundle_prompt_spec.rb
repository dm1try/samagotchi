# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "samagotchi/testing"

# The bundle test kit's side of chi.prompt_section and chi.prompt_changed!.
RSpec.describe Samagotchi::Testing::Bundle, "prompt sections" do
  let(:dir) { Dir.mktmpdir("kit-prompt-") }
  let(:loaded) { [] }

  after do
    loaded.each(&:shutdown)
    FileUtils.rm_rf(dir)
  end

  def load_plugin(source, **)
    File.write(File.join(dir, "plugin.rb"), source)
    File.write(File.join(dir, "manifest.yml"),
               YAML.dump({ "name" => "tone", "version" => "1.0.0", "files" => {},
                           "plugin" => { "file" => "plugin.rb", "sha256" => "" } }))
    described_class.load(dir, **).tap { |bundle| loaded << bundle }
  end

  it "runs the sections as a prompt build does and counts chi.prompt_changed!" do
    bundle = load_plugin(<<~RUBY)
      class Plugin
        def initialize(_settings) = @style = nil

        def register(chi)
          chi.prompt_section("tone") { |ctx| @style && "\#{@style} for \#{ctx.model_key}" }
          chi.command("/tone", "sets the tone") do |args, _ctx|
            @style = args
            chi.prompt_changed!
            "tone: \#{args}"
          end
        end
      end
    RUBY

    expect(bundle.prompt_text).to be_nil
    bundle.command("/tone concise")
    expect(bundle.prompt_changes).to eq(1)
    expect(bundle.prompt_text).to eq("From tone (tone):\nconcise for model")
    expect(bundle.prompt_sections.map(&:to_stats)).to eq([{ bundle: "tone", name: "tone" }])
    expect(bundle.declarations.map(&:name)).to include(:prompt_section)
  end

  it "asks through ctx.cache_confirm for a command sent with confirm: and history, as chi does" do
    bundle = load_plugin(<<~RUBY)
      class Plugin
        def initialize(_settings) = @style = "concise"

        def register(chi)
          chi.command("/tone", "sets the tone") do |args, ctx|
            word = (args.split - %w[--yes -y]).join(" ")
            ask = ctx.cache_confirm("/tone \#{word}", changed: word != @style)
            next ["tone: \#{word} restarts the cache.", ask] if ask

            @style = word
            "tone: \#{word}"
          end
        end
      end
    RUBY

    expect(bundle.command("/tone detailed", confirm: true)).to eq("tone: detailed")
    bundle.set(history: true, context_tokens: 900)
    text, ask = bundle.command("/tone teaching", confirm: true)
    expect(text).to eq("tone: teaching restarts the cache.")
    expect([ask.line, ask.title, ask.button]).to eq(["/tone teaching --yes", "Apply change?", "Apply"])
    expect(ask.text).to eq("The next turn starts without a prompt cache: the model reads the whole conversation again " \
                           "(about 900 tokens).\n" \
                           "Nothing has changed yet: send `/tone teaching --yes` to apply.")
    expect(bundle.command("/tone teaching --yes", confirm: true)).to eq("tone: teaching")
    expect(bundle.command("/tone concise")).to eq("tone: concise")
  end

  it "gives ctx.model_names from the session's model, or as the test sets them" do
    bundle = load_plugin("class Plugin\n  def initialize(_settings) = nil\n  def register(chi) = nil\nend\n")
    ctx = Samagotchi::Plugin::Context.new(bundle: "tone", label: "l", settings: {}, host: Samagotchi::Testing::Host.build(bundle.recorder))

    expect(ctx.model_names).to eq(%w[test:model model])
    bundle.set(model_names: %w[tiny box:gemma gemma])
    expect(ctx.model_names).to eq(%w[tiny box:gemma gemma])
  end
end
