# frozen_string_literal: true

require "spec_helper"

# Core works with any bundle, so its code names no shipped one: no
# `if source == "decision-card"`. A name is read as text, comments left out: a
# name with a dash anywhere in the code (a help text too), a one-word name only
# as a quoted word or in a %w list. A name built from parts is missed.
#
# A red example: let the bundle say it (a field on its event, a registration),
# or, when core really means that bundle, add the file here with the reason.
RSpec.describe "Core names no shipped bundle" do
  root = File.expand_path("..", __dir__)

  # Bundles named with a word core uses everywhere for a thing of its own (a
  # config section, a role, a folder, a scope). Their names can't be told apart.
  core_words = %w[core dev guardrails participants system]

  # Files where core means the bundle.
  meant = {
    "lib/samagotchi/bootstrap_command.rb" => [%w[agents-md check-in loop-guard slow-commands], "the help says what the core profile installs"],
    "lib/samagotchi/bundle_command/try/command.rb" => [%w[cost-cap], "chi bundle try always runs under cost-cap (core profile)"],
    "lib/samagotchi/bundle_command/try/sandbox.rb" => [%w[cost-cap], "chi bundle try always runs under cost-cap (core profile)"],
    "lib/samagotchi/context_command.rb" => [%w[github-pr], "the help and an error name the bundle to install for a PR's URL"],
    "lib/samagotchi/core_notice.rb" => [%w[cost-cap loop-guard], "the notice says what the core profile is"],
    "lib/samagotchi/helper_launch.rb" => [%w[desktop], "the bundle that builds the macOS helper, whose launch file core reads"],
    "lib/samagotchi/project_init.rb" => [%w[skills], "a project's new id moves the skills bundle's own history folder"],
    "lib/samagotchi/run_options.rb" => [%w[cost-cap], "the example of --set in the help"],
    "lib/samagotchi/send_command/usage.rb" => [%w[cost-cap], "the example of --set in the help"],
    "lib/samagotchi/session_access/remote.rb" => [%w[github-pr], "an error names the bundle to install for a PR's URL"],
    "lib/samagotchi/testing/boundary.rb" => [%w[agents-md claude-peer codex-peer desktop github-pr inline-widgets knowledge loop-guard mcp skills
                                                slow-commands source-links vibe-peer], "the list of what each bundle still takes from core"],
    "lib/samagotchi/web/public/stream_handlers.js" => [%w[claude-peer codex-peer vibe-peer],
                                                       "OLD_PEER_BUNDLES: a worker of chi 0.224 or older marks no peer; goes with it"]
  }

  # Files where the word is something else.
  other_meaning = {
    "desktop" => ["the chi desktop command, update.desktop, and the page on a wide screen",
                  %w[bin/chi lib/samagotchi/config.rb lib/samagotchi/guardrails/pair_command.rb lib/samagotchi/session_access/contract.rb
                     lib/samagotchi/update_command.rb lib/samagotchi/web/public/away_view.js lib/samagotchi/web/public/bar_fold.js]],
    "mcp" => ["chi mcp serve, chi as an MCP server",
              %w[bin/chi lib/samagotchi/mcp_command.rb lib/samagotchi/mcp_server/tools.rb lib/samagotchi/session_access/contract.rb
                 lib/samagotchi/web/mcp_route.rb lib/samagotchi/web/privileges.rb]],
    "ruby" => ["the interpreter",
               %w[lib/samagotchi/chi_home.rb lib/samagotchi/guardrails/pair_command.rb lib/samagotchi/home_command.rb
                  lib/samagotchi/home_doctor.rb lib/samagotchi/project_env.rb]],
    "schedules" => ["chi schedule's file and its key",
                    %w[lib/samagotchi/schedule_command.rb lib/samagotchi/schedule_display.rb lib/samagotchi/schedules.rb
                       lib/samagotchi/schedules/protection_part.rb lib/samagotchi/session_access/remote_stop.rb
                       lib/samagotchi/session_protection.rb]],
    "skills" => ["a peer's own skills/ folder", %w[lib/samagotchi/plugin/peer.rb]]
  }

  # @return [String] +text+ without its comments: whole lines, and what
  #   follows code after a space
  def code(file, text)
    case File.extname(file)
    when ".css", ".html" then text.gsub(%r{/\*.*?\*/|<!--.*?-->}m, "")
    when ".js", ".swift" then text.gsub(%r{^\s*//.*$|\s//\s.*$}, "")
    else text.gsub(/^\s*#.*$|\s#\s.*$/, "")
    end
  end

  # @return [Array<String>] the +names+ that +code+ holds
  def named(code, names)
    words = code.scan(/(["'`])([a-z][a-z0-9-]*)\1/).map(&:last) | code.scan(/%w\[([^\]]*)\]/).flat_map { |list,| list.split }
    names.select { |name| words.include?(name) || (name.include?("-") && code.match?(/(?<![\w-])#{name}(?![\w-])/)) }
  end

  shipped = Dir.children(File.join(root, "lib/samagotchi/bundles")).select { |name| File.directory?(File.join(root, "lib/samagotchi/bundles", name)) }

  let(:found) do
    files = Dir.glob(["bin/chi", "lib/**/*.{rb,js,css,html,swift,erb}"], base: root)
               .reject { |file| file.start_with?("lib/samagotchi/bundles/", "lib/samagotchi/web/public/vendor/") }
    files.to_h { |file| [file, named(code(file, File.read(File.join(root, file), encoding: "UTF-8")), shipped - core_words)] }
         .reject { |_, names| names.empty? }.transform_values(&:sort)
  end
  let(:excused) do
    other_meaning.each_with_object(meant.transform_values { |names, _reason| names.dup }) do |(name, (_reason, files)), all|
      files.each { |file| (all[file] ||= []) << name }
    end.transform_values(&:sort)
  end

  it "in lib and bin/chi, but for the files listed here with their reason (and lists none that no longer does)" do
    expect(found).to eq(excused)
  end

  it "sees a name in code and in a help text, and not one in a comment or inside another word" do
    names = %w[loop-guard btw]
    expect(named(code("a.rb", %(x == "btw" # said by "loop-guard")), names)).to eq(%w[btw])
    expect(named(code("a.js", %(  // loop-guard's\n  by === "loop-guard" // "btw"\n)), names)).to eq(%w[loop-guard])
    expect(named(code("a.rb", "installs loop-guard, and btw"), names)).to eq(%w[loop-guard])
    expect(named(code("a.rb", %w[no-loop-guard loop-guards].join(" ")), names)).to be_empty
    expect(named(code("a.css", "/* loop-guard's\n row */ .btw{}"), names)).to be_empty
  end
end
