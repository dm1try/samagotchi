# frozen_string_literal: true

require "rbconfig"
require "tmpdir"
require "fileutils"
require_relative "support/bounded_capture"

# A first run with no config at all: one line naming config.yml's
# default.model, not a backtrace, whichever way the session would start.
# The default (attached) start runs a real bin/chi; the others fork it
# (ChiCli#fork_chi).
RSpec.describe "chi without a configured model" do
  let(:chi) { File.expand_path("../bin/chi", __dir__) }
  let(:home) { Dir.mktmpdir("chi-first-run") }
  let(:env) do
    { "HOME" => home, "XDG_CONFIG_HOME" => File.join(home, "config"), "XDG_STATE_HOME" => File.join(home, "state"),
      "SAMAGOTCHI_DEFAULT_MODEL" => nil }
  end

  after { FileUtils.rm_rf(home) }

  [[], ["-p", "hi", "--non-interactive"]].each do |args|
    it "says where to set the model (chi #{args.join(" ")})".rstrip do
      _out, err, status =
        if args.empty?
          BoundedCapture.capture3(env, RbConfig.ruby, chi, *args, stdin_data: "", timeout: 20)
        else
          fork_chi(*args, env: env, timeout: 20)
        end

      expect(status.exitstatus).to eq(1)
      expect(err).to eq("Error: no model configured: set default.model in #{home}/config/samagotchi/config.yml " \
                        "to the model id your server serves (or SAMAGOTCHI_DEFAULT_MODEL, or pass --model ID); " \
                        "see docs/configuration.md; or run: chi bootstrap HOST[:PORT]\n")
    end

    it "names the line of a config.yml that doesn't parse (chi #{args.join(" ")})".rstrip do
      path = File.join(home, "config", "samagotchi", "config.yml")
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "default:\n  model: mine\n thinking: high\n")
      _out, err, status = fork_chi(*args, env: env, timeout: 20)

      expect(status.exitstatus).to eq(1)
      expect(err).to eq("Error: no model configured: ~/config/samagotchi/config.yml doesn't parse near line 3 (did not find expected key), " \
                        "so none of its settings are loaded. Fix it in an editor, then try again\n")
    end
  end
end
