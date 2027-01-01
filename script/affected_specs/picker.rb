# frozen_string_literal: true

require_relative "changed_defs"
require_relative "timing_hints"

module AffectedSpecs
  # One spec file picked for a change: its path, why (the changed file and
  # the kind of match), and whether --cap never cuts it (a changed spec, an
  # `always` rule's pick, the spec map's picks).
  Pick = Data.define(:path, :reason, :required) do
    def initialize(path:, reason:, required: false) = super
  end

  # What Picker#pick returns: the Ruby specs, best first and uncapped, the
  # changed files the page tests run for (PAGE_FILES), the hints to print, the changed code files nothing
  # matched and the notes (a skipped tier, a hub method: these three shown
  # only with --why).
  Result = Data.define(:ruby, :page, :hints, :unmatched, :notes)

  # The contract suite: the specs that hold chi's plugin API and the shipped
  # bundles to each other, and the API to its checked-in list
  # (docs/testing.md, The contract suite).
  CONTRACT_SPECS = %w[spec/samagotchi/testing/contract_spec.rb spec/samagotchi/testing/shipped_bundles_spec.rb
                      spec/samagotchi/testing/boundary_spec.rb spec/samagotchi/bundle_command/check_spec.rb
                      spec/samagotchi/plugin/api_surface_spec.rb].freeze

  # The files behind the plugin API (docs/plugins.md, Stable for bundles).
  # By hand, since nothing here loads chi: boundary_spec checks that none is
  # missing. Not version.rb: every release bump touches it.
  API_FILES = %w[lib/samagotchi/plugin/**/* lib/samagotchi/hooks.rb lib/samagotchi/hooks/**/*
                 lib/samagotchi/testing.rb lib/samagotchi/testing/**/*
                 lib/samagotchi/guardrails/gate.rb lib/samagotchi/guardrails/verdict.rb lib/samagotchi/guardrails/context.rb lib/samagotchi/guardrails/targets.rb
                 lib/samagotchi/bundle_manifest.rb lib/samagotchi/bundle_command/api_calls.rb
                 lib/samagotchi/panels.rb lib/samagotchi/message_actions.rb lib/samagotchi/block_renderers.rb
                 lib/samagotchi/bundle_command/runtime.rb lib/samagotchi/this_chi.rb lib/samagotchi/helper_launch.rb
                 lib/samagotchi/session_metrics/cost.rb lib/samagotchi/session_metrics/usage.rb
                 lib/samagotchi/commands/params.rb lib/samagotchi/tools/tool_index.rb lib/samagotchi/tools/execute.rb
                 lib/samagotchi/task_files.rb lib/samagotchi/atomic_file.rb lib/samagotchi/log.rb lib/samagotchi/config.rb
                 lib/samagotchi/git_env.rb lib/samagotchi/cancellation_controller.rb
                 lib/samagotchi/process_group.rb lib/samagotchi/project_env.rb
                 lib/samagotchi/bundle_command/page_calls.rb
                 lib/samagotchi/pages/runner.rb lib/samagotchi/pages/builder.rb lib/samagotchi/pages/runtime.rb
                 lib/samagotchi/session_stats.rb lib/samagotchi/turn_excerpts.rb lib/samagotchi/follow_ups.rb
                 lib/samagotchi/guard_blocks.rb lib/samagotchi/saved_turns.rb lib/samagotchi/saved_calls.rb].freeze

  # Specs that read docs or source as text, or print a file's words through
  # another layer (the attached TUI's), which no name points at: a changed path
  # matching one of +match+ (File.fnmatch, ** spans folders) picks +specs+
  # (globs too, matched against the spec files).
  # Keep it short; a rule earns its place when a full run caught what the
  # names missed. `always: true`: its picks are required (--cap never cuts
  # them, and one an earlier tier picked becomes required): the cheap specs
  # that read every lib file as text, which no recorded run can tie to a
  # change. A spec that reads a whole folder (or a doc) as text must be in
  # an always rule whose match covers it: spec/affected_specs/tree_readers_spec.rb
  # checks (TreeReaders finds them).
  RULES = [
    { match: %w[lib/samagotchi/**/*.rb script/load_check/scan.rb script/partial_use/units.rb],
      specs: %w[spec/architecture/class_cycle_spec.rb], always: true,
      why: "the class cycle ratchet scans every lib file's references (docs/architecture.md, Facts and operations)" },
    { match: %w[lib/samagotchi/**/*.rb],
      specs: %w[spec/samagotchi/testing/sandbox_spec.rb spec/core_without_web_spec.rb], always: true,
      why: "load budgets: the lib files `require \"samagotchi/testing\"` loads (sandbox_spec), the core files load " \
           "no chi web (core_without_web_spec; a child Ruby, so no map ties it to a lib file)" },
    { match: %w[lib/**/*.rb bin/* script/**/*],
      specs: %w[spec/session_stores_spec.rb spec/session_continue_carry_spec.rb spec/compat_spec.rb spec/session_transition_lock_spec.rb
                spec/session_lifecycle_writers_spec.rb spec/log_spec.rb spec/events_drift_spec.rb
                spec/participants_core_files_spec.rb spec/web/participant_view_spec.rb
                spec/bridge/turn_state_calls_spec.rb], always: true,
      why: "reads every lib file as text (stores and continue carry, compat shims, transition locks, " \
           "lifecycle writers, Log tags, events)" },
    { match: %w[lib/**/*.rb lib/**/*.js lib/**/*.css lib/**/*.html lib/**/*.swift lib/**/*.erb bin/chi
                lib/samagotchi/bundles/*/manifest.yml],
      specs: %w[spec/core_names_no_bundle_spec.rb], always: true,
      why: "reads core's code, the page's and the desktop helper's too, for a shipped bundle's name (under 1 s)" },
    { match: %w[lib/samagotchi/**/*.rb],
      specs: %w[spec/require_cycle_spec.rb], always: true,
      why: "reads every lib file for `autoload :SessionManager` and loads each one found in a child Ruby (about 10 s)" },
    { match: %w[lib/samagotchi/web/**/*.rb],
      specs: %w[spec/web/no_body_params_spec.rb], always: true,
      why: "reads every chi web file for a request body read" },
    { match: %w[spec/**/*.rb lib/samagotchi/bundles/*/spec/**/*.rb script/affected_specs/picker.rb
                script/affected_specs/tree_readers.rb],
      specs: %w[spec/compat_spec.rb spec/llm/chat_loop_kernel_stub_gate_spec.rb spec/affected_specs/tree_readers_spec.rb],
      always: true,
      why: "reads every spec file as text (compat shims, ChatLoop's kernel stubs, the specs that read the tree vs RULES)" },
    { match: %w[lib/samagotchi/bundles/**/* spec/e2e/support/bundles/**/*],
      specs: %w[spec/release/release_tools_spec.rb], always: true,
      why: "hashes every shipped and e2e bundle file against its manifest's sha256 lines (about 6 s)" },
    { match: %w[bundles.lock.yml lib/samagotchi/bundles/**/*],
      specs: %w[spec/release/bundle_lock_spec.rb], always: true,
      why: "checks every copy of a bundle from its own repo against its pin in bundles.lock.yml" },
    { match: [*API_FILES, "lib/samagotchi/bundles/**/*", "script/affected_specs/picker.rb",
              "docs/hooks.md", "spec/fixtures/plugin_api_surface.txt"],
      specs: CONTRACT_SPECS, always: true,
      why: "the contract suite: the plugin API, its checked-in list, the test kit and every shipped bundle against each " \
           "other, API_FILES too (about 10 s)" },
    { match: %w[lib/samagotchi/bundles/*/manifest.yml],
      specs: %w[spec/samagotchi/bundle_manifest_spec.rb spec/samagotchi/memory_bundle/shipped_profiles_spec.rb
                spec/samagotchi/memory_bundle/shipped_update_spec.rb spec/chi_bundle_cli_spec.rb], always: true,
      why: "reads every shipped manifest: the guards, the profiles, the lists of bundles not installed (about 4 s)" },
    { match: %w[lib/samagotchi/bundles/core/**/* lib/samagotchi/bundles/dev/**/*],
      specs: %w[spec/samagotchi/memory_bundle/shipped_profiles_spec.rb], always: true,
      why: "checks that a profile's folder holds its manifest.yml alone (under 1 s)" },
    { match: %w[lib/samagotchi/bundles/core/manifest.yml lib/samagotchi/bundles/dev/manifest.yml],
      specs: %w[spec/update_command_spec.rb spec/chi_bootstrap_spec.rb], always: true,
      why: "pins the profiles' member lists in what chi update and chi bootstrap print" },
    { match: %w[lib/samagotchi/bundles/*/manifest.yml lib/samagotchi/bundles/**/*.rb],
      specs: %w[spec/samagotchi/bundles_on_demand_spec.rb spec/samagotchi/bundle_settings_check_spec.rb
                spec/samagotchi/testing/bundle_worktrees_spec.rb], always: true,
      why: "reads every shipped bundle's code: which always load, the settings and the data dir they use (about 2 s)" },
    { match: %w[lib/samagotchi/plugin/**/*],
      specs: %w[spec/chi_bundle_parts_cli_spec.rb], always: true,
      why: "pins the reload words chi bundle prints, constants no map sees (under 1 s)" },
    { match: %w[docs/**/*.md AGENTS.md lib/samagotchi/bundles/system/self_map.md lib/samagotchi/guardrails/verdict.rb],
      specs: %w[spec/docs_*_spec.rb spec/samagotchi/bundle_command/page_calls_spec.rb
                spec/samagotchi/plugin/http_echo_bundle_spec.rb
                spec/samagotchi/plugin/sign_in_echo_bundle_spec.rb spec/samagotchi/plugin/todo_panel_bundle_spec.rb],
      always: true,
      why: "reads docs as text (anchors, lengths, settings, rules lists, the code a doc shows whole)" },
    { match: %w[docs/sso.md],
      specs: %w[lib/samagotchi/bundles/knowledge/spec/tools_spec.rb], always: true,
      why: "the knowledge bundle's tool spec indexes and reads the tracked SSO fixture document" },
    { match: %w[script/spec_map/** script/spec-map],
      specs: %w[spec/spec_map/cli_spec.rb spec/spec_map/map_spec.rb spec/spec_map/recorder_spec.rb],
      why: "the spec-map scripts drive the CLI, map and recorder specs" },
    { match: %w[docs/configuration.md lib/samagotchi/config.rb],
      specs: %w[spec/docs_configuration_spec.rb], why: "reads docs/configuration.md against Config::ENTRIES" },
    { match: %w[docs/thin-clients.md script/phone-shortcut script/phone_shortcut/**/*.rb],
      specs: %w[spec/script/phone_shortcut_spec.rb], always: true,
      why: "reads the recipe in docs/thin-clients.md against the phone Shortcut's steps" },
    { match: %w[docs/hooks.md lib/samagotchi/tools/builtin_calls.rb],
      specs: %w[spec/docs_hooks_call_fields_spec.rb], why: "reads docs/hooks.md against Tools::BuiltinCalls" },
    { match: %w[spec/web/public/**/*.js script/affected_specs/picker.rb],
      specs: %w[spec/affected_specs/page_files_spec.rb], always: true,
      why: "reads every page test for the files it reads vs PAGE_FILES (under 1 s)" },
    { match: %w[lib/samagotchi/terminal_ui/attached_loop/** lib/samagotchi/terminal_ui/join_replay.rb
                lib/samagotchi/terminal_ui/own_turns.rb
                lib/samagotchi/terminal_ui/exit_lines.rb],
      specs: %w[spec/terminal_ui/attached_loop_spec.rb spec/terminal_ui/attached_loop*_spec.rb
                spec/affected_specs/picker_spec.rb],
      why: "attached-loop collaborators, exercised through the attached loop and picker" },
    { match: %w[lib/samagotchi/events.rb lib/samagotchi/web/public/stream_handlers.js lib/samagotchi/web/public/turn_events.js
                lib/samagotchi/terminal_ui/attached_loop.rb lib/samagotchi/bridge/turn_accumulator.rb],
      specs: %w[spec/events_drift_spec.rb], why: "reads the event handlers' sources against Events" },
    { match: %w[lib/samagotchi/log_line.rb],
      specs: %w[spec/log_spec.rb], why: "checks every Log tag in lib/ against LogLine::TAGS" },
    { match: %w[lib/samagotchi/**/steer.rb lib/samagotchi/**/speaker.rb],
      specs: %w[spec/samagotchi/testing/sandbox_spec.rb spec/samagotchi/plugin/plugin_parts_spec.rb],
      why: "exercises speaker and steer loading through the test sandbox and plugin parts" },
    { match: %w[lib/samagotchi/bundles/system/memory_guide.md],
      specs: %w[spec/tool_declarations_spec.rb], why: "reads the memory guide" },
    { match: %w[lib/samagotchi/bundles/system/skill_pages.md],
      specs: %w[spec/pages_skill_spec.rb spec/engine_turn_golden_spec.rb],
      why: "pins the shipped pages skill and its prompt golden" },
    { match: %w[lib/samagotchi/bundles/system/*.md],
      specs: %w[spec/engine_turn_golden_spec.rb],
      why: "the goldens embed the system memory index, each memory with its byte size" },
    { match: %w[lib/samagotchi/bundles/guardrails/**/*],
      specs: %w[spec/guardrails/shipped_bundle_spec.rb spec/guardrails/approvals_spec.rb], why: "reads the shipped guardrails bundle" },
    { match: %w[lib/samagotchi/session_metrics.rb spec/fixtures/effective_model/**/*],
      specs: %w[spec/engine_effective_model_characterization_spec.rb], why: "pins effective-model goldens" },
    { match: %w[lib/samagotchi/tool_declarations.rb lib/samagotchi/system_prompt.rb],
      specs: %w[spec/engine_effective_model_characterization_spec.rb spec/llm/request_goldens_spec.rb
                spec/prompt_snapshot_spec.rb spec/system_prompt_full_spec.rb],
      why: "hash the request's prompt and tools" },
    { match: %w[lib/samagotchi/engine.rb lib/samagotchi/engine/*.rb lib/samagotchi/kernel_loop.rb lib/samagotchi/llm/chat_loop.rb
                lib/samagotchi/llm/native_backend.rb lib/samagotchi/tool_runner.rb lib/samagotchi/tool_response.rb
                lib/samagotchi/guardrails/gate.rb lib/samagotchi/guardrail_wiring.rb lib/samagotchi/system_prompt.rb
                lib/samagotchi/tool_declarations.rb lib/samagotchi/tools/registry.rb lib/samagotchi/turn_context.rb
                lib/samagotchi/turn_state.rb lib/samagotchi/turn_stages/*.rb lib/samagotchi/tool_host.rb
                lib/samagotchi/reprefill_meter.rb],
      specs: %w[spec/engine_turn_golden_spec.rb],
      why: "whole-turn goldens: a real Engine#run_turn's requests, events and hook payloads per wire" },
    { match: %w[lib/samagotchi/kernel_loop.rb lib/samagotchi/llm/chat_loop.rb lib/samagotchi/tool_runner.rb
                lib/samagotchi/tool_host.rb lib/samagotchi/reprefill_meter.rb lib/samagotchi/tool_output_cut.rb
                lib/samagotchi/llm_context_apply.rb lib/samagotchi/llm_context_view.rb lib/samagotchi/engine.rb
                lib/samagotchi/engine/models.rb lib/samagotchi/engine/messages.rb spec/llm/chat_loop_spec.rb
                spec/llm_context_view_spec.rb spec/support/test_kernel.rb],
      specs: %w[spec/tool_host_characterization_spec.rb spec/llm/chat_loop_kernel_contract_spec.rb
                spec/llm/chat_loop_kernel_stub_gate_spec.rb],
      why: "what both loops share through one Engine, ChatLoop's reach into the kernel and its specs' kernel stubs" },
    { match: %w[lib/samagotchi/turn_context.rb lib/samagotchi/turn_state.rb lib/samagotchi/event_fanout.rb
                lib/samagotchi/engine/participants.rb lib/samagotchi/engine/side_requests.rb lib/samagotchi/engine/messages.rb],
      specs: %w[spec/turn_context_readers_spec.rb],
      why: "the Engine's cross-thread readers of the published TurnContext" },
    { match: %w[lib/samagotchi/event_fanout.rb],
      specs: %w[spec/engine_stream_hooks_spec.rb spec/engine_event_routes_characterization_spec.rb spec/engine_working_set_spec.rb],
      why: "Engine's event fanout, tested through the Engine" },
    { match: %w[lib/samagotchi/engine_snapshots.rb],
      specs: %w[spec/engine_effective_model_characterization_spec.rb spec/engine_session_thinking_spec.rb
                spec/engine_question_spec.rb spec/chi_sessions_stats_spec.rb],
      why: "Engine's /stats and session state snapshots, tested through the Engine" },
    { match: %w[lib/samagotchi/model_binding.rb],
      specs: %w[spec/engine_profile_resolution_spec.rb spec/engine_effective_model_characterization_spec.rb
                spec/engine_run_turn_seam_spec.rb],
      why: "Engine's model choice and profile, tested through the Engine" },
    { match: %w[lib/samagotchi/engine/*.rb],
      specs: %w[spec/engine_spec.rb spec/engine_*_spec.rb], why: "Engine's parts (engine/*.rb), tested through the Engine" },
    { match: %w[lib/samagotchi/turn_stages/*.rb lib/samagotchi/engine.rb lib/samagotchi/engine/*.rb
                lib/samagotchi/objectives_audit.rb lib/samagotchi/system_one/recorder.rb],
      specs: %w[spec/toolkit_suggest_engine_spec.rb spec/toolkit_suggest_on_spec.rb spec/context_judge_engine_spec.rb
                spec/samagotchi/plugin/judgments_engine_spec.rb spec/turn_stages_wiring_spec.rb
                spec/turn_stages/constructor_contract_spec.rb],
      why: "the turn stages (TurnStages), tested through the Engine's turn" },
    { match: %w[lib/samagotchi/turn_endings.rb],
      specs: %w[spec/engine_turn_endings_spec.rb spec/engine_ctrl_c_progress_spec.rb spec/engine_empty_answer_retry_spec.rb],
      why: "Engine's turn endings, tested through the Engine" },
    { match: %w[lib/samagotchi/session_manager.rb lib/samagotchi/session_manager/*.rb],
      specs: %w[spec/session_manager/*_spec.rb spec/worker_contract_spec.rb spec/require_cycle_spec.rb],
      why: "SessionManager's parts, tested through the facade" },
    { match: %w[lib/samagotchi/worker/*.rb],
      specs: %w[spec/worker_spec.rb spec/worker_*_spec.rb spec/web/app_session_settings_characterization_spec.rb spec/require_cycle_spec.rb],
      why: "Worker's parts (worker/*.rb), tested through the Worker" },
    { match: %w[samagotchi.gemspec],
      specs: %w[spec/gem_contents_spec.rb], why: "builds the gem and lists its files" },
    { match: %w[bin/chi],
      specs: %w[spec/cli_parsing_spec.rb spec/chi_help_spec.rb], why: "runs bin/chi" },
    { match: %w[lib/samagotchi/testing.rb lib/samagotchi/testing/**/* lib/samagotchi/plugin/**/* lib/samagotchi/hooks.rb
                lib/samagotchi/hooks/**/* lib/samagotchi/guardrails/gate.rb],
      specs: %w[lib/samagotchi/bundles/*/spec/**/*_spec.rb],
      why: "the shipped bundles' own specs run on the test kit and chi's plugin and hook seams (they name neither)" },
    { match: %w[lib/samagotchi/private_files.rb],
      specs: %w[spec/grants_spec.rb spec/web/push/store_spec.rb spec/web/server_spec.rb],
      why: "PrivateFiles, checked through Grants', the push store's and chi web's refusals (none names it)" },
    { match: %w[lib/samagotchi/turn_flow.rb lib/samagotchi/turn_note.rb],
      specs: %w[spec/terminal_ui/event_renderer_spec.rb spec/terminal_ui/attached_loop_spec.rb],
      why: "the attached TUI prints their turn-end and continue words" },
    { match: %w[lib/samagotchi/memory_bundle.rb lib/samagotchi/memory_bundle/**/*.rb lib/samagotchi/memory_index/**/*.rb
                lib/samagotchi/bundle_command.rb lib/samagotchi/installed_bundles.rb lib/samagotchi/installed_bundles/**/*.rb
                lib/samagotchi/bundle_manifest.rb
                lib/samagotchi/model_overlay.rb lib/samagotchi/memory_paths.rb spec/fixtures/bundle_states/**/*
                spec/samagotchi/memory_bundle/file_state_corpus/*.rb],
      specs: %w[spec/samagotchi/memory_bundle/file_state_corpus/*_spec.rb spec/samagotchi/memory_bundle/file_state_spec.rb
                spec/samagotchi/memory_bundle/file_actions_spec.rb],
      why: "pins every bundle file state × command" }
  ].freeze

  # A change to one of these runs the page tests, all of them (`npm test`,
  # 15 s): the page's own files, and what page tests read
  # (spec/affected_specs/page_files_spec.rb finds a file missing here). The
  # Bridge's files are here for compat_wire_parity.test.js, which plays their
  # recorded events through the page's handlers.
  PAGE_FILES = %w[lib/samagotchi/web/public/**/* spec/web/public/**/* spec/shared/**/* spec/fixtures/**/*
                  spec/e2e/support/env.js eslint.config.js package.json package-lock.json
                  lib/samagotchi/peer_note.rb lib/samagotchi/speaker.rb lib/samagotchi/steer.rb
                  script/release/compat_wire.rb lib/samagotchi/bridge.rb lib/samagotchi/bridge/**/*.rb
                  lib/samagotchi/event_fanout.rb].freeze

  # A constant named in more spec files than this is a hub: listing them
  # helps no one, the full run covers it.
  HUB_SPECS = 40

  # Method names too common to say who calls a changed method: a spec
  # naming one names something else. Most are a role's verb or noun that
  # several lib/ classes define (report, render, emit…). Names under
  # MIN_CALLER_NAME characters and the methods every Object or Enumerable
  # has are skipped too.
  GENERIC_METHODS = %w[initialize call to_s to_h to_a inspect run read write path name pick parse check start stop
                       fetch value result report render emit dispatch handle process build apply update load save
                       close wait list show format summary label text message line status kind state error source
                       entry entries register resolve normalize install remove reset refresh record count note
                       notify fire tick post request answer finish feed attach cancel push drop take keep merge split
                       generate delete create append scan store commit complete open flush wrap watch].freeze
  MIN_CALLER_NAME = 4
  # At most this many changed method names go to the callers grep.
  MAX_CALLER_NAMES = 12

  # Files every spec depends on: no pick says enough, a recording does.
  EVERYTHING = %w[Gemfile Gemfile.lock samagotchi.gemspec spec/spec_helper.rb .rspec .rspec_parallel].freeze

  WEB_HINT = "web changed: also run npm run e2e before handing over"
  # A frontend module changed: the lint catches a dropped import before e2e does.
  WEB_JS_HINT = "web frontend changed: also run npm run lint and npm run e2e before handing over"

  # Maps changed paths to the spec files a builder should run, in rank
  # order: (1) changed specs, (2) specs named after a changed file,
  # (3) RULES and the goldens of a changed file's layer, (4) weaker name matches (a spec matching more of the changed
  # files first, then one beside the file, see #place), (5) specs naming a
  # method the change touches and the file's class (#add_callers, Prism
  # 1.0+), (6) specs naming the changed file's main constant, (5b) specs
  # naming only such a method. +tree+ answers spec_files,
  # read(path), mentions(word, paths, word:) (spec path => count),
  # mentions_each(words, paths) (word => { spec path => count }),
  # changed_lines(path) and added_lines(path) (TimingHints).
  class Picker
    # The kind of name match a spec in the changed file's mirrored folder is.
    FOLDER = 2

    # A Ruby code file: bin/chi, lib/ and script/ .rb files, and script/
    # files without an extension (a non-Ruby one has no methods in the spec map).
    def self.ruby_code?(path)
      return true if path == "bin/chi"
      return false unless path.start_with?("lib/", "script/")

      path.end_with?(".rb") || (path.start_with?("script/") && File.extname(path).empty?)
    end

    # Whether the page tests run for a change to +path+.
    def self.page_file?(path) = PAGE_FILES.any? { |glob| File.fnmatch?(glob, path, File::FNM_PATHNAME) }

    def initialize(changed:, tree:)
      @changed = changed.uniq
      @tree = tree
    end

    def pick
      @ruby = {}
      @hints = []
      @unmatched = []
      @notes = []
      @changed.each { |path| add_changed(path) }
      code_files.each { |path| add_strong(path) }
      @changed.each { |path| add_bundle_specs(path) }
      @changed.each { |path| add_rules(path) } # rubocop:disable Style/CombinableLoops -- a tier after the bundle specs
      code_files.each { |path| add_golden(path) }
      # One tier after the other: every golden before any weak name match,
      # every weak name match before any grep hit.
      code_files.each { |path| add_weak(path) } # rubocop:disable Style/CombinableLoops
      add_name_matches
      callers = caller_hits
      add_callers(callers, of_constant: true)
      code_files.each { |path| add_mentions(path) }
      add_callers(callers, of_constant: false)
      page = @changed.select { |path| self.class.page_file?(path) }
      @unmatched = code_files.reject { |path| matched?(path) || page.include?(path) }
      @hints << web_hint if @changed.any? { |path| web?(path) }
      @changed.each { |path| @hints << "everything depends on #{path}: run `script/spec-map record`" if EVERYTHING.include?(path) }
      @hints.concat(TimingHints.new(changed: @changed, tree: @tree).hints)
      Result.new(ruby: @ruby.values, page: page, hints: @hints.uniq, unmatched: @unmatched, notes: @notes)
    end

    private

    def spec_files = @spec_files ||= @tree.spec_files.sort
    def spec_set = @spec_set ||= spec_files.to_h { |path| [path, true] }

    # Changed files a spec could be named after: Ruby code, spec support
    # files and the shared/fixture data specs read.
    def code_files
      @code_files ||= @changed.select { |path| ruby_code?(path) || path.start_with?("spec/support/", "spec/shared/", "spec/fixtures/") }
    end

    def ruby_code?(path) = self.class.ruby_code?(path)

    def web_js?(path) = path.start_with?("lib/samagotchi/web/public/") && path.end_with?(".js") && !path.include?("/vendor/")
    def web?(path) = path.start_with?("lib/samagotchi/web/", "lib/samagotchi/web.rb", "spec/web/public/", "spec/e2e/")
    def web_hint = @changed.any? { |path| web_js?(path) } ? WEB_JS_HINT : WEB_HINT

    # The first reason stays; +required+ makes a pick required, an earlier
    # one too.
    def add(path, reason, from, required: false)
      return unless path

      (@matched ||= {})[from] = true
      if @ruby.key?(path)
        @ruby[path] = @ruby[path].with(required: true) if required
      else
        @ruby[path] = Pick.new(path: path, reason: reason, required: required)
      end
    end

    def matched?(path) = @matched&.key?(path)

    # 1: a changed spec runs first.
    def add_changed(path)
      add(path, "changed", path, required: true) if spec_set.key?(path)
    end

    # 2: the spec at the mirrored path, or at the top named after the
    # folders and file (terminal_ui/foo.rb -> terminal_ui_foo_spec.rb).
    def add_strong(path)
      return if bundle?(path) || !ruby_code?(path)

      parts = name_parts(path)
      rel = parts.join("/")
      candidates = ["spec/#{rel}_spec.rb", "spec/samagotchi/#{rel}_spec.rb", "spec/script/#{parts.last}_spec.rb"]
      if parts.size >= 3
        subfolder = (parts[0...-2] + [parts[-2..].join("_")]).join("/")
        candidates.unshift("spec/#{subfolder}_spec.rb")
      end
      candidates += parts.each_index.map { |i| "spec/#{parts[i..].join("_")}_spec.rb" }
      candidates.each { |spec| add(spec, "named after #{path}", path) if spec_set.key?(spec) }
    end

    # 2: any file of a shipped bundle (its plugin, hooks, memories,
    # manifest, its specs' fixtures) picks the bundle's own specs.
    def add_bundle_specs(path)
      bundle = path[%r{\Alib/samagotchi/bundles/([^/]+)/}, 1] or return
      dir = "lib/samagotchi/bundles/#{bundle}/spec/"
      spec_files.each { |spec| add(spec, "the #{bundle} bundle's own spec (#{path})", path) if spec.start_with?(dir) }
    end

    # 3: RULES.
    def add_rules(path)
      RULES.each do |rule|
        next unless rule[:match].any? { |glob| File.fnmatch?(glob, path, File::FNM_PATHNAME) }

        Array(rule[:specs]).each do |pattern|
          spec_files.each do |spec|
            next unless File.fnmatch?(pattern, spec, File::FNM_PATHNAME)

            add(spec, "rule: #{rule[:why]} (#{path})", path, required: rule[:always] == true)
          end
        end
      end
    end

    # 3, after the rules: a golden spec renders a whole layer, so any file
    # in its folder picks it (terminal_ui.rb, terminal_ui/status_row.rb ->
    # spec/terminal_ui_golden_spec.rb); no name points at it otherwise.
    def add_golden(path)
      return if bundle?(path) || !ruby_code?(path) || path.start_with?("script/")

      parts = name_parts(path)
      parts.each_index do |i|
        layer = parts[0..i].join("_")
        spec = "spec/#{layer}_golden_spec.rb"
        add(spec, "golden of #{layer} (#{path})", path) if spec_set.key?(spec)
      end
    end

    # 4: a bundle's specs by its name; a spec naming a support or data file; a dev script's spec
    # folder. A code file's name matches are #add_name_matches.
    def add_weak(path)
      if path.start_with?("spec/support/", "spec/shared/", "spec/fixtures/")
        add_data_users(path)
        return
      end
      return unless ruby_code?(path) || bundle?(path)

      if bundle?(path)
        bundle = path.split("/")[3].tr("-", "_").split("_")
        spec_files.each { |spec| add(spec, "names bundle #{path.split("/")[3]}", path) if contains?(tokens(spec), bundle) }
        return
      end
      return unless path.start_with?("script/")

      # A dev script's specs live in a folder named after it.
      dir = "spec/#{name_parts(path).first}/"
      spec_files.each { |spec| add(spec, "in spec folder of #{path}", path) if spec.start_with?(dir) }
    end

    # 4, for the code files: the same file name anywhere, a spec whose name
    # starts with or contains it (foo_bar.rb -> foo_bar_x_spec.rb,
    # x_foo_bar_spec.rb), the specs in the file's mirrored folder. Ranked
    # over all the changed files at once: a spec that matches more of them
    # first (engine.rb + toolkit.rb -> engine_toolkit_spec.rb), then by
    # #place, then by the kind of match, then in the changed files' order.
    def add_name_matches
      found = Hash.new { |hash, spec| hash[spec] = [] }
      code_files.each_with_index do |path, index|
        next unless ruby_code?(path) && !bundle?(path) && !path.start_with?("script/")

        name_candidates(path).each { |spec, kind| found[spec] << [path, place(spec, path), kind, index] }
      end
      ranked = found.map do |spec, hits|
        hits = hits.uniq(&:first)
        # A match counts toward "more of the changed files" only beside the
        # file: plugin/context.rb's name in engine_context_note_spec.rb is
        # another context.
        near = hits.count { |path, place, *| place.zero? || (place == 1 && name_parts(path).size == 1) }
        [near, hits.min_by { |hit| hit.drop(1) }, hits, spec]
      end
      ranked.sort_by { |size, best, _, spec| [-size, *best.drop(1), spec] }.each do |_, best, hits, spec|
        reason = best[2] == FOLDER ? "in spec folder of #{best[0]}" : "name matches #{best[0]}"
        others = hits.map(&:first) - [best[0]]
        reason += " (and #{others.join(", ")})" if others.any?
        add(spec, reason, best[0])
        others.each { |path| (@matched ||= {})[path] = true }
      end
    end

    # { spec => kind } for a code file's name: 0 the same name, 1 a name
    # starting with it, FOLDER a spec in the file's mirrored folder, 3 a
    # name containing it.
    def name_candidates(path)
      parts = name_parts(path)
      base = parts.last.split("_")
      dir = "spec/#{parts.join("/")}/"
      spec_files.each_with_object({}) do |spec, kinds|
        t = tokens(spec)
        kind = if t == base then 0
               elsif t.first(base.size) == base then 1
               elsif spec.start_with?(dir) then FOLDER
               elsif contains?(t, base) then 3
               end
        kinds[spec] = kind if kind
      end
    end

    # How near +spec+ sits to the changed file: 0 beside it (its mirrored
    # folder, spec/ or spec/samagotchi/, or a top-level spec named with
    # that folder: plugin/context.rb -> spec/samagotchi/plugin/,
    # spec/plugin_context_x_spec.rb), 1 a top-level spec, 2 a spec in
    # another folder (spec/guardrails/context_spec.rb for plugin/context.rb:
    # another file of that name).
    def place(spec, path)
      parts = name_parts(path)
      dirs = parts[0...-1]
      folder = spec_folder(spec)
      if folder.any?
        beside = (dirs.any? && folder.first(dirs.size) == dirs) || folder.first(parts.size) == parts
        return beside ? 0 : 2
      end
      prefix = dirs.join("_").split("_")
      dirs.any? && tokens(spec).first(prefix.size) == prefix ? 0 : 1
    end

    # spec/samagotchi/plugin/x_spec.rb -> ["plugin"]; spec/x_spec.rb -> [].
    def spec_folder(spec) = spec.delete_prefix("spec/").delete_prefix("samagotchi/").split("/")[0...-1]

    def add_data_users(path)
      key = if path.start_with?("spec/support/")
              "support/#{File.basename(path, ".rb")}"
            elsif path.start_with?("spec/fixtures/")
              path.split("/")[2].sub(/\.[^.]+\z/, "")
            else
              File.basename(path)
            end
      @tree.mentions(key, spec_files).keys.sort.each { |spec| add(spec, "uses #{path}", path) unless spec == path }
    end

    # 5: specs naming a method the change touches (the innermost def around
    # a changed line), for every changed Ruby code file outside the bundles
    # at once: one grep for up to MAX_CALLER_NAMES names, the first files'
    # first. Per name, most mentions first; a name in more than HUB_SPECS
    # spec files gets a note instead (--why: a method hub is common, a
    # constant hub's hint is not). Generic names (#generic_method?) skip.
    # A spec that also names the file's class (#constant_hits) goes before
    # tier 6; one naming only the method comes after it: a method name alone
    # is often another class's (SendCommand#deliver vs a deliver in
    # another spec), and those crowded the class's own specs past the cap.
    def add_callers(hits, of_constant:)
      hits.each do |spec, name, path|
        next unless constant_hits(path).key?(spec) == of_constant

        add(spec, "calls #{name} (#{path})", path)
      end
    end

    # [[spec, method name, changed path]] for tier 5, in its order.
    def caller_hits
      files = code_files.select { |path| ruby_code?(path) && !bundle?(path) }
      return [] if files.empty?

      unless ChangedDefs.available?
        @notes << "callers tier skipped: needs prism >= #{ChangedDefs::MIN_PRISM}"
        return []
      end

      wanted = files.flat_map do |path|
        lines = @tree.changed_lines(path)
        next [] if lines.empty?

        ChangedDefs.names(source(path).to_s, lines).reject { |name| generic_method?(name) }.map { |name| [name, path] }
      end
      wanted = wanted.uniq(&:first).first(MAX_CALLER_NAMES)
      return [] if wanted.empty?

      hits = @tree.mentions_each(wanted.map(&:first), spec_files)
      wanted.flat_map do |name, path|
        specs = hits.fetch(name, {})
        if specs.size > HUB_SPECS
          @notes << "hub: method #{name} (#{path}) is named in #{specs.size} spec files"
          next []
        end
        specs.sort_by { |spec, count| [-count, spec] }.map { |spec, _| [spec, name, path] }
      end
    end

    def generic_method?(name)
      name.size < MIN_CALLER_NAME || GENERIC_METHODS.include?(name) ||
        Object.method_defined?(name) || Object.private_method_defined?(name) || Enumerable.method_defined?(name)
    end

    def source(path) = (@sources ||= {}).fetch(path) { @sources[path] = @tree.read(path) }

    # 6: specs naming the file's main constant, most mentions first; a
    # constant in more than HUB_SPECS spec files gets a hint instead.
    def add_mentions(path)
      constant, hits = constant_mentions(path)
      return unless constant

      if hits.size > HUB_SPECS
        @hints << "hub: #{constant} (#{path}) is named in #{hits.size} spec files; the full run covers it"
        return
      end
      hits.sort_by { |spec, count| [-count, spec] }.each { |spec, _| add(spec, "names #{constant} (#{path})", path) }
    end

    # The specs tier 6 picks for +path+: { spec => count }, {} for a hub.
    def constant_hits(path)
      _, hits = constant_mentions(path)
      hits.size > HUB_SPECS ? {} : hits
    end

    # [constant, { spec => count }] for +path+'s main constant, [nil, {}]
    # when it has none (one grep per file).
    def constant_mentions(path)
      (@constant_mentions ||= {}).fetch(path) do
        constant = main_constant(path) if ruby_code?(path) && !bundle?(path)
        @constant_mentions[path] = [constant, constant ? @tree.mentions(constant, spec_files, word: true) : {}]
      end
    end

    # The class or module the file is named after (foo_bar.rb -> FooBar,
    # also LLM/UI spellings), read from the file. A short name (CLI, Log)
    # comes with its parent (AffectedSpecs::CLI), or it names half the suite.
    def main_constant(path)
      text = source(path)
      return unless text

      want = File.basename(path, ".rb").delete("_-").downcase
      stack = []
      text.each_line do |line|
        next unless (m = line.match(/^(\s*)(?:class|module)\s+((?:\w+::)*\w+)/))

        stack.pop while stack.any? && stack.last[0] >= m[1].size
        stack << [m[1].size, m[2]]
        next unless m[2].split("::").last.downcase == want

        name = m[2].split("::").last
        return name if name.size >= 5

        parent = m[2].include?("::") ? m[2].split("::")[-2] : stack[-2]&.last&.split("::")&.last
        return parent && parent != "Samagotchi" ? "#{parent}::#{name}" : name
      end
      nil
    end

    def bundle?(path) = path.start_with?("lib/samagotchi/bundles/")

    # lib/samagotchi/a/b.rb -> ["a", "b"]; script/x-y -> ["x_y"].
    def name_parts(path)
      rel = path.delete_prefix("lib/samagotchi/").sub(%r{\A(lib|script|bin)/}, "").delete_suffix(".rb")
      rel.tr("-", "_").split("/")
    end

    def tokens(spec) = File.basename(spec, "_spec.rb").split("_")

    def contains?(haystack, needle)
      return false if needle.empty? || needle.size > haystack.size

      (0..(haystack.size - needle.size)).any? { |i| haystack[i, needle.size] == needle }
    end
  end
end
