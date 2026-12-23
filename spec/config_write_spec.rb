# frozen_string_literal: true

require "tmpdir"
require "yaml"
require "spec_helper"
require "samagotchi/config"

# /model --default and /model --alias write one key into config.yml; the
# rest of the file, comments included, stays as the user wrote it.
RSpec.describe Samagotchi::ConfigFile, "writes to config.yml" do
  around do |example|
    Dir.mktmpdir("chi-config-write") do |dir|
      @path = File.join(dir, "config.yml")
      example.run
    end
  end

  let(:commented) do
    <<~YAML
      # my chi config
      default:
        # the model I use most
        model: old-model   # was gemma
        thinking: high
      model_aliases:
        small: gemma-small   # quick one
      # hosts below
      hosts:
        box:
          host: 192.168.1.5
    YAML
  end

  def write_config(text)
    File.write(@path, text)
    described_class.clear_yaml_cache!(@path)
  end

  def data = YAML.safe_load_file(@path)

  describe ".write_default_model!" do
    it "replaces default.model in place and keeps the comments" do
      write_config(commented)

      described_class.write_default_model!("box:qwen", path: @path)

      expect(File.read(@path)).to eq(commented.sub("  model: old-model   # was gemma", '  model: "box:qwen"'))
      expect(data.dig("default", "model")).to eq("box:qwen")
    end

    it "adds model under an existing default: without one" do
      write_config("# top\ndefault:\n  thinking: high\n# end\n")

      described_class.write_default_model!("qwen", path: @path)

      expect(File.read(@path)).to eq("# top\ndefault:\n  thinking: high\n  model: \"qwen\"\n# end\n")
    end

    it "appends a default: section when the file has none" do
      write_config("# only hosts\nhosts:\n  box:\n    host: a\n")

      described_class.write_default_model!("qwen", path: @path)

      expect(File.read(@path)).to start_with("# only hosts\nhosts:\n")
      expect(data).to eq("hosts" => { "box" => { "host" => "a" } }, "default" => { "model" => "qwen" })
    end

    it "writes a new file" do
      described_class.write_default_model!("qwen", path: @path)

      expect(data).to eq("default" => { "model" => "qwen" })
    end

    it "falls back to a whole rewrite for a flow-style section" do
      write_config("# gone\ndefault: {model: a, thinking: high}\n")

      described_class.write_default_model!("b", path: @path)

      expect(data).to eq("default" => { "model" => "b", "thinking" => "high" })
    end

    it "never writes a section twice" do
      write_config("default: {model: a}\n")

      described_class.write_default_model!("b", path: @path)

      expect(File.read(@path).scan(/^default:/).length).to eq(1)
      expect(data).to eq("default" => { "model" => "b" })
    end
  end

  describe ".write_model_alias!" do
    it "adds an alias and keeps the comments" do
      write_config(commented)

      previous = described_class.write_model_alias!("big", "box:qwen-32b", path: @path)

      expect(previous).to be_nil
      expect(File.read(@path)).to include("# my chi config", "  small: gemma-small   # quick one", "# hosts below")
      expect(data["model_aliases"]).to eq("small" => "gemma-small", "big" => "box:qwen-32b")
    end

    it "replaces an alias written in another case and returns its old target" do
      write_config(commented.sub("small:", "Small:"))

      previous = described_class.write_model_alias!("small", "gemma-tiny", path: @path)

      expect(previous).to eq("gemma-small")
      expect(File.read(@path)).to include("# hosts below")
      expect(data["model_aliases"]).to eq("small" => "gemma-tiny")
    end

    it "refuses a reserved name" do
      expect { described_class.write_model_alias!("default", "x", path: @path) }
        .to raise_error(ArgumentError, /reserved/)
    end
  end

  describe ".write_setting!" do
    it "adds web.markdown: true as a real boolean, keeping the comments" do
      write_config(commented)

      expect(described_class.write_setting!("web.markdown", true, path: @path)).to be(true)

      expect(File.read(@path)).to eq("#{commented}web:\n  markdown: true\n")
      expect(data.dig("web", "markdown")).to be(true)
      expect(Samagotchi::Config.resolve("web.markdown", file_data: data, env: {})).to be(true)
    end

    it "replaces the key on its line in an existing section" do
      write_config("# web\nweb:\n  # render answers\n  markdown: false   # off for now\n  port: 4567\n")

      described_class.write_setting!("web.markdown", true, path: @path)

      expect(File.read(@path)).to eq("# web\nweb:\n  # render answers\n  markdown: true\n  port: 4567\n")
    end

    it "types the value as the entry reads it, and writes an integer bare" do
      write_config("# mine\n")
      described_class.write_setting!("web.markdown", "yes", path: @path)
      described_class.write_setting!("session.max_count", "50", path: @path)

      expect(File.read(@path)).to eq("# mine\nweb:\n  markdown: true\nsession:\n  max_count: 50\n")
    end

    it "refuses an unknown key, a value of the wrong type and a key config.yml doesn't hold" do
      expect { described_class.write_setting!("web.nope", true, path: @path) }.to raise_error(ArgumentError, /unknown config key/)
      expect { described_class.write_setting!("web.markdown", "maybe", path: @path) }
        .to raise_error(Samagotchi::SessionConfig::Error, /takes true or false/)
      expect { described_class.write_setting!("model.profile", "qwen36", path: @path) }.to raise_error(ArgumentError, /section\.key/)
      expect(File.exist?(@path)).to be(false)
    end
  end

  # Everything the user wrote is in a file that doesn't parse: a writer that
  # took it for an empty one would leave only its own key.
  describe "a config.yml that doesn't parse" do
    writers = {
      "write_default_model!" => ->(path) { described_class.write_default_model!("qwen", path: path) },
      "write_model_alias!" => ->(path) { described_class.write_model_alias!("big", "qwen", path: path) },
      "write_setting!" => ->(path) { described_class.write_setting!("web.markdown", true, path: path) }
    }
    broken = {
      "an open bracket" => ["default:\n  model: a\n  oops: [\nweb:\n  port: 1\n", /doesn't parse near line 3 \(did not find expected ',' or '\]'\)/],
      "a wrong indentation" => ["default:\n   model: a\n  thinking: high\n", /doesn't parse near line 3 \(did not find expected key\)/],
      "a bad byte" => ["default:\n  model: a\nx: \xff\n", /doesn't parse near line 3 \(invalid leading UTF-8 octet\)/],
      "a date" => ["default:\n  model: a\nx: 2026-01-31\n", /doesn't parse \(a date without quotes/],
      "a symbol" => ["default:\n  model: :a\n", /doesn't parse \(a word that starts with ':'/],
      "an alias" => ["default: &d\n  model: a\nx: *d\n", /doesn't parse \(a YAML alias/],
      "a list" => ["- a\n", /top level isn't a mapping/],
      "a bare false" => ["false\n", /top level isn't a mapping/]
    }

    writers.each do |name, write|
      broken.each do |what, (text, reason)|
        it "is left as it was by #{name} (#{what})" do
          write_config(text)

          expect { instance_exec(@path, &write) }.to raise_error(described_class::Broken, reason)
          expect(File.binread(@path)).to eq(text.b)
        end
      end

      it "is refused by #{name} also after a version that parsed" do
        write_config(commented)
        described_class.read_yaml(path: @path)
        File.write(@path, "#{commented}  oops: [\n")

        expect { instance_exec(@path, &write) }.to raise_error(described_class::Broken)
        expect(File.read(@path)).to eq("#{commented}  oops: [\n")
      end

      it "is not in the way of #{name} when it is only empty or comments" do
        ["", "# nothing yet\n"].each do |text|
          write_config(text)
          instance_exec(@path, &write)
          expect(data.size).to eq(1)
        end
      end
    end

    it "never shows a value from the file (it may be a key)" do
      write_config("default:\n  model: !!float s3cret\n")

      expect { described_class.write_default_model!("qwen", path: @path) }.to raise_error(described_class::Broken) { |error|
        expect(error.message).to include("doesn't parse (a value that doesn't fit its tag)")
        expect(error.message).not_to include("s3cret")
      }
    end

    it "says what to do" do
      write_config("a: [\n")

      expect { described_class.write_default_model!("qwen", path: @path) }
        .to raise_error("#{@path} doesn't parse near line 1 (did not find expected node content), so chi won't change it. " \
                        "Fix it in an editor, then try again")
    end
  end
end
