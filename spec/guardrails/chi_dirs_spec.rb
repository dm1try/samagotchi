# frozen_string_literal: true

require "samagotchi/guardrails"
require "samagotchi/guardrails/chi_dirs"
require "samagotchi/system_one/self_protect"
require "samagotchi/schedules"

# chi's dir sets; what each surface answers with them is pinned in
# path_consistency_spec.rb.
RSpec.describe Samagotchi::Guardrails::ChiDirs do
  let(:state) { Samagotchi::Paths.state_dir }
  let(:config) { Samagotchi::ConfigFile.config_dir }

  it "is the set each surface named: ParentApprovals', Targets', SelfProtect's and ReviewPaths'" do
    expect(Samagotchi::Guardrails::ParentApprovals.chi_dirs).to eq(described_class.protected)
    expect(described_class.protected).to include(config, File.join(state, "guardrails"), File.join(state, "context"),
                                                 File.join(state, "mailbox"))
    expect(Samagotchi::SystemOne::SelfProtect.chi_dirs).to eq(described_class.self_protect)
    expect(described_class.self_protect).to include(Samagotchi::Guardrails::PathResolve.real(state))
    expect(Samagotchi::Guardrails::ReviewPaths.chi_dirs).to eq(described_class.review)
    expect(described_class.review).to eq([state, File.join(Samagotchi::Paths.config_home, "samagotchi")])
  end

  # A file among the dirs: the readers match a file root as the path itself.
  it "holds schedules.json, where Schedules keeps it for the default sessions dir" do
    expect(described_class.schedules_file).to eq(Samagotchi::Schedules.new.path)
    expect(described_class.protected).to include(Samagotchi::Schedules.new.path)
    facts = { paths: [Samagotchi::Schedules.new.path], command: nil }
    expect(Samagotchi::Guardrails::ParentApprovals.chi_files?(facts)).to be(true)
    expect(Samagotchi::Guardrails::ParentApprovals.chi_files?(paths: ["#{Samagotchi::Schedules.new.path}.bak"], command: nil)).to be(false)
  end

  it "adds a hooks dir configured outside the config dir for review" do
    Dir.mktmpdir("chi-dirs") do |dir|
      with_config_home(File.join(dir, "config")) do
        config = File.join(dir, "config", "samagotchi")
        hooks = File.join(dir, "hooks")
        File.write(File.join(config, "config.yml"), "hooks:\n  hooks_dir: #{hooks}\n")
        expect(described_class.review).to eq([state, config, hooks])
        File.write(File.join(config, "config.yml"), "hooks:\n  hooks_dir: #{File.join(config, "my-hooks")}\n")
        expect(described_class.review).to eq([state, config])
      end
    end
  end

  it "adds the session repo's git hooks dirs for touches" do
    context = Samagotchi::Guardrails::Context.new(cwd: Dir.pwd)
    allow(context).to receive(:hooks_dirs).with("/repo").and_return(["/opt/team-hooks", "/repo/.git/hooks"])
    expect(described_class.touches(context, "/repo")).to eq([*described_class.protected, "/opt/team-hooks", "/repo/.git/hooks"])
    expect(Samagotchi::Guardrails::Targets.chi_dirs(context, "/repo")).to eq(described_class.touches(context, "/repo"))
  end
end
