# frozen_string_literal: true

require "json"
require "tmpdir"
require "fileutils"
require "securerandom"
require "samagotchi/session"

# `chi --resume ID -p X --non-interactive` on a broken session (its messages
# file can't be read): one line saying why, exit 1, no backtrace. Forks
# bin/chi (ChiCli#fork_chi).
RSpec.describe "chi --resume on a broken session" do
  it "says the session file is corrupted and exits 1, no backtrace" do
    Dir.mktmpdir do |dir|
      state = File.join(dir, "state", "samagotchi", "sessions")
      FileUtils.mkdir_p(state)
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "spec-model", working_directory: dir,
                                                test_run: true)
      session.save(state_dir: state)
      damage_saved_messages(session.id, state_dir: state)

      out, err, status = fork_chi("--resume", session.id, "--non-interactive", "-p", "hi",
                                  env: isolated_chi_env(dir), chdir: dir)

      expect(status.exitstatus).to eq(1)
      expect(out).to eq("")
      expect(err).to start_with("Error: Session file corrupted (#{session.id}): ")
      expect(err.lines.size).to eq(1), err
    end
  end
end
