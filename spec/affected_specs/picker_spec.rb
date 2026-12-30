# frozen_string_literal: true

require_relative "../../script/affected_specs/picker"

# script/affected-specs' mapping, on an in-memory tree: changed paths in,
# ranked spec picks, the page tests' files and hints out.
RSpec.describe AffectedSpecs::Picker do
  # Answers what Picker asks of a GitTree from a { path => text } hash.
  # +lines+: { path => the line numbers its change touches }.
  FakeTree = Struct.new(:files, :lines) do
    def spec_files = files.keys.select { |path| path.end_with?("_spec.rb") }
    def read(path) = files[path]
    def added_lines(path) = files.fetch(path, "").lines(chomp: true).each_with_index.map { |line, index| [index + 1, line] }

    def changed_lines(path) = (lines || {}).fetch(path, [])

    def mentions_each(words, paths)
      words.to_h { |word| [word, mentions(word, paths, word: true)] }.reject { |_, hits| hits.empty? }
    end

    def mentions(text, paths, word: false)
      pattern = word ? /(?<![\w:])#{Regexp.escape(text)}(?!\w)/ : Regexp.new(Regexp.escape(text))
      paths.to_h { |path| [path, files.fetch(path, "").scan(pattern).size] }.select { |_, count| count.positive? }
    end
  end

  let(:files) do
    {
      "lib/samagotchi/terminal_ui/attached_loop.rb" => "module Samagotchi\n  class TerminalUI\n    class AttachedLoop\n    end\n  end\nend\n",
      "spec/terminal_ui/attached_loop_spec.rb" => "",
      "spec/attached_loop_resume_spec.rb" => "",
      "spec/web_attached_loop_spec.rb" => "",
      "spec/other_spec.rb" => "AttachedLoop.new; AttachedLoop.new",
      "spec/another_spec.rb" => "AttachedLoop",
      "spec/docs_configuration_spec.rb" => "",
      "spec/bare_mention_spec.rb" => "CLI",
      "spec/support/fake_executables.rb" => "",
      "spec/uses_fakes_spec.rb" => 'require_relative "support/fake_executables"',
      "spec/samagotchi/memory_bundle/shipped_profiles_spec.rb" => "",
      "spec/web/public/activity.test.js" => "",
      "spec/web/public/tally.test.js" => 'import { x } from "../../../lib/samagotchi/web/public/activity.js";',
      "spec/samagotchi/plugin/loop_guard_bundle_spec.rb" => ""
    }
  end

  let(:lines) { {} }

  def pick(*changed) = described_class.new(changed: changed, tree: FakeTree.new(files, lines)).pick
  def paths(picks) = picks.map(&:path)

  it "picks the spec-map specs for changes in the spec-map scripts" do
    files["script/spec_map/command.rb"] = ""
    %w[spec/spec_map/cli_spec.rb spec/spec_map/map_spec.rb spec/spec_map/recorder_spec.rb].each do |path|
      files[path] = ""
    end

    result = pick("script/spec_map/command.rb")

    expect(paths(result.ruby)).to eq(%w[
      spec/spec_map/cli_spec.rb
      spec/spec_map/map_spec.rb
      spec/spec_map/recorder_spec.rb
    ])
    expect(result.ruby.map(&:reason)).to all(start_with("rule: "))
  end

  it "always picks the event drift spec for an unrelated lib file" do
    files["lib/samagotchi/session.rb"] = ""
    files["spec/events_drift_spec.rb"] = ""

    picked = pick("lib/samagotchi/session.rb").ruby.find { |entry| entry.path == "spec/events_drift_spec.rb" }

    expect(picked).not_to be_nil
    expect(picked.required).to be(true)
    expect(picked.reason).to start_with("rule: ")
  end

  it "always picks specs that scan lib sources as text for an unrelated lib file" do
    files["lib/samagotchi/session.rb"] = ""
    %w[spec/participants_core_files_spec.rb spec/web/participant_view_spec.rb spec/bridge/turn_state_calls_spec.rb].each do |path|
      files[path] = ""
    end

    picked = pick("lib/samagotchi/session.rb").ruby

    expect(paths(picked) & %w[spec/participants_core_files_spec.rb spec/web/participant_view_spec.rb
                              spec/bridge/turn_state_calls_spec.rb]).to eq(
                                %w[spec/participants_core_files_spec.rb spec/web/participant_view_spec.rb
                                   spec/bridge/turn_state_calls_spec.rb]
                              )
    expect(picked.select { |entry| entry.path.start_with?("spec/") && entry.path.include?("participant") }
      .map(&:reason)).to all(start_with("rule: "))
  end

  it "always picks the bundle names spec for core's code of any kind, and for a new bundle" do
    files["spec/core_names_no_bundle_spec.rb"] = ""
    %w[lib/samagotchi/session.rb lib/samagotchi/web/public/card.js lib/samagotchi/web/public/index.html bin/chi
       lib/samagotchi/bundles/new-one/manifest.yml].each do |path|
      files[path] = ""
      picked = pick(path).ruby.find { |entry| entry.path == "spec/core_names_no_bundle_spec.rb" }

      expect(picked&.required).to be(true), path
    end
  end

  it "always picks the continue-carry store ratchet with the session-store ratchet" do
    files["lib/samagotchi/peer_outbox.rb"] = ""
    expected = %w[spec/session_stores_spec.rb spec/session_continue_carry_spec.rb]
    expected.each { |path| files[path] = "" }

    picked = pick("lib/samagotchi/peer_outbox.rb").ruby.select { |entry| expected.include?(entry.path) }

    expect(paths(picked)).to eq(expected)
    expect(picked.map(&:required)).to all(be(true))
    expect(picked.map(&:reason)).to all(
      eq("rule: reads every lib file as text (stores and continue carry, compat shims, transition locks, " \
         "lifecycle writers, Log tags, events) (lib/samagotchi/peer_outbox.rb)")
    )
  end

  it "always picks the load budget specs for an unrelated lib file" do
    budget_specs = %w[spec/samagotchi/testing/sandbox_spec.rb spec/core_without_web_spec.rb]
    files["lib/samagotchi/foo.rb"] = ""
    files.merge!(budget_specs.to_h { |path| [path, ""] })

    picked = pick("lib/samagotchi/foo.rb").ruby.select { |entry| budget_specs.include?(entry.path) }

    expect(paths(picked)).to match_array(budget_specs)
    expect(picked.map(&:required)).to all(be(true))
    expect(picked.map(&:reason).uniq).to eq([
      "rule: load budgets: the lib files `require \"samagotchi/testing\"` loads (sandbox_spec), the core files load " \
        "no chi web (core_without_web_spec; a child Ruby, so no map ties it to a lib file) (lib/samagotchi/foo.rb)"
    ])
  end

  it "always picks the contract specs for a file of the plugin API or a shipped bundle, for no other lib file" do
    contract = %w[spec/samagotchi/testing/contract_spec.rb spec/samagotchi/testing/shipped_bundles_spec.rb
                  spec/samagotchi/testing/boundary_spec.rb spec/samagotchi/bundle_command/check_spec.rb
                  spec/samagotchi/plugin/api_surface_spec.rb]
    files.merge!(contract.to_h { |path| [path, ""] })
    required = ->(path) { paths(pick(path).ruby.select(&:required)) & contract }

    %w[commands/params.rb plugin/peer.rb session_metrics/cost.rb bundles/btw/plugin.rb].each do |file|
      expect(required.call("lib/samagotchi/#{file}")).to match_array(contract), file
    end
    # What api_surface_spec reads besides the classes.
    %w[docs/hooks.md spec/fixtures/plugin_api_surface.txt].each { |file| expect(required.call(file)).to match_array(contract), file }
    expect(required.call("lib/samagotchi/version.rb")).to eq([])
  end

  it "always picks the specs that check every shipped bundle: all for a manifest, the code's readers for a Ruby file" do
    manifests = %w[spec/samagotchi/bundle_manifest_spec.rb spec/samagotchi/memory_bundle/shipped_profiles_spec.rb
                   spec/samagotchi/memory_bundle/shipped_update_spec.rb spec/chi_bundle_cli_spec.rb]
    code = %w[spec/samagotchi/bundles_on_demand_spec.rb spec/samagotchi/bundle_settings_check_spec.rb
              spec/samagotchi/testing/bundle_worktrees_spec.rb]
    files.merge!([*manifests, *code].to_h { |path| [path, ""] })
    required = ->(file) { paths(pick("lib/samagotchi/bundles/btw/#{file}").ruby.select(&:required)) }

    expect(required.call("manifest.yml")).to match_array(manifests + code)
    %w[plugin.rb hooks/ask.rb].each { |file| expect(required.call(file)).to match_array(code), file }
  end

  it "always picks the profiles spec for any file in a profile's folder, the specs that pin its members for its manifest" do
    profiles = "spec/samagotchi/memory_bundle/shipped_profiles_spec.rb"
    members = %w[spec/update_command_spec.rb spec/chi_bootstrap_spec.rb]
    files.merge!([profiles, *members].to_h { |path| [path, ""] })
    required = ->(file) { paths(pick("lib/samagotchi/bundles/#{file}").ruby.select(&:required)) }

    %w[core dev].each do |name|
      expect(required.call("#{name}/notes.md")).to eq([profiles]), name
      expect(required.call("#{name}/manifest.yml")).to contain_exactly(profiles, *members), name
    end
    expect(required.call("btw/manifest.yml")).to eq([profiles])
  end

  it "always picks the bundle parts CLI spec for chi's plugin code, whose words it pins" do
    files["spec/chi_bundle_parts_cli_spec.rb"] = ""

    picked = pick("lib/samagotchi/plugin/reload_words.rb").ruby.find { |entry| entry.path == "spec/chi_bundle_parts_cli_spec.rb" }

    expect(picked&.required).to be(true)
  end

  it "ranks the changed spec, the named spec, the rules, the other name matches, then the specs naming the class" do
    files["spec/events_drift_spec.rb"] = ""
    result = pick("spec/another_spec.rb", "lib/samagotchi/terminal_ui/attached_loop.rb")

    expect(paths(result.ruby)).to eq(%w[
      spec/another_spec.rb
      spec/terminal_ui/attached_loop_spec.rb
      spec/events_drift_spec.rb
      spec/attached_loop_resume_spec.rb
      spec/web_attached_loop_spec.rb
      spec/other_spec.rb
    ])
    expect(result.ruby.first.reason).to eq("changed")
    expect(result.ruby[2].reason).to start_with("rule: ")
    expect(result.ruby.last.reason).to eq("names AttachedLoop (lib/samagotchi/terminal_ui/attached_loop.rb)")
  end

  it "picks the attached-loop specs and picker spec for extracted loop files" do
    files.merge!("spec/terminal_ui/attached_loop_composer_spec.rb" => "",
                 "spec/terminal_ui/attached_loop_exit_commands_spec.rb" => "",
                 "spec/terminal_ui/attached_loop_join_spec.rb" => "",
                 "spec/terminal_ui/attached_loop_link_spec.rb" => "",
                 "spec/terminal_ui/attached_loop_participants_spec.rb" => "",
                 "spec/terminal_ui/attached_loop_pipe_spec.rb" => "",
                 "spec/terminal_ui/attached_loop_questions_spec.rb" => "",
                 "spec/terminal_ui/attached_loop_queueing_spec.rb" => "",
                 "spec/terminal_ui/attached_loop_remote_spec.rb" => "",
                 "spec/terminal_ui/attached_loop_sending_spec.rb" => "",
                 "spec/affected_specs/picker_spec.rb" => "")
    expected = %w[
      spec/terminal_ui/attached_loop_spec.rb
      spec/terminal_ui/attached_loop_composer_spec.rb
      spec/terminal_ui/attached_loop_exit_commands_spec.rb
      spec/terminal_ui/attached_loop_join_spec.rb
      spec/terminal_ui/attached_loop_link_spec.rb
      spec/terminal_ui/attached_loop_participants_spec.rb
      spec/terminal_ui/attached_loop_pipe_spec.rb
      spec/terminal_ui/attached_loop_questions_spec.rb
      spec/terminal_ui/attached_loop_queueing_spec.rb
      spec/terminal_ui/attached_loop_remote_spec.rb
      spec/terminal_ui/attached_loop_sending_spec.rb
      spec/affected_specs/picker_spec.rb
    ]

    ["lib/samagotchi/terminal_ui/attached_loop/join_header.rb",
     "lib/samagotchi/terminal_ui/join_replay.rb",
     "lib/samagotchi/terminal_ui/own_turns.rb",
     "lib/samagotchi/terminal_ui/exit_lines.rb"].each do |changed|
      result = pick(changed)

      expect(paths(result.ruby)).to eq(expected)
      expect(result.ruby.map(&:reason)).to all(start_with("rule: "))
    end
  end

  it "runs the page tests for the page's files, what they read, and the Bridge's events they play" do
    changed = %w[
      lib/samagotchi/web/public/index.html
      lib/samagotchi/web/public/vendor/lit-html.js
      spec/web/public/exports_baseline.json
      spec/shared/turn_drawings/steer.json
      spec/fixtures/composer_routes.json
      package-lock.json
      lib/samagotchi/steer.rb
      script/release/compat_wire.rb
      lib/samagotchi/bridge.rb
      lib/samagotchi/bridge/turn_routes.rb
      lib/samagotchi/event_fanout.rb
      lib/samagotchi/web/public/stream_handlers.js
    ]

    expect(pick("lib/samagotchi/engine.rb", *changed).page).to eq(changed)
  end

  it "picks top-level specs named after extracted loop subfolders first" do
    files.merge!("lib/samagotchi/terminal_ui/attached_loop/queueing.rb" => "",
                 "lib/samagotchi/terminal_ui/attached_loop/exit_commands.rb" => "",
                 "spec/terminal_ui/attached_loop_queueing_spec.rb" => "",
                 "spec/terminal_ui/attached_loop_exit_commands_spec.rb" => "")

    { "lib/samagotchi/terminal_ui/attached_loop/queueing.rb" => "spec/terminal_ui/attached_loop_queueing_spec.rb",
      "lib/samagotchi/terminal_ui/attached_loop/exit_commands.rb" => "spec/terminal_ui/attached_loop_exit_commands_spec.rb" }.each do |changed, named|
      result = pick(changed)

      expect(paths(result.ruby).first).to eq(named)
      expect(result.ruby.first.reason).to eq("named after #{changed}")
    end
  end

  it "ranks the name matches beside the changed file first, a same-named spec in another folder last" do
    files.merge!("lib/samagotchi/plugin/context.rb" => "", "spec/guardrails/context_spec.rb" => "", "spec/web/context_spec.rb" => "",
                 "spec/samagotchi/plugin/attached_context_spec.rb" => "", "spec/context_note_spec.rb" => "",
                 "spec/plugin_context_x_spec.rb" => "")

    expect(paths(pick("lib/samagotchi/plugin/context.rb").ruby)).to eq(%w[
      spec/plugin_context_x_spec.rb
      spec/samagotchi/plugin/attached_context_spec.rb
      spec/context_note_spec.rb
      spec/guardrails/context_spec.rb
      spec/web/context_spec.rb
    ])
  end

  it "ranks a spec named after several of the changed files first, counting only the matches beside each file" do
    files.merge!("lib/samagotchi/engine.rb" => "", "lib/samagotchi/toolkit.rb" => "", "lib/samagotchi/plugin/context.rb" => "",
                 "spec/engine_aaa_spec.rb" => "", "spec/engine_context_note_spec.rb" => "", "spec/engine_toolkit_spec.rb" => "")
    result = pick("lib/samagotchi/engine.rb", "lib/samagotchi/toolkit.rb", "lib/samagotchi/plugin/context.rb")

    expect(paths(result.ruby)).to eq(%w[spec/engine_toolkit_spec.rb spec/engine_aaa_spec.rb spec/engine_context_note_spec.rb])
    expect(result.ruby.first.reason).to eq("name matches lib/samagotchi/engine.rb (and lib/samagotchi/toolkit.rb)")
    expect(result.unmatched).to eq([])
  end

  it "picks the golden of a changed file's layer after the rules" do
    files.merge!("lib/samagotchi/terminal_ui/status_row.rb" => "", "lib/samagotchi/terminal_ui.rb" => "",
                 "spec/terminal_ui_golden_spec.rb" => "", "spec/events_drift_spec.rb" => "")

    expect(paths(pick("lib/samagotchi/terminal_ui/status_row.rb").ruby)).to eq(%w[spec/events_drift_spec.rb
                                                                                  spec/terminal_ui_golden_spec.rb])
    result = pick("lib/samagotchi/terminal_ui/attached_loop.rb")
    expect(paths(result.ruby).first(3)).to eq(%w[spec/terminal_ui/attached_loop_spec.rb spec/events_drift_spec.rb
                                                 spec/terminal_ui_golden_spec.rb])
    expect(result.ruby[2].reason).to eq("golden of terminal_ui (lib/samagotchi/terminal_ui/attached_loop.rb)")
    expect(paths(pick("lib/samagotchi/terminal_ui.rb").ruby)).to include("spec/terminal_ui_golden_spec.rb")
  end

  it "picks the attached TUI's specs for the turn files outside terminal_ui/ whose words it prints, by a rule" do
    files.merge!("lib/samagotchi/turn_note.rb" => "", "lib/samagotchi/turn_flow.rb" => "",
                 "spec/terminal_ui/event_renderer_spec.rb" => "", "spec/terminal_ui/attached_loop_spec.rb" => "")

    result = pick("lib/samagotchi/turn_note.rb")
    expect(paths(result.ruby)).to eq(%w[spec/terminal_ui/event_renderer_spec.rb spec/terminal_ui/attached_loop_spec.rb])
    expect(result.ruby.first.reason).to start_with("rule: ")
    expect(paths(pick("lib/samagotchi/turn_flow.rb").ruby)).to eq(%w[spec/terminal_ui/event_renderer_spec.rb spec/terminal_ui/attached_loop_spec.rb])
  end

  it "picks the whole-turn goldens for the turn path's files, by a rule" do
    files["spec/engine_turn_golden_spec.rb"] = ""
    %w[lib/samagotchi/kernel_loop.rb lib/samagotchi/tool_runner.rb lib/samagotchi/guardrail_wiring.rb
       lib/samagotchi/llm/chat_loop.rb lib/samagotchi/engine/turn_end.rb].each do |changed|
      files[changed] = ""
      golden = pick(changed).ruby.find { |picked| picked.path == "spec/engine_turn_golden_spec.rb" }

      expect(golden&.reason).to eq("rule: whole-turn goldens: a real Engine#run_turn's requests, events and hook " \
                                   "payloads per wire (#{changed})")
    end
  end

  it "picks the worker specs for a Worker part, by a rule" do
    files["spec/worker_spec.rb"] = ""
    files["lib/samagotchi/worker/leave.rb"] = ""

    picked = pick("lib/samagotchi/worker/leave.rb").ruby.find { |entry| entry.path == "spec/worker_spec.rb" }
    expect(picked&.reason).to start_with("rule: ")
  end

  it "picks the specs of PrivateFiles' callers, which check it through their own errors, by a rule" do
    users = %w[spec/grants_spec.rb spec/web/push/store_spec.rb spec/web/server_spec.rb]
    users.each { |path| files[path] = "" }
    files["lib/samagotchi/private_files.rb"] = "module Samagotchi\n  module PrivateFiles\n  end\nend\n"

    result = pick("lib/samagotchi/private_files.rb")
    expect(paths(result.ruby)).to eq(users)
    expect(result.ruby.map(&:reason)).to all(start_with("rule: "))
  end

  it "picks the bundle-state corpus for the bundle code, chi bundle, the paths and overlays it reads, its fixtures and helpers, by a rule" do
    corpus = %w[spec/samagotchi/memory_bundle/file_state_corpus/cases_spec.rb
                spec/samagotchi/memory_bundle/file_state_corpus/upgrade_spec.rb
                spec/samagotchi/memory_bundle/file_actions_spec.rb]
    corpus.each { |path| files[path] = "" }

    %w[lib/samagotchi/memory_bundle/installer.rb lib/samagotchi/memory_bundle.rb lib/samagotchi/memory_index/updater.rb
       lib/samagotchi/memory_index/nested/size.rb lib/samagotchi/bundle_command.rb
       lib/samagotchi/model_overlay.rb lib/samagotchi/memory_paths.rb spec/fixtures/bundle_states/expect/upgrade.yml
       spec/samagotchi/memory_bundle/file_state_corpus/observe.rb].each do |changed|
      picked = pick(changed).ruby.select { |pick| corpus.include?(pick.path) }

      expect(paths(picked)).to match_array(corpus), changed
      expect(picked.map(&:reason)).to all(eq("rule: pins every bundle file state × command (#{changed})"))
    end
  end

  it "picks a docs-reading spec for its doc, and nothing else for a doc" do
    expect(paths(pick("docs/configuration.md").ruby)).to eq(%w[spec/docs_configuration_spec.rb])
  end

  it "picks the specs that read every spec file, required, for an unrelated spec" do
    readers = %w[spec/compat_spec.rb spec/llm/chat_loop_kernel_stub_gate_spec.rb spec/affected_specs/tree_readers_spec.rb]
    files.merge!(readers.to_h { |path| [path, ""] })

    picked = pick("spec/another_spec.rb").ruby.select { |entry| readers.include?(entry.path) }

    expect(paths(picked)).to match_array(readers)
    expect(picked.map(&:required)).to all(be(true))
  end

  it "picks every spec that reads docs, required, for any doc or AGENTS.md" do
    readers = %w[spec/docs_anchors_spec.rb spec/docs_bundle_authoring_spec.rb spec/samagotchi/plugin/http_echo_bundle_spec.rb]
    files.merge!(readers.to_h { |path| [path, ""] })

    %w[docs/internals/engine.md AGENTS.md].each do |changed|
      picked = pick(changed).ruby

      expect(paths(picked)).to match_array(readers + %w[spec/docs_configuration_spec.rb]), changed
      expect(picked.map(&:required)).to all(be(true))
    end
  end

  it "picks sandbox and plugin-parts specs for steer and speaker changes" do
    integration_specs = %w[spec/samagotchi/testing/sandbox_spec.rb spec/samagotchi/plugin/plugin_parts_spec.rb]
    files.merge!(integration_specs.to_h { |path| [path, ""] })
    files.merge!("spec/steer_spec.rb" => "Steer", "spec/speaker_spec.rb" => "Speaker")

    %w[lib/samagotchi/steer.rb lib/samagotchi/speaker.rb].each do |changed|
      result = pick(changed)
      selected = result.ruby.select { |spec| integration_specs.include?(spec.path) }

      expect(paths(selected)).to eq(integration_specs)
      expect(selected.map(&:reason)).to eq([
        "rule: load budgets: the lib files `require \"samagotchi/testing\"` loads (sandbox_spec), the core files " \
          "load no chi web (core_without_web_spec; a child Ruby, so no map ties it to a lib file) (#{changed})",
        "rule: exercises speaker and steer loading through the test sandbox and plugin parts (#{changed})"
      ])
      expected_unit_spec = changed.end_with?("/steer.rb") ? "spec/steer_spec.rb" : "spec/speaker_spec.rb"
      expect(paths(result.ruby)).to include(expected_unit_spec)
    end
  end

  it "picks the prompt golden when a system bundle memory changes" do
    files["spec/engine_turn_golden_spec.rb"] = ""
    changed = "lib/samagotchi/bundles/system/self_map.md"

    picked = pick(changed).ruby.find { |entry| entry.path == "spec/engine_turn_golden_spec.rb" }

    expect(picked&.reason).to eq("rule: the goldens embed the system memory index, each memory with its byte size " \
                               "(#{changed})")
  end

  it "picks the pages skill spec and prompt golden when the shipped skill changes" do
    expected = %w[spec/pages_skill_spec.rb spec/engine_turn_golden_spec.rb]
    expected.each { |path| files[path] = "" }
    changed = "lib/samagotchi/bundles/system/skill_pages.md"

    result = pick(changed)

    expect(paths(result.ruby)).to eq(expected)
    expect(result.ruby.map(&:reason)).to all(eq("rule: pins the shipped pages skill and its prompt golden (#{changed})"))
  end

  it "picks the effective-model characterization when its metrics source or golden fixtures change" do
    files["spec/engine_effective_model_characterization_spec.rb"] = ""

    ["lib/samagotchi/session_metrics.rb", "spec/fixtures/effective_model/case.json"].each do |changed|
      result = pick(changed)

      expect(paths(result.ruby)).to eq(%w[spec/engine_effective_model_characterization_spec.rb])
      expect(result.ruby.first.reason).to include("effective-model goldens")
    end
  end

  it "picks request-hash goldens when the prompt or tool declarations change" do
    goldens = %w[
      spec/engine_effective_model_characterization_spec.rb
      spec/llm/request_goldens_spec.rb
      spec/prompt_snapshot_spec.rb
      spec/system_prompt_full_spec.rb
    ]
    goldens.each { |path| files[path] = "" }

    ["lib/samagotchi/tool_declarations.rb", "lib/samagotchi/system_prompt.rb"].each do |changed|
      result = pick(changed)

      expect(paths(result.ruby)).to eq(goldens)
      expect(result.ruby.map(&:reason)).to all(eq("rule: hash the request's prompt and tools (#{changed})"))
    end
  end

  it "picks the bundle CLI spec when a shipped bundle manifest changes" do
    files["spec/chi_bundle_cli_spec.rb"] = ""
    result = pick("lib/samagotchi/bundles/core/manifest.yml")

    expect(paths(result.ruby)).to eq(%w[
      spec/samagotchi/memory_bundle/shipped_profiles_spec.rb
      spec/chi_bundle_cli_spec.rb
    ])
    expect(result.ruby.last.reason).to start_with("rule: ")
  end

  it "greps a short class name with its parent" do
    files["lib/samagotchi/report/cli.rb"] = "module Report\n  class CLI\n  end\nend\n"
    files["spec/report_main_spec.rb"] = "Report::CLI"

    expect(paths(pick("lib/samagotchi/report/cli.rb").ruby)).to eq(%w[spec/report_main_spec.rb])
  end

  it "gives a hub a hint instead of its specs" do
    (1..(AffectedSpecs::HUB_SPECS + 1)).each { |i| files["spec/hub#{i}_spec.rb"] = "AttachedLoop" }
    result = pick("lib/samagotchi/terminal_ui/attached_loop.rb")

    expect(paths(result.ruby)).not_to include("spec/other_spec.rb")
    expect(result.hints).to eq(["hub: AttachedLoop (lib/samagotchi/terminal_ui/attached_loop.rb) is named in 43 spec files; the full run covers it"])
  end

  it "runs the page tests for a web file, with the lint and e2e hint" do
    result = pick("lib/samagotchi/web/public/activity.js")

    expect(result.ruby).to eq([])
    expect([result.page, result.unmatched]).to eq([%w[lib/samagotchi/web/public/activity.js], []])
    expect(result.hints).to eq([AffectedSpecs::WEB_JS_HINT])
  end

  it "gives the e2e hint alone for a web change with no frontend module in it" do
    expect(pick("lib/samagotchi/web/app.rb").hints).to eq([AffectedSpecs::WEB_HINT])
    expect(pick("lib/samagotchi/web/public/vendor/lit-html.js").hints).to eq([AffectedSpecs::WEB_HINT])
  end

  it "picks the specs using a changed support file, and a bundle's specs by its name" do
    expect(paths(pick("spec/support/fake_executables.rb").ruby)).to eq(%w[spec/uses_fakes_spec.rb])
    expect(paths(pick("lib/samagotchi/bundles/loop-guard/plugin.rb").ruby)).to eq(%w[spec/samagotchi/plugin/loop_guard_bundle_spec.rb])
  end

  it "picks every bundle's own specs for a change in the test kit or chi's plugin and hook seams, saying why" do
    files.merge!("lib/samagotchi/bundles/loop-guard/spec/loop_guard_spec.rb" => "",
                 "lib/samagotchi/bundles/btw/spec/btw_spec.rb" => "")
    bundle_specs = %w[lib/samagotchi/bundles/btw/spec/btw_spec.rb lib/samagotchi/bundles/loop-guard/spec/loop_guard_spec.rb]
    %w[lib/samagotchi/testing/bundle.rb lib/samagotchi/testing.rb lib/samagotchi/plugin/context.rb
       lib/samagotchi/hooks/loader.rb lib/samagotchi/guardrails/gate.rb].each do |changed|
      picks = pick(changed).ruby.select { |p| p.path.include?("/bundles/") }
      expect(paths(picks)).to match_array(bundle_specs)
      expect(picks.map(&:reason)).to all(eq("rule: the shipped bundles' own specs run on the test kit and chi's plugin " \
                                            "and hook seams (they name neither) (#{changed})"))
    end
    expect(paths(pick("lib/samagotchi/engine.rb").ruby)).not_to include(*bundle_specs)
  end

  it "picks a bundle's own specs for any change in the bundle, its specs' fixtures included" do
    files.merge!("lib/samagotchi/bundles/loop-guard/spec/loop_guard_spec.rb" => "",
                 "lib/samagotchi/bundles/loop-guard/spec/fixtures/cycle.txt" => "",
                 "lib/samagotchi/bundles/btw/spec/btw_spec.rb" => "")
    %w[lib/samagotchi/bundles/loop-guard/plugin.rb lib/samagotchi/bundles/loop-guard/manifest.yml
       lib/samagotchi/bundles/loop-guard/spec/fixtures/cycle.txt].each do |changed|
      picks = pick(changed).ruby
      expect(paths(picks)).to include("lib/samagotchi/bundles/loop-guard/spec/loop_guard_spec.rb")
      expect(paths(picks)).not_to include("lib/samagotchi/bundles/btw/spec/btw_spec.rb")
      expect(picks.find { |p| p.path.include?("loop_guard_spec") }.reason).to eq("the loop-guard bundle's own spec (#{changed})")
    end
  end

  it "picks nothing for a change no spec matches, and names the unmatched code file" do
    result = pick("README.md", "lib/samagotchi/lonely.rb")

    expect([result.ruby, result.page, result.hints]).to eq([[], [], []])
    expect(result.unmatched).to eq(["lib/samagotchi/lonely.rb"])
  end

  it "skips a deleted spec" do
    expect(pick("spec/gone_spec.rb").ruby).to eq([])
  end

  describe "required picks" do
    it "marks the changed specs and an always rule's picks required, an earlier tier's pick of one too" do
      files.merge!("spec/compat_spec.rb" => "", "spec/log_spec.rb" => "", "spec/architecture/class_cycle_spec.rb" => "",
                   "lib/samagotchi/compat.rb" => "module Samagotchi\n  module Compat\n  end\nend\n")
      result = pick("spec/other_spec.rb", "lib/samagotchi/compat.rb")
      required = result.ruby.select(&:required).to_h { |p| [p.path, p.reason] }

      expect(required.keys).to eq(%w[spec/other_spec.rb spec/compat_spec.rb spec/architecture/class_cycle_spec.rb spec/log_spec.rb])
      expect(required["spec/compat_spec.rb"]).to eq("named after lib/samagotchi/compat.rb")
      expect(AffectedSpecs::Pick.new(path: "x", reason: "y").required).to be(false)
    end
  end

  it "says a recording is the check when a file everything depends on changes" do
    expect(pick("Gemfile.lock", "spec/spec_helper.rb").hints).to eq(
      ["everything depends on Gemfile.lock: run `script/spec-map record`",
       "everything depends on spec/spec_helper.rb: run `script/spec-map record`"]
    )
  end

  describe "the callers tier" do
    let(:widget) do
      <<~RUBY
        module Samagotchi
          class Widget
            def initialize(size)
              @size = size
            end

            def resize_all(factor)
              @size *= factor
            end

            def to_s = "widget"

            def pad_cells
              @size + 1
            end
          end
        end
      RUBY
    end

    before do
      files.merge!("lib/samagotchi/widget.rb" => widget, "spec/aaa_spec.rb" => "w.resize_all(2)",
                   "spec/zzz_spec.rb" => "w.resize_all(2); w.resize_all(3)", "spec/strings_spec.rb" => "w.to_s; initialize",
                   "spec/pads_spec.rb" => "w.pad_cells", "spec/samagotchi/widget_spec.rb" => "w.resize_all(1)")
    end

    it "picks the specs naming a method whose body changed, most mentions first, after the name matches" do
      lines["lib/samagotchi/widget.rb"] = [8]
      result = pick("lib/samagotchi/widget.rb")

      expect(paths(result.ruby)).to eq(%w[spec/samagotchi/widget_spec.rb spec/zzz_spec.rb spec/aaa_spec.rb])
      expect(result.ruby[0].reason).to eq("named after lib/samagotchi/widget.rb")
      expect(result.ruby[1].reason).to eq("calls resize_all (lib/samagotchi/widget.rb)")
    end

    it "skips generic names: initialize, to_s, Object's methods, names under 4 characters" do
      lines["lib/samagotchi/widget.rb"] = [3, 4, 11]
      files["spec/strings_spec.rb"] = "w.to_s; initialize; Widget"

      expect(pick("lib/samagotchi/widget.rb").ruby.map(&:reason)).to all(satisfy { |r| !r.start_with?("calls ") })
      expect(%w[dup send hash tap map].map { |name| described_class.new(changed: [], tree: nil).send(:generic_method?, name) })
        .to all(be(true))
    end

    it "skips a role's verb several classes define (report, render, emit), keeps a specific name" do
      files["lib/samagotchi/gauge.rb"] = "class Gauge\n  def report\n    1\n  end\n\n  def report_cells\n    2\n  end\nend\n"
      files["spec/noisy_spec.rb"] = "parent.report; view.render; bus.emit"
      files["spec/cells_spec.rb"] = "g.report_cells"
      lines["lib/samagotchi/gauge.rb"] = [3, 7]

      expect(pick("lib/samagotchi/gauge.rb").ruby.map { |p| [p.path, p.reason] })
        .to eq([["spec/cells_spec.rb", "calls report_cells (lib/samagotchi/gauge.rb)"]])
      expect(%w[report render emit dispatch].map { |name| described_class.new(changed: [], tree: nil).send(:generic_method?, name) })
        .to all(be(true))
    end

    it "counts a pure deletion inside a def as a change to that def" do
      lines["lib/samagotchi/widget.rb"] = [14] # a line deleted after `def pad_cells`

      expect(paths(pick("lib/samagotchi/widget.rb").ruby)).to include("spec/pads_spec.rb")
    end

    it "marks the changed file matched, and keeps a spec's first reason" do
      files.delete("spec/samagotchi/widget_spec.rb")
      expect(pick("lib/samagotchi/widget.rb").unmatched).to eq(["lib/samagotchi/widget.rb"])

      files["spec/both_spec.rb"] = "Widget.new.pad_cells"
      lines["lib/samagotchi/widget.rb"] = [14]
      result = pick("lib/samagotchi/widget.rb")

      expect(result.unmatched).to eq([])
      # both_spec also names Widget (the next tier): the caller reason stays.
      expect(result.ruby.map { |p| [p.path, p.reason] }).to eq([["spec/both_spec.rb", "calls pad_cells (lib/samagotchi/widget.rb)"],
                                                                ["spec/pads_spec.rb", "calls pad_cells (lib/samagotchi/widget.rb)"]])
    end

    # A method name alone is often another class's: SendCommand#deliver's
    # change picked a dozen deliver specs ahead of spec/send_new_spec.rb,
    # which names SendCommand, and the cap cut it.
    it "ranks a spec naming only the method after the specs naming the class" do
      files["spec/class_only_spec.rb"] = "Widget.new"
      files["spec/both_spec.rb"] = "Widget.new.pad_cells"
      lines["lib/samagotchi/widget.rb"] = [14]
      result = pick("lib/samagotchi/widget.rb")

      expect(result.ruby.map { |p| [p.path, p.reason] }.drop(1))
        .to eq([["spec/both_spec.rb", "calls pad_cells (lib/samagotchi/widget.rb)"],
                ["spec/class_only_spec.rb", "names Widget (lib/samagotchi/widget.rb)"],
                ["spec/pads_spec.rb", "calls pad_cells (lib/samagotchi/widget.rb)"]])
    end

    it "keeps the callers' order when the class is a hub (its specs aren't listed)" do
      (1..(AffectedSpecs::HUB_SPECS + 1)).each { |i| files["spec/hub#{i}_spec.rb"] = "Widget" }
      lines["lib/samagotchi/widget.rb"] = [8]
      result = pick("lib/samagotchi/widget.rb")

      expect(paths(result.ruby)).to eq(%w[spec/samagotchi/widget_spec.rb spec/zzz_spec.rb spec/aaa_spec.rb])
      expect(result.hints.grep(/hub: Widget/).size).to eq(1)
    end

    it "gives a method named in more than HUB_SPECS spec files a note (for --why) instead of its specs" do
      (1..(AffectedSpecs::HUB_SPECS + 1)).each { |i| files["spec/hub#{i}_spec.rb"] = "pad_cells" }
      lines["lib/samagotchi/widget.rb"] = [14]
      result = pick("lib/samagotchi/widget.rb")

      expect(paths(result.ruby)).not_to include("spec/pads_spec.rb")
      expect(result.notes).to eq(["hub: method pad_cells (lib/samagotchi/widget.rb) is named in 42 spec files"])
      expect(result.hints.grep(/hub/)).to eq([])
    end

    it "skips the tier with a note when Prism 1.0 isn't there" do
      allow(AffectedSpecs::ChangedDefs).to receive(:available?).and_return(false)
      lines["lib/samagotchi/widget.rb"] = [8]
      result = pick("lib/samagotchi/widget.rb")

      expect(paths(result.ruby)).to eq(%w[spec/samagotchi/widget_spec.rb])
      expect(result.notes).to eq(["callers tier skipped: needs prism >= 1.0"])
    end
  end
end
