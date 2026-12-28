# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"

# `chi bundle new`, as an installed chi runs it (ruby -I lib bin/chi, in a
# folder outside the repo): what it writes checks clean and `chi bundle test` passes it.
RSpec.describe "chi bundle new" do
  let(:root) { File.expand_path("../../..", __dir__) }
  let(:tmp) { File.realpath(Dir.mktmpdir("bundle-new-")) }

  after { FileUtils.rm_rf(tmp) }

  def chi(*args, chdir: tmp)
    env = { "HOME" => tmp, "XDG_CONFIG_HOME" => "#{tmp}/.config", "XDG_STATE_HOME" => "#{tmp}/.state",
            "XDG_DATA_HOME" => "#{tmp}/.data", "BUNDLE_GEMFILE" => nil, "RUBYOPT" => nil }
    Open3.capture3(env, RbConfig.ruby, "-I", "#{root}/lib", "#{root}/bin/chi", "bundle", *args, chdir: chdir)
  end

  it "writes a bundle that checks with no errors or warnings, and whose test passes as written" do
    out, err, status = chi("new", "todo-list")
    expect([err, status.exitstatus]).to eq(["", 0])
    expect(out).to start_with("Created todo-list/: manifest.yml, plugin.rb, test/todo_list_test.rb, README.md\n")
    dir = File.join(tmp, "todo-list")
    # Plan J2: a running session tries it before the install, and loads it after.
    expect(out).to include("  /reload todo-list --from #{File.realpath(dir)}   in a running session, tries it there as a test bundle\n")
    expect(out).to include("  chi bundle install .      then /reload todo-list in a running session, or a new session, loads it\n")
    manifest = File.read(File.join(dir, "manifest.yml"))
    expect(manifest).to match(/^plugin:\n  file: plugin.rb\n  sha256: sha256:\h{64}\n/)
    expect(manifest).to include("requires_chi: \">= #{Samagotchi::VERSION}\"")

    out, _err, status = chi("check", chdir: dir)
    expect(out.lines.grep(/\A(error|warn) /)).to eq([])
    expect(out).to include("info registered plugin.rb: command /todo-list\n")
    expect(status.exitstatus).to eq(0)

    expect(File.read(File.join(dir, "test/todo_list_test.rb"))).to include('  #   load_bundle(BUNDLE, host: { cwd: folders.one }).command("/todo-list learn')
    test_out, _err, test_status = chi("test", chdir: dir)
    expect(test_out).to include("3 runs, 6 assertions, 0 failures, 0 errors")
    expect(test_status.exitstatus).to eq(0)
  end

  it "writes into --dir, and refuses a folder that exists and a name that isn't a command name" do
    expect(chi("new", "x", "--dir", "sub").last.exitstatus).to eq(0)
    expect(File).to exist(File.join(tmp, "sub", "x", "plugin.rb"))

    _out, err, status = chi("new", "x", "--dir", "sub")
    expect([err, status.exitstatus]).to eq(["chi bundle new: #{tmp}/sub/x exists already\n", 1])

    _out, err, status = chi("new", "My_Bundle")
    expect(err).to start_with("chi bundle new: \"My_Bundle\" isn't a bundle name")
    expect(status.exitstatus).to eq(1)
    expect(chi("new").last.exitstatus).to eq(2)
  end
end
