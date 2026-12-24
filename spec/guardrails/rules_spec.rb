# frozen_string_literal: true

require_relative "../support/engine_turn_context"
require "samagotchi/turn_context"
require "tmpdir"
require "samagotchi/guardrails"
require "samagotchi/hooks"
require "samagotchi/engine"
require "samagotchi/model_overlay"
require "samagotchi/tools/builtins"

RSpec.describe Samagotchi::Guardrails::Rules do
  let(:repo) { File.realpath(Dir.mktmpdir("guard-rules")).tap { |d| system("git", "-C", d, "init", "-q") } }
  let(:context) { Samagotchi::Guardrails::Context.new(cwd: repo) }

  after { FileUtils.rm_rf(repo) }

  def rules(*raw, source: "config", enabled: true)
    described_class.new(described_class.parse(raw.map { |r| r.transform_keys(&:to_s) }, source: source), enabled: enabled)
  end

  def verdict_for(call, set, registry: nil)
    v = Samagotchi::Guardrails::Verdict.new(call: call)
    v.context = context
    v.targets = Samagotchi::Guardrails::Targets.for(call, context, registry: registry)
    set.check(v)
  end

  describe "matching" do
    let(:push) { { id: "git-push", tool: "shell", command: '\bgit\b.*\bpush\b', verdict: "ask", reason: "publishes commits" } }

    it "matches a shell rule on execute and task_create, by command regex" do
      set = rules(push)
      v = verdict_for({ name: "execute", content: "git push origin main" }, set)
      expect([v.decision, v.rule, v.source, v.reason, v.decided_by]).to eq([:ask, "git-push", "config", "publishes commits", "rule"])
      expect(verdict_for({ name: "task_create", content: "cd x && git push" }, set)).to be_ask
      expect(verdict_for({ name: "execute", content: "git status" }, set)).to be_allow
    end

    it "matches shell rules by a plugin target's command, not the plugin's name" do
      registry = Samagotchi::Tools::Builtins.registry.tap do |r|
        r.register("run_note", schema: {}, handler: ->(*) { "" }, source: "notes",
                               targets: ->(call) { { command: call[:args]["command"], acts_as: call[:args]["acts_as"] } })
      end
      command = { name: "run_note", args: { "command" => "rm -rf /x" } }
      no_command = { name: "run_note", args: {} }
      shell = rules({ id: "shell", tool: "shell", command: "rm -rf /x", verdict: "ask" })
      execute = rules({ id: "execute", tool: "execute", verdict: "deny" })

      expect(verdict_for(command, shell, registry: registry)).to be_ask
      expect(verdict_for(no_command, shell, registry: registry)).to be_allow
      expect(verdict_for(command, execute, registry: registry)).to be_allow
      expect(verdict_for({ name: "execute", content: "rm -rf /x" }, execute)).to be_deny
      expect(verdict_for({ name: "task_create", content: "rm -rf /x" }, execute)).to be_allow

      acts_as = rules({ id: "acting-tool", tool: %w[shell mcp_tool], verdict: "ask" })
      via_tool = { name: "run_note", args: { "command" => "rm -rf /x", "acts_as" => "mcp_tool" } }
      expect(verdict_for(via_tool, acts_as, registry: registry)).to be_ask
    end

    it "doesn't match a command rule on a file tool" do
      expect(verdict_for({ name: "write", path: "git push", content: "x" }, rules(push.except(:tool)))).to be_allow
    end

    it "reads a shell command without the body of a heredoc its command only reads as data" do
      set = rules({ id: "package-publish", tool: "shell", command: '\brake\s+release\b', verdict: "ask", reason: "publishes" })
      expect(verdict_for({ name: "execute", content: "cat <<'EOF'\nrake release\nEOF" }, set)).to be_allow
      expect(verdict_for({ name: "execute", content: "bash <<'EOF'\nrake release\nEOF" }, set)).to be_ask
      expect(verdict_for({ name: "execute", content: "cat <<'EOF'\nx\nEOF\nrake release" }, set)).to be_ask
    end

    it "matches a tool name or list alone" do
      set = rules({ id: "no-fetch", tool: %w[web_fetch], verdict: "deny" })
      v = verdict_for({ name: "web_fetch", content: "https://x" }, set)
      expect([v.decision, v.reason]).to eq([:deny, "rule no-fetch"])
      expect(verdict_for({ name: "read", content: "a" }, set)).to be_allow
    end

    it "matches a tool glob (an MCP server's tools), with the exact names beside it" do
      set = rules({ id: "mcp-ask", tool: ["mcp_*", "web_fetch"], verdict: "ask" })
      expect(verdict_for({ name: "mcp_everything_echo", args: { "message" => "x" } }, set)).to be_ask
      expect(verdict_for({ name: "web_fetch", content: "https://x" }, set)).to be_ask
      expect(verdict_for({ name: "read", content: "mcp_x" }, set)).to be_allow
      braces = rules({ id: "two", tool: "mcp_{git,gh}_*", verdict: "deny" })
      expect(verdict_for({ name: "mcp_gh_create_issue", args: {} }, braces)).to be_deny
      expect(verdict_for({ name: "mcp_fs_read", args: {} }, braces)).to be_allow
    end

    describe "a plugin call that acts as another tool (targets: acts_as:)" do
      # call_tool acts as whatever its tool argument names; a foreign
      # bundle's save_note and a core tool are what it may not pass for.
      let(:registry) do
        Samagotchi::Tools::Builtins.registry.tap do |r|
          r.register("call_tool", schema: {}, handler: ->(*) { "" }, source: "mcp",
                                 targets: ->(call) { { acts_as: call[:args]["tool"], args: call[:args]["args"] } })
          r.register("save_note", schema: {}, handler: ->(*) { "" }, source: "notes")
        end
      end

      def verdict_via(tool, set, args: { "owner" => "me" })
        call = { name: "call_tool", args: { "tool" => tool, "args" => args } }
        v = Samagotchi::Guardrails::Verdict.new(call: call)
        v.context = context
        v.targets = Samagotchi::Guardrails::Targets.for(call, context, registry: registry)
        set.check(v)
      end

      it "matches a rule on the tool it acts as, by name or glob" do
        exact = rules({ id: "no-merge", tool: "mcp_github_merge_pull_request", verdict: "deny" })
        expect(verdict_via("mcp_github_merge_pull_request", exact)).to be_deny
        expect(verdict_via("mcp_github_list_issues", exact)).to be_allow
        glob = rules({ id: "gh-ask", tool: "mcp_github_*", verdict: "ask" })
        expect(verdict_via("mcp_github_list_issues", glob)).to be_ask
        expect(verdict_via("mcp_chrome_screenshot", glob)).to be_allow
      end

      it "matches a rule on the call's own name, whatever it acts as" do
        set = rules({ id: "calls", tool: "call_tool", verdict: "ask" })
        expect(verdict_via("mcp_github_list_issues", set)).to be_ask
        expect(verdict_via("", set)).to be_ask
        expect(verdict_via("mcp_x", rules({ id: "all", tool: "mcp_*", verdict: "ask" }))).to be_ask
      end

      it "drops (and logs) an acts_as naming a core tool or another bundle's tool" do
        allow(Samagotchi::Log).to receive(:warn)
        set = rules({ id: "x", tool: %w[execute save_note web_fetch], verdict: "deny" })
        %w[execute save_note web_fetch].each do |name|
          expect(verdict_via(name, set)).to be_allow
        end
        expect(Samagotchi::Log).to have_received(:warn)
          .with(:plugins, "plugin_acts_as_dropped", hash_including(tool: "call_tool", acts_as: "execute",
                                                                   msg: "call_tool targets: acts_as execute dropped: it is a core tool"))
        expect(Samagotchi::Log).to have_received(:warn)
          .with(:plugins, "plugin_acts_as_dropped", hash_including(acts_as: "save_note", msg: /bundle notes's tool/))
        # Logged once per tool and session (its registry), not at each call.
        verdict_via("execute", set)
        expect(Samagotchi::Log).to have_received(:warn).with(:plugins, "plugin_acts_as_dropped",
                                                             hash_including(acts_as: "execute")).once
        # A core tool this session doesn't have (a child's delegate) is still a core tool.
        registry.unregister("delegate")
        expect(Samagotchi::Guardrails::Targets.for({ name: "call_tool", args: { "tool" => "delegate" } }, context,
                                                   registry: registry).acts_as).to be_nil
      end
    end

    describe "chi's call_tool (source index) acting as an MCP tool a bundle tool shares a name with" do
      # The index's call_targets only name a tool its sources published, so
      # another bundle's tool of that name doesn't drop the acts_as.
      def registry_with(clash_source)
        Samagotchi::Tools::Builtins.registry.tap do |r|
          r.register("call_tool", schema: {}, handler: ->(*) { "" }, source: Samagotchi::Tools::ToolIndex::SOURCE,
                                 targets: ->(call) { { acts_as: call[:args]["tool"], args: call[:args]["args"] } })
          r.register("mcp_fs_read", schema: {}, handler: ->(*) { "" }, source: clash_source)
        end
      end

      def verdict_via(tool, set, registry)
        call = { name: "call_tool", args: { "tool" => tool, "args" => { "path" => "a" } } }
        v = Samagotchi::Guardrails::Verdict.new(call: call)
        v.context = context
        v.targets = Samagotchi::Guardrails::Targets.for(call, context, registry: registry)
        set.check(v)
      end

      %w[notes mcp].each do |clash_source|
        it "keeps the acts_as with the clashing tool under source #{clash_source}, so mcp_* rules match" do
          registry = registry_with(clash_source)
          targets = Samagotchi::Guardrails::Targets.for({ name: "call_tool", args: { "tool" => "mcp_fs_read" } }, context,
                                                        registry: registry)
          expect(targets.acts_as).to eq("mcp_fs_read")
          expect(verdict_via("mcp_fs_read", rules({ id: "no-mcp", tool: "mcp_*", verdict: "deny" }), registry)).to be_deny
          expect(verdict_via("mcp_fs_read", rules({ id: "fs", tool: "mcp_fs_read", verdict: "ask" }), registry)).to be_ask
        end
      end

      it "still drops (and logs once) an acts_as naming a core tool" do
        allow(Samagotchi::Log).to receive(:warn)
        registry = registry_with("notes")
        set = rules({ id: "x", tool: "execute", verdict: "deny" })
        2.times { expect(verdict_via("execute", set, registry)).to be_allow }
        expect(Samagotchi::Log).to have_received(:warn)
          .with(:plugins, "plugin_acts_as_dropped", hash_including(tool: "call_tool", acts_as: "execute",
                                                                   msg: /it is a core tool/)).once
      end

      it "keeps the index call's approval key apart from the bundle tool's" do
        registry = registry_with("notes")
        set = rules({ id: "fs", tool: "mcp_fs_read", verdict: "ask" })
        via = verdict_via("mcp_fs_read", set, registry)
        expect(Samagotchi::Guardrails::Approvals.key_for(via)).to eq("call_tool>mcp_fs_read:path=a")
        direct = Samagotchi::Guardrails::Verdict.new(call: { name: "mcp_fs_read", args: { "path" => "a" } })
        direct.context = context
        direct.targets = Samagotchi::Guardrails::Targets.for(direct.call, context, registry: registry)
        set.check(direct)
        expect(Samagotchi::Guardrails::Approvals.key_for(direct)).to eq("mcp_fs_read:path=a")
      end
    end

    it "matches memory: remove on a memory_write that removes, not on one that writes" do
      set = rules({ id: "memory-remove", tool: "memory_write", memory: "remove", verdict: "ask" })
      expect(verdict_for({ name: "memory_write", path: "h", scope: "project", remove: true }, set)).to be_ask
      expect(verdict_for({ name: "memory_write", path: "h", scope: "project", remove: "true" }, set)).to be_ask
      expect(verdict_for({ name: "memory_write", path: "h", scope: "project", content: "x" }, set)).to be_allow
      expect(verdict_for({ name: "memory_write", path: "h", scope: "project", remove: false }, set)).to be_allow
      expect(verdict_for({ name: "execute", content: "memory_write remove" }, rules({ id: "m", memory: "remove", verdict: "ask" })))
        .to be_allow
    end

    it "matches memory: overlay on a memory_write of a model overlay, not a plain write or a removal" do
      set = rules({ id: "overlay", tool: "memory_write", memory: "overlay", verdict: "ask" })
      expect(verdict_for({ name: "memory_write", path: "identity", scope: "system", content: "x", current_model_only: true }, set))
        .to be_ask
      expect(verdict_for({ name: "memory_write", path: "h", scope: "project", content: "x", current_model_only: "true" }, set)).to be_ask
      expect(verdict_for({ name: "memory_write", path: "h", scope: "project", content: "x" }, set)).to be_allow
      expect(verdict_for({ name: "memory_write", path: "h", scope: "project", remove: true }, set)).to be_allow
      expect(verdict_for({ name: "write", path: "h.key.md", content: "x" }, set)).to be_allow
    end

    it "matches memory: prompt on a write of identity or a model note in a memories folder" do
      set = rules({ id: "prompt", tool: %w[memory_write write], memory: "prompt", verdict: "ask" })
      expect(verdict_for({ name: "memory_write", path: "identity", scope: "system", content: "x" }, set)).to be_ask
      expect(verdict_for({ name: "memory_write", path: "model_notes_a", scope: "project", content: "models: *\nx" }, set)).to be_ask
      expect(verdict_for({ name: "memory_write", path: "notes", scope: "project", content: "x" }, set)).to be_allow
      expect(verdict_for({ name: "write", path: "identity.md", content: "x" }, set)).to be_allow
    end

    it "matches outside_repo" do
      set = rules({ id: "out", tool: %w[write edit], path: "outside_repo", verdict: "ask" })
      expect(verdict_for({ name: "write", path: "../x", content: "" }, set)).to be_ask
      expect(verdict_for({ name: "write", path: "in.txt", content: "" }, set)).to be_allow
    end

    describe "git: outside_repo" do
      let(:other) { File.realpath(Dir.mktmpdir("guard-rules-other")) }
      let(:set) { rules({ id: "git-out", git: "outside_repo", verdict: "ask" }) }

      after { FileUtils.rm_rf(other) }

      it "matches a shell call that runs mutating git in another checkout" do
        expect(verdict_for({ name: "execute", content: "cd #{other} && git commit -m x" }, set)).to be_ask
        expect(verdict_for({ name: "task_create", content: "git -C #{other} add ." }, set)).to be_ask
        expect(verdict_for({ name: "execute", content: "git commit -m x", cwd: other }, set)).to be_ask
      end

      it "lets git in the session's repo, read-only git elsewhere and other tools through" do
        expect(verdict_for({ name: "execute", content: "git commit -m x" }, set)).to be_allow
        expect(verdict_for({ name: "execute", content: "git -C #{other} log" }, set)).to be_allow
        expect(verdict_for({ name: "execute", content: "cd $X && git commit -m x" }, set)).to be_allow
        expect(verdict_for({ name: "write", path: File.join(other, "x"), content: "" }, set)).to be_allow
      end

      it "needs every given field to match" do
        both = rules({ id: "x", tool: "shell", command: "push", git: "outside_repo", verdict: "ask" })
        expect(verdict_for({ name: "execute", content: "git -C #{other} commit" }, both)).to be_allow
        expect(verdict_for({ name: "execute", content: "git -C #{other} push" }, both)).to be_ask
      end
    end

    describe "skip_read_only" do
      let(:raw) { { id: "names-x", tool: "shell", command: "secret/x", verdict: "ask" } }

      it "lets a command that only reads through, and still asks for one that writes" do
        set = rules(raw.merge(skip_read_only: true))
        expect(verdict_for({ name: "execute", content: "ls secret/x && cat secret/x/a | head" }, set)).to be_allow
        expect(verdict_for({ name: "execute", content: "echo y > secret/x/a" }, set)).to be_ask
        expect(verdict_for({ name: "execute", content: "sed -i s/a/b/ secret/x/a" }, set)).to be_ask
      end

      it "asks for a read-only command without it, or with false" do
        expect(verdict_for({ name: "execute", content: "ls secret/x" }, rules(raw))).to be_ask
        expect(verdict_for({ name: "execute", content: "ls secret/x" }, rules(raw.merge(skip_read_only: false)))).to be_ask
      end

      it "rejects a value that isn't true or false" do
        expect { rules(raw.merge(skip_read_only: "yes")) }
          .to raise_error(described_class::ParseError, "rule names-x: skip_read_only must be true or false")
      end
    end

    it "matches absolute, ** and repo-relative globs" do
      hooks = rules({ id: "git-hooks", tool: %w[write edit], path: "**/.git/hooks/**", verdict: "deny" })
      expect(verdict_for({ name: "write", path: ".git/hooks/pre-commit", content: "" }, hooks)).to be_deny
      etc = rules({ id: "etc", path: "/etc/**", verdict: "deny" })
      expect(verdict_for({ name: "edit", path: "/etc/hosts", content: "" }, etc)).to be_deny
      rel = rules({ id: "cfg", path: "config/*.yml", verdict: "ask" })
      expect(verdict_for({ name: "write", path: "config/app.yml", content: "" }, rel)).to be_ask
      expect(verdict_for({ name: "write", path: "other/config/app.yml", content: "" }, rel)).to be_allow
    end

    it "matches a path glob on the path as typed and, for its ask or deny, as it resolves" do
      FileUtils.mkdir_p(File.join(repo, ".git", "hooks"))
      File.symlink(File.join(repo, ".git", "hooks"), File.join(repo, "hl"))
      hooks = rules({ id: "git-hooks", tool: %w[write edit], path: "**/.git/hooks/**", verdict: "deny" })
      expect(verdict_for({ name: "write", path: "hl/pre-commit", content: "" }, hooks)).to be_deny
      expect(verdict_for({ name: "write", path: "hl2/pre-commit", content: "" }, hooks)).to be_allow
    end

    it "resolves each target path once across multiple path rules" do
      paths = %w[a.txt b.txt c.txt].map { |path| File.join(repo, path) }
      targets = Samagotchi::Guardrails::Targets.new(tool: "write", command: nil, paths: paths, cwd: repo, repo_root: repo)
      verdict = Samagotchi::Guardrails::Verdict.new(call: { name: "write" })
      verdict.targets = targets
      set = rules({ id: "dotenv", path: "**/.env*", verdict: "ask" },
                  { id: "hooks", path: "**/.git/hooks/**", verdict: "deny" })

      paths.each do |path|
        expect(Samagotchi::Guardrails::PathResolve).to receive(:reals).with(path).once.and_call_original
      end

      expect(set.check(verdict)).to be_allow
    end

    # A relative glob against the resolved path is taken from the base as it
    # resolves too (/tmp is /private/tmp on macOS).
    it "matches a relative glob on the resolved path from the resolved base" do
      dir = Dir.mktmpdir("guard-rules-tmp", "/tmp")
      FileUtils.mkdir_p(File.join(dir, "config"))
      File.symlink(File.join(dir, "config"), File.join(dir, "cfg"))
      tmp_context = Samagotchi::Guardrails::Context.new(cwd: dir)
      rel = rules({ id: "cfg", path: "config/*.yml", verdict: "ask" })
      v = Samagotchi::Guardrails::Verdict.new(call: { name: "write", path: "cfg/app.yml", content: "" })
      v.context = tmp_context
      v.targets = Samagotchi::Guardrails::Targets.for(v.call, tmp_context)
      expect(rel.check(v)).to be_ask
    ensure
      FileUtils.rm_rf(dir) if dir
    end

    it "matches path rules on the read tool's path (the secrets rules from guardrails-extra-rules.yml)" do
      dotenv = rules({ id: "read-dotenv", tool: %w[read], path: "**/.env*", verdict: "ask" })
      expect(verdict_for({ name: "read", content: ".env" }, dotenv)).to be_ask
      expect(verdict_for({ name: "read", content: "config/.env.local" }, dotenv)).to be_ask
      expect(verdict_for({ name: "read", content: "README.md" }, dotenv)).to be_allow
      secrets = rules({ id: "read-secrets", tool: %w[read], path: "**/{.ssh,.aws,.gnupg}/**", verdict: "ask" })
      expect(verdict_for({ name: "read", content: "~/.ssh/id_rsa" }, secrets)).to be_ask
      expect(verdict_for({ name: "read", content: "/home/u/.aws/credentials" }, secrets)).to be_ask
    end

    it "needs every given field to match" do
      set = rules({ id: "x", tool: "execute", command: "rm", path: "outside_repo", verdict: "deny" })
      expect(verdict_for({ name: "execute", content: "rm -rf x" }, set)).to be_allow
    end

    it "lets the strictest rule win, the first of equals kept: config before bundles" do
      set = described_class.new(
        described_class.parse([{ "id" => "a", "tool" => "shell", "verdict" => "ask" }], source: "config") +
        described_class.parse([{ "id" => "b", "tool" => "shell", "verdict" => "ask" },
                               { "id" => "c", "command" => "rm", "verdict" => "deny" }], source: "bundle g")
      )
      expect(verdict_for({ name: "execute", content: "ls" }, set).rule).to eq("a")
      v = verdict_for({ name: "execute", content: "rm x" }, set)
      expect([v.decision, v.rule, v.source]).to eq([:deny, "c", "bundle g"])
    end

    it "passes the rule's scopes to the ask" do
      v = verdict_for({ name: "execute", content: "git push" }, rules(push.merge(scopes: %w[once repo])))
      expect(v.scopes).to eq(%w[once repo])
    end
  end

  describe "models:" do
    let(:checkout) { { id: "discard", tool: "shell", command: '\bgit checkout --', verdict: "ask" } }

    def verdict_on(model, set, setting: "auto")
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("guardrails.small_models").and_return(setting)
      call = { name: "execute", content: "git checkout -- app.rb" }
      v = Samagotchi::Guardrails::Verdict.new(call: call)
      v.context = context
      v.targets = Samagotchi::Guardrails::Targets.for(call, context, model_name: model,
                                                                     model_key: Samagotchi::ModelOverlay.key_for(model))
      set.check(v)
    end

    it "votes on every model without it" do
      expect(verdict_on("Llama-3.3-70B", rules(checkout))).to be_ask
      expect(verdict_on(nil, rules(checkout))).to be_ask
    end

    it "matches a glob on the bare model name or on the model key" do
      expect(verdict_on("Qwen3.6-27B", rules(checkout.merge(models: "Qwen3.6-*")))).to be_ask
      expect(verdict_on("Qwen3.6-27B", rules(checkout.merge(models: "qwen3-6-*")))).to be_ask
      expect(verdict_on("Qwen3-8B", rules(checkout.merge(models: "Qwen3.6-*")))).to be_allow
    end

    it "matches any glob of a list" do
      set = rules(checkout.merge(models: %w[gemma-* Qwen3-8B]))
      expect(verdict_on("Qwen3-8B", set)).to be_ask
      expect(verdict_on("gemma-4-E4B-it", set)).to be_ask
      expect(verdict_on("Llama-3.3-70B", set)).to be_allow
    end

    it "reads a |-separated string as a list (ModelMatch's grammar)" do
      set = rules(checkout.merge(models: "gemma-* | Qwen3-8B"))
      expect(verdict_on("Qwen3-8B", set)).to be_ask
      expect(verdict_on("gemma-4-E4B-it", set)).to be_ask
      expect(verdict_on("Llama-3.3-70B", set)).to be_allow
      expect(verdict_on("Qwen3-8B", rules(checkout.merge(models: ["gemma-*|Qwen3-8B"])))).to be_ask
      expect { rules(checkout.merge(models: " | ")) }.to raise_error(described_class::ParseError, /models must be/)
    end

    it "matches small by guardrails.small_models, read on each check" do
      set = rules(checkout.merge(models: "small"))
      expect(verdict_on("Qwen3-8B", set)).to be_ask
      expect(verdict_on("Ornith-1.5-35B-A3B", set)).to be_ask
      expect(verdict_on("Llama-3.3-70B", set)).to be_allow
      expect(verdict_on("deepseek-v4.1-flash", set)).to be_allow
      expect(verdict_on("Qwen3-8B", set, setting: "")).to be_allow
      expect(verdict_on("deepseek-v4.1-flash", set, setting: "deepseek-*")).to be_ask
    end

    it "doesn't match without a model (fail open)" do
      expect(verdict_on(nil, rules(checkout.merge(models: "small")))).to be_allow
      expect(verdict_on(nil, rules(checkout.merge(models: "*")))).to be_allow
    end

    it "rejects a models: that isn't a name or a list of names" do
      expect { rules(checkout.merge(models: [])) }.to raise_error(described_class::ParseError, "rule discard: models must be small, a glob or a list of them")
      expect { rules(checkout.merge(models: { "a" => 1 })) }.to raise_error(described_class::ParseError, /models must be/)
    end
  end

  describe ".parse errors" do
    def error_for(raw) = described_class.parse([raw], source: "config") && nil rescue $!.message

    it "names the rule and the problem" do
      expect(error_for({ "id" => "x", "verdict" => "block", "tool" => "a" })).to eq('rule x: verdict must be ask or deny (got "block")')
      expect(error_for({ "id" => "x", "verdict" => "ask" })).to eq("rule x: give at least one of tool, command, path, git, touches, rm, memory")
      expect(error_for({ "id" => "x", "verdict" => "ask", "touches" => "home" })).to eq("rule x: touches must be chi_dirs")
      expect(error_for({ "id" => "x", "verdict" => "ask", "rm" => "wide" })).to eq("rule x: rm must be outside_tmp")
      expect(error_for({ "id" => "x", "verdict" => "ask", "git" => "anywhere" })).to eq("rule x: git must be outside_repo")
      expect(error_for({ "id" => "x", "verdict" => "ask", "git" => "outside_repo" })).to be_nil
      expect(error_for({ "id" => "x", "verdict" => "ask", "memory" => "write" })).to eq("rule x: memory must be remove, overlay or prompt")
      expect(error_for({ "id" => "x", "verdict" => "ask", "comand" => "rm" })).to eq("rule x: unknown key(s) comand")
      expect(error_for({ "id" => "x", "verdict" => "ask", "command" => "(" })).to start_with("rule x: command is not a valid regex")
      expect(error_for({ "verdict" => "ask", "tool" => "a" })).to eq("rule 1: id is required")
      expect(error_for({ "id" => "x", "verdict" => "ask", "tool" => "a", "scopes" => ["forever"] })).to eq("rule x: unknown scope(s) forever")
      expect(error_for("git push")).to eq("rule 1 is not a mapping")
      expect { described_class.parse({ "id" => "x" }, source: "config") }.to raise_error(described_class::ParseError, "rules must be a list")
    end
  end

  describe "disable" do
    let(:parsed) do
      described_class.parse([{ "id" => "push", "tool" => "shell", "command" => "push", "verdict" => "ask" },
                             { "id" => "rm", "tool" => "shell", "command" => "rm", "verdict" => "deny" }], source: "config") +
        described_class.parse([{ "id" => "rm", "tool" => "shell", "command" => "rm", "verdict" => "ask" }],
                              source: "bundle guardrails")
    end

    it "switches off every rule with a plain id, whatever its source" do
      set = described_class.new(parsed, disable: %w[rm])
      expect(verdict_for({ name: "execute", content: "rm x" }, set)).to be_allow
      expect(verdict_for({ name: "execute", content: "push" }, set)).to be_ask
      expect(set.rules.map { |r| set.disabled?(r) }).to eq([false, true, true])
    end

    it "switches off only that bundle's rule with bundle:id" do
      set = described_class.new(parsed, disable: %w[guardrails:rm])
      v = verdict_for({ name: "execute", content: "rm x" }, set)
      expect([v.decision, v.source]).to eq([:deny, "config"])
      expect(set.rules.map { |r| set.disabled?(r) }).to eq([false, false, true])
    end

    it "names the entries that match no rule" do
      expect(described_class.new(parsed, disable: %w[rm nope other:rm]).unmatched_disables).to eq(%w[nope other:rm])
    end

    it "parses a list of ids and rejects anything else" do
      expect(described_class.parse_disable(nil)).to eq([])
      expect(described_class.parse_disable(["git-push", "guardrails:rm"])).to eq(%w[git-push guardrails:rm])
      expect(described_class.parse_disable("git-push")).to eq(%w[git-push])
      expect { described_class.parse_disable([{ "id" => "x" }]) }.to raise_error(described_class::ParseError, /disable/)
      expect { described_class.parse_disable([""]) }.to raise_error(described_class::ParseError, /disable/)
    end
  end

  describe "modes:" do
    let(:strict_only) { { id: "rebase", tool: "shell", command: "rebase", modes: ["strict"], verdict: "ask" } }
    let(:untagged) { { id: "push", tool: "shell", command: "push", verdict: "ask" } }

    def set(mode, *raw) = described_class.new(described_class.parse(raw.map { |r| r.transform_keys(&:to_s) }, source: "config"), mode: mode)

    it "leaves a strict-only rule out in auto mode, and votes it in strict mode" do
      expect(verdict_for({ name: "execute", content: "git rebase main" }, set("auto", strict_only))).to be_allow
      expect(verdict_for({ name: "execute", content: "git rebase main" }, set("strict", strict_only))).to be_ask
    end

    it "votes a rule without modes: in every mode" do
      %w[auto strict].each do |mode|
        expect(verdict_for({ name: "execute", content: "git push" }, set(mode, untagged))).to be_ask, mode
      end
    end

    it "takes a single mode or a list, and is auto by default" do
      both = strict_only.merge(id: "both", modes: %w[auto strict])
      auto_only = strict_only.merge(id: "auto-only", modes: "auto")
      expect(verdict_for({ name: "execute", content: "rebase" }, set("auto", both))).to be_ask
      expect(verdict_for({ name: "execute", content: "rebase" }, set("strict", auto_only))).to be_allow
      expect(described_class.new.mode).to eq("auto")
      expect(verdict_for({ name: "execute", content: "rebase" }, rules(strict_only))).to be_allow
    end

    it "ANDs modes: with models: (a small-model rule tagged strict votes only for a small model in strict mode)" do
      both = strict_only.merge(models: ["small"])
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("guardrails.small_models").and_return("auto")
      call = { name: "execute", content: "git rebase" }
      v = lambda do |mode, model|
        verdict = Samagotchi::Guardrails::Verdict.new(call: call)
        verdict.context = context
        verdict.targets = Samagotchi::Guardrails::Targets.for(call, context, model_name: model)
        set(mode, both).check(verdict)
      end
      expect(v.call("strict", "Ornith-9B")).to be_ask
      expect(v.call("auto", "Ornith-9B")).to be_allow
      expect(v.call("strict", "Llama-3.3-70B")).to be_allow
    end

    it "rejects a mode that isn't auto or strict" do
      expect { rules(strict_only.merge(modes: ["strick"])) }
        .to raise_error(described_class::ParseError, "rule rebase: modes must be auto or strict, or a list of them")
      expect { rules(strict_only.merge(modes: [])) }.to raise_error(described_class::ParseError, /modes must be/)
    end
  end

  describe "enabled: false" do
    it "applies no rules and drops a hook's ask, but keeps a deny" do
      set = rules({ id: "all", tool: "shell", verdict: "deny" }, enabled: false)
      expect(verdict_for({ name: "execute", content: "ls" }, set)).to be_allow

      v = Samagotchi::Guardrails::Verdict.new(call: { name: "execute" }).ask!("hook asks")
      expect(set.hook_asks.check(v)).to be_allow
      v = Samagotchi::Guardrails::Verdict.new(call: { name: "execute" }).deny!("hook denies")
      expect(set.hook_asks.check(v)).to be_deny
      v = Samagotchi::Guardrails::Verdict.new(call: { name: "execute" }).ask!("core asks", decided_by: "core")
      expect(set.hook_asks.check(v)).to be_ask
    end
  end
end

RSpec.describe "Engine: YAML guardrail rules from config.yml" do
  let(:config_path) { Samagotchi::ConfigFile.global_path }
  let!(:original) { File.read(config_path) }

  after do
    File.write(config_path, original)
    Samagotchi::ConfigFile.instance_variable_set(:@yaml_cache, nil)
  end

  def engine_with(yaml)
    File.write(config_path, original + yaml)
    Samagotchi::ConfigFile.instance_variable_set(:@yaml_cache, nil)
    Samagotchi::Engine.new(client: instance_double(Samagotchi::Client))
  end

  def evaluate(engine, call)
    engine.instance_variable_get(:@tool_host).guardrail_gate.evaluate(call, context: engine_turn_context(engine), iteration: 1, params: "")
  end

  it "votes with the config's rules" do
    engine = engine_with(<<~YAML)
      guardrails:
        rules:
          - id: no-rm
            tool: shell
            command: '\\brm\\b'
            verdict: deny
            reason: no deleting today
    YAML
    v = evaluate(engine, { name: "execute", content: "rm -rf build" })
    expect([v.decision, v.rule, v.source]).to eq([:deny, "no-rm", "config"])
    expect(evaluate(engine, { name: "execute", content: "ls" })).to be_allow
  end

  it "denies every call when the rules don't parse, and says why" do
    engine = nil
    expect do
      engine = engine_with(<<~YAML)
        guardrails:
          rules:
            - id: typo
              verdict: ask
              comand: rm
      YAML
    end.to output(/config.yml guardrails rules: rule typo: unknown key\(s\) comand/).to_stderr
    v = evaluate(engine, { name: "read", content: "README.md" })
    expect([v.decision, v.rule]).to eq([:deny, "guardrail-load"])
    expect(v.reason).to eq("required guardrail rules in config.yml failed to load: rule typo: unknown key(s) comand")
  end

  it "reads guardrails.disable" do
    engine = engine_with(<<~YAML)
      guardrails:
        disable: [no-rm]
        rules:
          - id: no-rm
            tool: shell
            verdict: deny
    YAML
    expect(evaluate(engine, { name: "execute", content: "rm x" })).to be_allow
  end

  it "denies every call when guardrails.disable isn't a list of ids" do
    engine = nil
    expect { engine = engine_with("guardrails:\n  disable: {no-rm: true}\n") }.to output(/disable/).to_stderr
    expect(evaluate(engine, { name: "read", content: "README.md" }).rule).to eq("guardrail-load")
  end

  it "votes with a models: small rule only on a small model, following guardrails.small_models live" do
    rule = "guardrails:\n  rules:\n    - {id: small-rm, tool: shell, command: rm, verdict: deny, models: small}\n"
    on = lambda do |model, extra = ""|
      File.write(config_path, "default: {model: #{model}}\n#{rule}#{extra}")
      Samagotchi::ConfigFile.instance_variable_set(:@yaml_cache, nil)
    end
    on.call("Qwen3-8B")
    small = Samagotchi::Engine.new(client: instance_double(Samagotchi::Client))
    expect(evaluate(small, { name: "execute", content: "rm x" }).rule).to eq("small-rm")
    on.call("Llama-3.3-70B")
    expect(evaluate(Samagotchi::Engine.new(client: instance_double(Samagotchi::Client)), { name: "execute", content: "rm x" })).to be_allow

    on.call("Qwen3-8B", "  small_models: []\n")
    expect(evaluate(small, { name: "execute", content: "rm x" })).to be_allow
  end

  it "reads guardrails.enabled" do
    engine = engine_with(<<~YAML)
      guardrails:
        enabled: false
        rules:
          - id: all
            tool: shell
            verdict: deny
    YAML
    expect(evaluate(engine, { name: "execute", content: "ls" })).to be_allow
  end
end
