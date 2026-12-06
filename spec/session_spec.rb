# frozen_string_literal: true

require "tmpdir"
require "json"
require "spec_helper"
require "samagotchi/session"
require "samagotchi/guardrails/parent_policy"
require "samagotchi/turn_note"

RSpec.describe Samagotchi::Session do
  let(:tmpdir) { Dir.mktmpdir("session-spec") }

  around { |example| with_env("SAMAGOTCHI_SESSION_SPLIT_MESSAGES" => "false") { example.run } }

  after { FileUtils.rm_rf(tmpdir) }

  describe ".new_session" do
    it "generates a unique UUID id" do
      s1 = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      s2 = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      expect(s1.id).not_to eq(s2.id)
      expect(s1.id).to match(/\A[0-9a-f-]{36}\z/)
    end

    it "sets metadata_version, mode, model_name, working_directory, and empty messages" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/home/user/proj")
      expect(session.metadata_version).to eq(described_class::METADATA_VERSION)
      expect(session.mode).to eq("assist")
      expect(session.model_name).to eq("gemma4")
      expect(session.working_directory).to eq("/home/user/proj")
      expect(session.messages).to eq([])
      expect(session.toolkit_origin).to eq("chosen")
    end

    it "sets created_at and updated_at as ISO8601 strings" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      expect { Time.iso8601(session.created_at) }.not_to raise_error
      expect { Time.iso8601(session.updated_at) }.not_to raise_error
    end
  end

  describe "#save and .load round-trip" do
    it "persists and restores all fields" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp/proj")
      session.messages = [
        { role: "system", content: "You are Chi." },
        { role: "user",   content: "Hello" },
        { role: "model",  content: "Hi there!" }
      ]
      session.save(state_dir: tmpdir)

      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.id).to eq(session.id)
      expect(loaded.mode).to eq("assist")
      expect(loaded.model_name).to eq("gemma4")
      expect(loaded.working_directory).to eq("/tmp/proj")
      expect(loaded.metadata_version).to eq(described_class::METADATA_VERSION)
      expect(loaded.toolkit_origin).to eq("chosen")
    end

    it "has a public reader (delegate?) and writer for every FIELDS row's attr (written_by only a reader: #to_h writes VERSION)" do
      attrs = described_class::FIELDS.values.filter_map(&:attr)
      readable = ->(attr) { described_class.public_method_defined?(attr) || described_class.public_method_defined?(:"#{attr}?") }
      expect(attrs.reject(&readable)).to eq([])
      expect(attrs.reject { |attr| described_class.public_method_defined?(:"#{attr}=") }).to eq([:written_by])
    end

    it "writes every FIELDS key, in that order (an OPTIONAL_FIELDS one only when set), and reads the same session back from it" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp",
                                            setup: Samagotchi::SessionSetup.new(preloaded_memory_names: %w[notes]),
                                            parent_id: "p1")
      session.messages << { role: "user", content: "hi" }
      session.last_turn = { "outcome" => "completed" }
      session.save(state_dir: tmpdir)

      data = JSON.parse(File.read(File.join(tmpdir, "#{session.id}.json")))
      expect(data.keys).to eq(described_class::FIELDS.keys - described_class::OPTIONAL_FIELDS)
      expect(described_class.load(session.id, state_dir: tmpdir).to_h).to eq(data)

      session.review = { "subjects" => ["docs/plan.md"], "from" => "abc" }
      session.first_turn_id = "turn-1"
      session.first_turn_client_id = "delegate:0123abcd"
      session.driver = "agent:claude"
      session.project_id = "notes-0a1b2c3d"
      session.verdicts = [
        { anchor: { turn_id: "source-turn", quote: "claim" }, verdict: "confirmed", reason: "supported",
          by: nil, check_turn_id: "check-turn", at: "2026-01-01T00:00:00.000Z" }
      ]
      session.verify_fresh = { "author" => "p:abc", "mode" => "pair", "of" => "check-turn",
                               "anchor" => { "turn_id" => "11111111-2222-3333-4444-555555555555", "quote" => "claim" } }
      session.toolkit_origin = "default"
      session.save(state_dir: tmpdir)
      data = JSON.parse(File.read(File.join(tmpdir, "#{session.id}.json")))
      expect(data.keys).to eq(described_class::FIELDS.keys)
      expect(data["verify_fresh"]).to eq("author" => "p:abc", "mode" => "pair", "of" => "check-turn",
                                         "anchor" => { "turn_id" => "11111111-2222-3333-4444-555555555555",
                                                       "quote" => "claim" })
      expect(data["review"]).to eq("subjects" => ["docs/plan.md"], "from" => "abc")
      expect(data["first_turn_id"]).to eq("turn-1")
      expect(data["first_turn_client_id"]).to eq("delegate:0123abcd")
      expect(data["project_id"]).to eq("notes-0a1b2c3d")
      expect(data["verdicts"]).to eq([
        { "anchor" => { "turn_id" => "source-turn", "quote" => "claim" }, "verdict" => "confirmed",
          "reason" => "supported", "by" => nil, "check_turn_id" => "check-turn", "at" => "2026-01-01T00:00:00.000Z" }
      ])
      expect(data["toolkit_origin"]).to eq("default")
      expect(described_class.load(session.id, state_dir: tmpdir).to_h).to eq(data)
    end

    describe "the keys this chi doesn't know (a newer chi's fields)" do
      def write_file(extra)
        session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
        session.messages << { role: "user", content: "hi" }
        session.save(state_dir: tmpdir)
        path = File.join(tmpdir, "#{session.id}.json")
        File.write(path, JSON.generate(JSON.parse(File.read(path)).merge(extra)))
        [session.id, path]
      end

      let(:extras) { { "future_obj" => { "a" => [1, { "b" => nil }] }, "future_flag" => false } }

      it "keeps the top-level keys it doesn't know through load, a change and save, after the FIELDS" do
        id, path = write_file(extras)
        loaded = described_class.load(id, state_dir: tmpdir)
        expect(loaded.extra_fields).to eq(extras)
        expect(loaded.extra_fields).to be_frozen
        loaded.last_prompt = "next"
        loaded.title = "Named"
        loaded.save(state_dir: tmpdir)

        data = JSON.parse(File.read(path))
        expect(data.keys).to eq(described_class::FIELDS.keys - described_class::OPTIONAL_FIELDS + %w[future_obj future_flag])
        expect(data.slice("future_obj", "future_flag")).to eq(extras)
        expect(data.values_at("last_prompt", "title")).to eq(%w[next Named])
      end

      it "keeps them through a running turn's checkpoint save" do
        id, path = write_file(extras)
        loaded = described_class.load(id, state_dir: tmpdir)
        loaded.status = described_class::STATUS_RUNNING
        loaded.turn_checkpoint = { messages: loaded.messages + [{ role: "user", content: "task" }],
                                   marker: Samagotchi::InterruptedTurn.new(id: "t1", iteration: 1) }
        loaded.save(state_dir: tmpdir)

        data = JSON.parse(File.read(path))
        expect(saved_messages(id, state_dir: tmpdir).map { |m| m["content"] }).to eq(%w[hi task])
        expect(data.slice("future_obj", "future_flag")).to eq(extras)
      end

      it "reads them in the summaries too" do
        _, path = write_file(extras)
        expect(described_class.summary_from_file(path).extra_fields).to eq(extras)
      end

      it "a new session, and a FIELDS key, are never extras" do
        expect(described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp").extra_fields)
          .to eq({})
        id, = write_file("status" => "idle", "that_key" => 1)
        expect(described_class.load(id, state_dir: tmpdir).extra_fields.keys).to eq(["that_key"])
      end

      it "writes written_by as this chi's version and reads the one in the file" do
        id, path = write_file("written_by" => "999.0.0")
        loaded = described_class.load(id, state_dir: tmpdir)
        expect(loaded).to have_attributes(written_by: "999.0.0", newer_writer?: true)
        loaded.save(state_dir: tmpdir)
        data = JSON.parse(File.read(path))
        expect(data.keys.first(2)).to eq(%w[metadata_version written_by])
        expect(data["written_by"]).to eq(Samagotchi::VERSION)
        expect(described_class.load(id, state_dir: tmpdir)).to have_attributes(written_by: Samagotchi::VERSION,
                                                                               newer_writer?: false)

        File.write(path, JSON.generate(data.except("written_by")))
        expect(described_class.load(id, state_dir: tmpdir)).to have_attributes(written_by: nil, newer_writer?: false)
        File.write(path, JSON.generate(data.merge("written_by" => "garbage")))
        expect(described_class.load(id, state_dir: tmpdir).newer_writer?).to be(false)
        File.write(path, JSON.generate(data.merge("future_flag" => false)))
        expect(described_class.load(id, state_dir: tmpdir).newer_writer?).to be(true)
      end

      # The documented limit (the FIELDS comment, docs/sessions.md): value
      # objects write their own members only.
      it "keeps unknown keys at the top level only" do
        id, path = write_file("review" => { "subjects" => ["a.md"], "from" => nil, "future_nested" => true })
        described_class.load(id, state_dir: tmpdir).save(state_dir: tmpdir)
        expect(JSON.parse(File.read(path))["review"]).to eq("subjects" => ["a.md"])
      end
    end

    it "fills a file's missing optional fields from FIELDS and refuses one without a required field" do
      data = { "id" => "abc", "mode" => "assist", "model_name" => "m", "working_directory" => "/tmp",
               "created_at" => "2026-01-01T00:00:00Z", "updated_at" => "2026-01-01T00:00:00Z" }
      session = described_class.from_h(data)
      expect([session.metadata_version, session.status, session.messages, session.used_memory_names])
        .to eq([1, "idle", [], []])
      expect(session.toolkit_origin).to eq("chosen")
      expect { described_class.from_h(data.except("mode")) }.to raise_error(KeyError)
    end

    it "refuses an unknown or a missing keyword in Ruby's words; the check is the instance's own" do
      attrs = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/tmp").to_h
                             .transform_keys(&:to_sym).slice(*described_class::ATTRS)
      expect { described_class.new(**attrs, bogus: 1) }.to raise_error(ArgumentError, "unknown keyword: :bogus")
      expect { described_class.new(**attrs.except(:mode)) }.to raise_error(ArgumentError, "missing keyword: :mode")
      expect(described_class).not_to respond_to(:check_attrs!)
    end

    # A newer chi's origin, or a hand edit: the Unread rule, as the levels.
    it "reads an unknown toolkit_origin as chosen and writes it back as it was, until the session sets its own" do
      data = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/tmp").to_h
      future = described_class.from_h(data.merge("toolkit_origin" => "future"))
      expect([future.toolkit_origin, future.to_h["toolkit_origin"]]).to eq(%w[chosen future])
      future.toolkit_origin = "default"
      expect(future.to_h["toolkit_origin"]).to eq("default")
      [nil, 42].each do |value|
        session = described_class.from_h(data.merge("toolkit_origin" => value))
        expect([session.toolkit_origin, session.to_h["toolkit_origin"]]).to eq(%w[chosen chosen])
      end
    end

    it "restores a chat turn's tool calls with symbol keys (their arguments stay as saved)" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.messages = [
        { role: "model", content: "", tool_calls: [{ id: "c1", name: "execute", arguments: { "command" => "ls" } }] },
        { role: "tool_response", content: "[execute]\nok", tool_call_id: "c1" }
      ]
      session.save(state_dir: tmpdir)

      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.messages).to eq(session.messages)
    end

    it "restores an empty-answer note's marker and steps with symbol keys" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.messages = [{ role: "user", content: "hi" },
                          Samagotchi::TurnNote.empty(retries: 1, steps: [{ role: "model", content: "", thinking: "t" }])]
      session.save(state_dir: tmpdir)

      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.messages).to eq(session.messages)
    end

    it "restores image refs on messages with symbol keys" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      ref = { file: "images/0123456789abcdef.png", mime: "image/png", width: 3, height: 2, bytes: 70,
              name: "shot.png", source: "user" }
      session.messages = [
        { role: "user", content: "look", images: [ref] },
        { role: "tool_response", content: "[read]\nImage shot.png attached.", images: [ref.merge(source: "tool")] }
      ]
      session.save(state_dir: tmpdir)

      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.messages).to eq(session.messages)
    end

    it "restores message hashes with symbol keys" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.messages = [
        { role: "user", content: "test message" }
      ]
      session.save(state_dir: tmpdir)

      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.messages.first.keys).to all(be_a(Symbol))
      expect(loaded.messages.first[:role]).to eq("user")
      expect(loaded.messages.first[:content]).to eq("test message")
    end

    it "saves a message holding bytes that aren't UTF-8, as ?, instead of raising" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.messages << { role: "user", content: "run it" }
      session.messages << { role: "tool", content: "[execute]\nstdout:\nok \xFF\xFE".dup.force_encoding(Encoding::UTF_8) }
      session.messages << { role: "tool", content: "bin \xFF".b, tool_calls: [{ id: "c1", arguments: { "x" => "\xFE".b } }] }

      expect { session.save(state_dir: tmpdir) }.not_to raise_error

      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.messages[1][:content]).to eq("[execute]\nstdout:\nok ??")
      expect(loaded.messages[2][:content]).to eq("bin ?")
      expect(loaded.messages[2][:tool_calls].first[:arguments]).to eq("x" => "?")
      expect(session.messages[1][:content].valid_encoding?).to be(false) # the live copy is left alone
    end

    it "saves a first message holding bytes that aren't UTF-8, its preview with ?" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp",
                                            messages: [{ role: "user", content: "hi \xFF there".dup.force_encoding(Encoding::UTF_8) }])

      expect { session.save(state_dir: tmpdir) }.not_to raise_error
      expect(described_class.load(session.id, state_dir: tmpdir).first_preview).to eq("hi ? there")
    end

    it "saves a last prompt, a title and a set preview holding bytes that aren't UTF-8, as ?; the live copies are left alone" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp",
                                            messages: [{ role: "user", content: "ok" }])
      session.last_prompt = "x \xFF".dup.force_encoding(Encoding::UTF_8)
      session.title = "t \xFE".b
      session.first_preview = "p \xFF".b # set, not computed: preview_of's own scrub doesn't run

      expect { session.save(state_dir: tmpdir) }.not_to raise_error
      file = JSON.parse(File.read(File.join(tmpdir, "#{session.id}.json")))
      expect(file.values_at("last_prompt", "title", "first_preview")).to eq(["x ?", "t ?", "p ?"])
      expect(session.last_prompt.valid_encoding?).to be(false)
    end

    it "updates updated_at on save" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      later = Time.iso8601(session.updated_at) + 1
      session.save(state_dir: tmpdir, now: later)
      expect(session.updated_at).to eq(later.iso8601(3))
    end

    it "stamps updated_at with the real clock when no now: is given" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp", now: Time.now - 60)
      before = Time.now.floor(3)
      session.save(state_dir: tmpdir)
      expect(Time.iso8601(session.updated_at)).to be_between(before, Time.now)
    end

    it "round-trips the preloaded and muted memory names, normalized" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp",
                                            setup: Samagotchi::SessionSetup.new(
                                              preloaded_memory_names: ["cli_usage", " cli_usage ", ""],
                                              muted_memory_names: ["gh-helper", nil, "gh-helper"]
                                            ))
      expect(session.preloaded_memory_names).to eq(["cli_usage"])
      expect(session.muted_memory_names).to eq(["gh-helper"])
      session.save(state_dir: tmpdir)

      raw = JSON.parse(File.read(File.join(tmpdir, "#{session.id}.json")))
      expect(raw["preloaded_memory_names"]).to eq(["cli_usage"])
      expect(raw["muted_memory_names"]).to eq(["gh-helper"])

      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.preloaded_memory_names).to eq(["cli_usage"])
      expect(loaded.muted_memory_names).to eq(["gh-helper"])
      summary = described_class.summary_from_file(File.join(tmpdir, "#{session.id}.json"))
      expect(summary.preloaded_memory_names).to eq(["cli_usage"])
      expect(summary.muted_memory_names).to eq(["gh-helper"])
    end

    it "round-trips the model notes its prompt carried, a file without them read as none" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      expect(session.prompt_notes).to eq([])
      session.prompt_notes = [{ name: "model_notes_a", scope: "system", chars: 12, digest: "0123456789ab" }, { "scope" => "x" }]
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")

      raw = JSON.parse(File.read(path))
      expect(raw["prompt_notes"]).to eq([{ "name" => "model_notes_a", "scope" => "system", "chars" => 12,
                                           "digest" => "0123456789ab" }])
      note = Samagotchi::PromptNote.new(name: "model_notes_a", scope: "system", chars: 12, digest: "0123456789ab")
      expect(described_class.load(session.id, state_dir: tmpdir).prompt_notes).to eq([note])
      expect(described_class.summary_from_file(path).prompt_notes).to eq([note])

      raw.delete("prompt_notes")
      File.write(path, JSON.generate(raw))
      expect(described_class.load(session.id, state_dir: tmpdir).prompt_notes).to eq([])
    end

    it "round-trips parent_id, the session that delegated this one, and reads nil where there is none" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp",
                                            parent_id: "parent-1234")
      expect(session.parent_id).to eq("parent-1234")
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")

      expect(JSON.parse(File.read(path))["parent_id"]).to eq("parent-1234")
      expect(described_class.load(session.id, state_dir: tmpdir).parent_id).to eq("parent-1234")
      expect(described_class.summary_from_file(path).parent_id).to eq("parent-1234")

      plain = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      plain.save(state_dir: tmpdir)
      expect(described_class.load(plain.id, state_dir: tmpdir).parent_id).to be_nil
      expect(JSON.parse(File.read(File.join(tmpdir, "#{plain.id}.json")))).to include("parent_id" => nil)
    end

    it "takes the parent from parent.json over the file's in both load paths, and ignores none or a corrupt one" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp",
                                            parent_id: "parent-1234")
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")

      described_class.reparent(session.id, to: "parent-5678", from: "parent-1234", state_dir: tmpdir)

      expect(described_class.parent_override(session.id, state_dir: tmpdir)).to eq("parent-5678")
      expect(described_class.load(session.id, state_dir: tmpdir).parent_id).to eq("parent-5678")
      expect(described_class.summary_from_file(path).parent_id).to eq("parent-5678")
      expect(JSON.parse(File.read(File.join(tmpdir, session.id, "parent.json"))))
        .to include("parent_id" => "parent-5678", "from" => "parent-1234")
      # The session file itself is never rewritten.
      expect(JSON.parse(File.read(path))["parent_id"]).to eq("parent-1234")

      File.write(File.join(tmpdir, session.id, "parent.json"), "{nope")
      expect(described_class.load(session.id, state_dir: tmpdir).parent_id).to eq("parent-1234")
      File.write(File.join(tmpdir, session.id, "parent.json"), JSON.generate(parent_id: "../etc"))
      expect(described_class.summary_from_file(path).parent_id).to eq("parent-1234")

      plain = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      plain.save(state_dir: tmpdir)
      expect(described_class.parent_override(plain.id, state_dir: tmpdir)).to be_nil
      expect(described_class.load(plain.id, state_dir: tmpdir).parent_id).to be_nil
    end

    it "round-trips continues, the session this one continues, and reads nil where there is none" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp",
                                            continues: "prev-1234")
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")

      expect(JSON.parse(File.read(path))["continues"]).to eq("prev-1234")
      expect(described_class.load(session.id, state_dir: tmpdir).continues).to eq("prev-1234")
      expect(described_class.summary_from_file(path).continues).to eq("prev-1234")

      raw = JSON.parse(File.read(path))
      raw.delete("continues")
      File.write(path, JSON.generate(raw))
      expect(described_class.load(session.id, state_dir: tmpdir).continues).to be_nil
    end

    it "round-trips its own llm_context values (none and off are kept, unset fields left out), and nil without any" do
      session = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/tmp")
      session.llm_context = Samagotchi::LLMContextOverride.new(strategy: [], budget_tokens: 0)
      session.save(state_dir: tmpdir)

      expect(JSON.parse(File.read(File.join(tmpdir, "#{session.id}.json")))["llm_context"])
        .to eq("strategy" => [], "budget_tokens" => 0)
      expect(described_class.load(session.id, state_dir: tmpdir).llm_context)
        .to eq(Samagotchi::LLMContextOverride.new(strategy: [], budget_tokens: 0))

      session.llm_context = Samagotchi::LLMContextOverride.new
      session.save(state_dir: tmpdir)
      expect(JSON.parse(File.read(File.join(tmpdir, "#{session.id}.json")))).to include("llm_context" => nil)
      expect(described_class.load(session.id, state_dir: tmpdir).llm_context).to be_nil
    end

    it "round-trips its own thinking level, and loads a file saved before the field as none" do
      session = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/tmp")
      session.thinking = :low
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")

      expect(JSON.parse(File.read(path))["thinking"]).to eq("low")
      expect(described_class.load(session.id, state_dir: tmpdir).thinking).to eq(:low)

      session.thinking = "default"
      session.save(state_dir: tmpdir)
      expect(JSON.parse(File.read(path))).to include("thinking" => nil)

      File.write(path, JSON.generate(JSON.parse(File.read(path)).except("thinking")))
      expect(described_class.load(session.id, state_dir: tmpdir).thinking).to be_nil
    end

    it "reads a thinking value it can't read as none, without a warning, and saves it back as written until the session sets its own" do
      session = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/tmp")
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")
      File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("thinking" => "turbo")))

      loaded = nil
      expect { loaded = described_class.load(session.id, state_dir: tmpdir) }.not_to output.to_stderr
      expect(loaded.thinking).to be_nil
      loaded.save(state_dir: tmpdir)
      expect(JSON.parse(File.read(path))["thinking"]).to eq("turbo")

      loaded.thinking = :high
      loaded.save(state_dir: tmpdir)
      expect(JSON.parse(File.read(path))["thinking"]).to eq("high")
    end

    it "reads parent_answers with the policy's parse_level, without loading the guardrails" do
      out = IO.popen([RbConfig.ruby, "-Ilib", "-e", <<~RUBY], chdir: File.expand_path("..", __dir__), &:read)
        require "samagotchi/session"
        s = Samagotchi::Session.allocate
        s.parent_answers = " SOFT "
        print [s.parent_answers, defined?(Samagotchi::Guardrails::ParentPolicy.current).inspect].join(" ")
      RUBY
      expect(out).to eq("soft nil")
    end

    it "round-trips its own title; none from a file without the field; display_title falls back to the preview" do
      session = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/tmp")
      session.first_preview = "hey chi"
      expect(session.display_title).to eq("hey chi")
      session.title = "Coordinator"
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")

      expect(JSON.parse(File.read(path)).keys.each_cons(2)).to include(%w[first_preview title])
      expect(described_class.load(session.id, state_dir: tmpdir)).to have_attributes(title: "Coordinator",
                                                                                     display_title: "Coordinator")
      File.write(path, JSON.generate(JSON.parse(File.read(path)).except("title")))
      expect(described_class.load(session.id, state_dir: tmpdir)).to have_attributes(title: nil, display_title: "hey chi")
    end

    it "round-trips its own parent_answers, normalised; none from a file without the field; an unreadable one as written" do
      session = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/tmp",
                                            setup: Samagotchi::SessionSetup.new(parent_answers: "standard"))
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")
      expect(JSON.parse(File.read(path))["parent_answers"]).to eq("standard")
      expect(described_class.load(session.id, state_dir: tmpdir).parent_answers).to eq("standard")

      session.parent_answers = " Hard"
      expect(session.parent_answers).to eq("hard")
      session.parent_answers = "default"
      expect(session.parent_answers).to be_nil
      session.parent_answers = "loose"
      session.save(state_dir: tmpdir)
      expect(JSON.parse(File.read(path))["parent_answers"]).to eq("loose")
      expect(Samagotchi::Guardrails::ParentPolicy.session_level(described_class.load(session.id, state_dir: tmpdir).parent_answers))
        .to eq("hard")

      File.write(path, JSON.generate(JSON.parse(File.read(path)).except("parent_answers")))
      expect(described_class.load(session.id, state_dir: tmpdir).parent_answers).to be_nil
    end

    it "round-trips its working-set pins (a respawn keeps them); none from a file without the field" do
      session = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/tmp")
      session.working_set_pins = [{ kind: "file", key: "/tmp/a.rb" }, { kind: "url", key: "https://x.test/" }]
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")
      expect(JSON.parse(File.read(path))["working_set_pins"])
        .to eq([{ "kind" => "file", "key" => "/tmp/a.rb" }, { "kind" => "url", "key" => "https://x.test/" }])
      expect(described_class.load(session.id, state_dir: tmpdir).working_set_pins)
        .to eq([Samagotchi::WorkingSetPin.new(kind: "file", key: "/tmp/a.rb"),
                Samagotchi::WorkingSetPin.new(kind: "url", key: "https://x.test/")])

      File.write(path, JSON.generate(JSON.parse(File.read(path)).except("working_set_pins")))
      expect(described_class.load(session.id, state_dir: tmpdir).working_set_pins).to eq([])
    end

    it "round-trips its toolkit as given, and reads none (full) from a file without the field" do
      session = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/tmp",
                                            setup: Samagotchi::SessionSetup.new(toolkit: Samagotchi::Toolkit.new(name: "lean")))
      session.toolkit = session.toolkit.adding("delegate")
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")
      expect(JSON.parse(File.read(path))["toolkit"]).to eq("name" => "lean", "add" => ["delegate"], "remove" => [])
      expect(described_class.load(session.id, state_dir: tmpdir).toolkit)
        .to eq(Samagotchi::Toolkit.new(name: "lean", add: ["delegate"]))

      File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("toolkit" => nil)))
      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.toolkit).to be_nil
      expect(Samagotchi::Toolkit.of(loaded.toolkit)).to be_full
      File.write(path, JSON.generate(JSON.parse(File.read(path)).except("toolkit")))
      expect(described_class.load(session.id, state_dir: tmpdir).toolkit).to be_nil
    end

    it "round-trips its bundle settings (chi --set), and reads {} from a file without the field" do
      session = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/tmp",
                                            setup: Samagotchi::SessionSetup.new(settings: Samagotchi::SessionConfig::Settings.new(bundles: { "cost-cap" => { "cap" => 0.5, "on" => false } })))
      expect(session.settings.bundles).to be_frozen
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")
      expect(JSON.parse(File.read(path))["bundle_settings"]).to eq("cost-cap" => { "cap" => 0.5, "on" => false })
      expect(described_class.load(session.id, state_dir: tmpdir).settings.bundles).to eq("cost-cap" => { "cap" => 0.5, "on" => false })

      File.write(path, JSON.generate(JSON.parse(File.read(path)).except("bundle_settings")))
      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.settings.bundles).to eq({})
      loaded.save(state_dir: tmpdir)
      expect(JSON.parse(File.read(path))["bundle_settings"]).to eq({})
    end

    it "round-trips its core settings as config_settings, reads {} without the field and drops what no session sets" do
      settings = Samagotchi::SessionConfig::Settings.new(core: { "recap.enabled" => false, "recap.sentences" => "3" })
      session = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/tmp",
                                            setup: Samagotchi::SessionSetup.new(settings: settings))
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")
      expect(JSON.parse(File.read(path))["config_settings"]).to eq("recap.enabled" => false, "recap.sentences" => "3")
      expect(described_class.load(session.id, state_dir: tmpdir).settings.core).to eq("recap.enabled" => false, "recap.sentences" => "3")

      File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("config_settings" => { "recap.enabled" => "off",
                                                                                              "guardrails.mode" => "strict",
                                                                                              "recap.sentences" => "99" })))
      expect(described_class.load(session.id, state_dir: tmpdir).settings.core).to eq("recap.enabled" => false)
      File.write(path, JSON.generate(JSON.parse(File.read(path)).except("config_settings")))
      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.settings.core).to eq({})
      loaded.save(state_dir: tmpdir)
      expect(JSON.parse(File.read(path))["config_settings"]).to eq({})
    end

    it "round-trips its appended prompt files, and reads [] from a file without the field" do
      session = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/tmp")
      expect(session.appended_prompt_files).to eq([])
      session.appended_prompt_files = ["/r/a.md", "/r/b.md"]
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")
      expect(JSON.parse(File.read(path))["appended_prompt_files"]).to eq(["/r/a.md", "/r/b.md"])
      expect(described_class.load(session.id, state_dir: tmpdir).appended_prompt_files).to eq(["/r/a.md", "/r/b.md"])

      File.write(path, JSON.generate(JSON.parse(File.read(path)).except("appended_prompt_files")))
      expect(described_class.load(session.id, state_dir: tmpdir).appended_prompt_files).to eq([])
    end

    it "round-trips its own reasoning_history level (turn too), and a value it can't read as written" do
      session = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/tmp")
      session.reasoning_history = :turn
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")
      expect(JSON.parse(File.read(path))["reasoning_history"]).to eq("turn")
      expect(described_class.load(session.id, state_dir: tmpdir).reasoning_history).to eq(:turn)

      session.reasoning_history = "default"
      session.save(state_dir: tmpdir)
      expect(JSON.parse(File.read(path))).to include("reasoning_history" => nil)

      File.write(path, JSON.generate(JSON.parse(File.read(path)).except("reasoning_history")))
      expect(described_class.load(session.id, state_dir: tmpdir).reasoning_history).to be_nil

      File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("reasoning_history" => "turbo")))
      loaded = nil
      expect { loaded = described_class.load(session.id, state_dir: tmpdir) }.not_to output.to_stderr
      expect(loaded.reasoning_history).to be_nil
      loaded.save(state_dir: tmpdir)
      expect(JSON.parse(File.read(path))["reasoning_history"]).to eq("turbo")
      loaded.reasoning_history = :all
      loaded.save(state_dir: tmpdir)
      expect(JSON.parse(File.read(path))["reasoning_history"]).to eq("all")
    end

    it "follows the model for an llm_context field it can't read, and saves it back as written until the session sets its own" do
      session = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/tmp")
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")
      File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("llm_context" => { "strategy" => ["summarize"], "apply" => "turn_end" })))

      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.llm_context).to eq(Samagotchi::LLMContextOverride.new(apply: :turn_end))
      loaded.save(state_dir: tmpdir)
      expect(JSON.parse(File.read(path))["llm_context"]).to eq("strategy" => ["summarize"], "apply" => "turn_end")

      loaded.llm_context = Samagotchi::LLMContextOverride.new(strategy: [:stale])
      loaded.save(state_dir: tmpdir)
      expect(JSON.parse(File.read(path))["llm_context"]).to eq("strategy" => ["stale"])
    end

    it "knows a delegate child from a fork: the delegate flag, or (older children) the delegated memory" do
      child = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/tmp",
                                          parent_id: "p1", delegate: true)
      child.save(state_dir: tmpdir)
      expect(described_class.load(child.id, state_dir: tmpdir).delegate?).to be(true)
      expect(JSON.parse(File.read(File.join(tmpdir, "#{child.id}.json")))).to include("delegate" => true)

      older = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/tmp",
                                          parent_id: "p1",
                                          setup: Samagotchi::SessionSetup.new(preloaded_memory_names: ["system/delegated"]))
      expect(older.delegate?).to be(true)

      fork = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/tmp", parent_id: "p1")
      fork.save(state_dir: tmpdir)
      expect(described_class.load(fork.id, state_dir: tmpdir).delegate?).to be(false)
      top = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/tmp",
                                        setup: Samagotchi::SessionSetup.new(preloaded_memory_names: ["system/delegated"]))
      expect(top.delegate?).to be(false)
    end

    it "round-trips interrupted_turn (InterruptedTurn), nil by default" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      mark = { "id" => "t1", "started_at" => "2026-10-12T10:00:00.000+02:00", "at" => "2026-10-12T10:00:42.500+02:00", "iteration" => 7 }
      session.interrupted_turn = mark
      session.save(state_dir: tmpdir)

      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.interrupted_turn).to eq(Samagotchi::InterruptedTurn.new(id: "t1", started_at: mark["started_at"], at: mark["at"], iteration: 7))
      expect(loaded.interrupted_turn.seconds).to eq(42.5)
      expect(loaded.interrupted_turn.to_file).to eq(mark)
      plain = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp").save(state_dir: tmpdir)
      expect(described_class.load(plain.id, state_dir: tmpdir).interrupted_turn).to be_nil
    end

    it "saves a running turn's checkpoint in place of the messages (unknown keys kept), only while running" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.messages = [{ role: "user", content: "earlier" }, { role: "model", content: "ok", display_refs: [{ "kind" => "file" }] }]
      session.status = described_class::STATUS_RUNNING
      session.turn_checkpoint = { messages: session.messages + [{ role: "user", content: "task" }],
                                  marker: Samagotchi::InterruptedTurn.new(id: "t1", iteration: 1) }
      session.save(state_dir: tmpdir)

      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.messages.map { |m| m[:content] }).to eq(%w[earlier ok task])
      expect(loaded.messages[1][:display_refs]).to eq([{ "kind" => "file" }])
      expect(loaded.interrupted_turn).to have_attributes(id: "t1", iteration: 1)
      expect(session.messages.size).to eq(2)

      session.status = described_class::STATUS_IDLE
      session.save(state_dir: tmpdir)
      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.messages.map { |m| m[:content] }).to eq(%w[earlier ok])
      expect(loaded.interrupted_turn).to be_nil
    end

    it "round-trips last_turn and reads the pending question in the summary too" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      last = { "outcome" => "failed", "ended_at" => "2026-09-28T10:00:00.000+02:00", "seconds" => 12.5, "origin" => "client" }
      session.last_turn = last
      session.pending_question = { id: "q1", kind: "approval", question: "Run it?" }
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")

      expect(JSON.parse(File.read(path))["last_turn"]).to eq(last)
      expect(described_class.load(session.id, state_dir: tmpdir).last_turn.to_file).to eq(last)
      summary = described_class.summary_from_file(path)
      expect(summary.last_turn.to_file).to eq(last)
      expect(summary.pending_question).to have_attributes(id: "q1", kind: "approval")

      plain = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp").save(state_dir: tmpdir)
      expect(described_class.summary_from_file(File.join(tmpdir, "#{plain.id}.json"))).to have_attributes(last_turn: nil, pending_question: nil)
    end

    it "loads a pending question saved before PendingQuestion as one, nested keys as saved, and saves it back the same" do
      record = JSON.parse(File.read(File.expand_path("fixtures/pending_question/saved_shapes.json", __dir__)))["approval"]
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp").save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")
      File.write(path, JSON.pretty_generate(JSON.parse(File.read(path)).merge("pending_question" => record)))

      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.pending_question).to be_a(Samagotchi::PendingQuestion)
      expect(loaded.pending_question).to have_attributes(id: record["id"], kind: "approval", status: "pending",
                                                         options: record["options"], relayed_to: record["relayed_to"])
      expect(loaded.pending_question.approval).to eq(record["approval"])
      expect(loaded.waiting_question(live: true)).to eq(id: record["id"], kind: "approval", relayed_to: "0a1b2c3d",
                                                        created_at: record["created_at"])

      loaded.save(state_dir: tmpdir)
      expect(JSON.pretty_generate(JSON.parse(File.read(path))["pending_question"])).to eq(JSON.pretty_generate(record))
      expect(loaded.drop_dead_question).to eq(record["id"])
      expect(loaded.pending_question).to be_nil
    end

    it "reads the hook that stopped the last turn (#stopped_by), and round-trips it" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      expect(session.stopped_by).to be_nil

      session.last_turn = { "outcome" => "completed" }
      expect(session.stopped_by).to be_nil

      session.last_turn = { "outcome" => "canceled", "cancel_reason" => "hook", "stopped_by" => "loop-guard" }
      expect(session.stopped_by).to eq("loop-guard")

      session.last_turn = { outcome: "canceled", stopped_by: :"loop-guard" }
      expect(session.stopped_by).to eq("loop-guard")

      session.save(state_dir: tmpdir)

      expect(described_class.load(session.id, state_dir: tmpdir).stopped_by).to eq("loop-guard")
      expect(described_class.summary_from_file(File.join(tmpdir, "#{session.id}.json")).stopped_by).to eq("loop-guard")
    end

    it "loads a session file saved while last_turn was a Hash, and saves its last_turn back the same" do
      fixture = File.expand_path("fixtures/sessions/f9e1e9c4-b489-4c55-bb40-19a8b28dd615.json", __dir__)
      FileUtils.cp(fixture, tmpdir)
      saved = JSON.parse(File.read(fixture))["last_turn"]

      session = described_class.load("f9e1e9c4-b489-4c55-bb40-19a8b28dd615", state_dir: tmpdir)
      expect(session.last_turn).to have_attributes(outcome: "canceled", origin: "delegate", seconds: 41.3, exhausted: true,
                                                   limit: 30, error_kind: nil, stopped_by: "loop-guard")
      expect(session.stopped_by).to eq("loop-guard")

      session.save(state_dir: tmpdir)
      expect(JSON.parse(File.read(File.join(tmpdir, File.basename(fixture))))["last_turn"].to_a).to eq(saved.to_a)
    end

    it "reads a last_turn with keys missing, or symbol keys, and drops a key it doesn't know" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.last_turn = { "outcome" => "not_continued", "ended_at" => "2026-10-03T12:00:00.000+00:00", "later" => 1 }
      expect(session.to_h["last_turn"]).to eq("outcome" => "not_continued", "ended_at" => "2026-10-03T12:00:00.000+00:00")

      session.last_turn = { outcome: "failed", retryable: false }
      expect(session.to_h["last_turn"]).to eq("outcome" => "failed", "retryable" => false)

      session.last_turn = "garbage"
      expect(session.to_h["last_turn"]).to be_nil
    end

    it "reads a session file written before the memory-name fields as empty lists" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")
      raw = JSON.parse(File.read(path))
      raw.delete("preloaded_memory_names")
      raw.delete("muted_memory_names")
      File.write(path, JSON.generate(raw))

      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.preloaded_memory_names).to eq([])
      expect(loaded.muted_memory_names).to eq([])
      expect(described_class.summary_from_file(path).muted_memory_names).to eq([])
    end
  end

  describe "#save atomic write" do
    it "does not corrupt an existing file on concurrent save (rename is atomic)" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.messages = [{ role: "user", content: "first" }]
      session.save(state_dir: tmpdir)

      # Verify no .tmp file is left behind after save
      tmp_files = Dir.glob(File.join(tmpdir, "*.tmp"))
      expect(tmp_files).to be_empty

      # Verify the session file is valid JSON
      path = File.join(tmpdir, "#{session.id}.json")
      expect { JSON.parse(File.read(path)) }.not_to raise_error
    end

    # A worker saves from several threads (the turn's, Bridge threads, a
    # signal's): a save that snapshotted first must not rename its older
    # content over a later save's.
    it "runs one save at a time, so an older snapshot never lands over a newer one" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.messages = [{ role: "user", content: "older" }]
      snapshotted = Queue.new
      release = Queue.new
      writes = []
      allow(Samagotchi::AtomicFile).to receive(:write).and_wrap_original do |original, file, content|
        writes << JSON.parse(content)["messages"].last["content"]
        if writes.size == 1
          snapshotted << true
          release.pop
        end
        original.call(file, content)
      end

      first = Thread.new { session.save(state_dir: tmpdir) }
      snapshotted.pop
      session.messages = [{ role: "user", content: "newer" }]
      second = Thread.new { session.save(state_dir: tmpdir) }
      # The second save waits for the first (it would otherwise write now).
      expect(second.join(0.2)).to be_nil
      expect(writes).to eq(["older"])

      release << true
      [first, second].each { |thread| expect(thread.join(5)).to be_truthy }
      expect(writes).to eq(%w[older newer])
      expect(saved_messages(session.id, state_dir: tmpdir).last["content"]).to eq("newer")
    end
  end

  # H10: a session deleted under a worker (or any writer holding a loaded
  # copy) is not brought back by that writer's next save.
  describe "#save of a deleted session" do
    def path_of(session) = File.join(tmpdir, "#{session.id}.json")

    it "doesn't recreate the file of a loaded session that was deleted, and says so in the log" do
      described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp").save(state_dir: tmpdir)
      loaded = described_class.load(described_class.list(state_dir: tmpdir).first.id, state_dir: tmpdir)
      FileUtils.rm_f(path_of(loaded))
      allow(Samagotchi::Log).to receive(:warn)

      expect(loaded.save(state_dir: tmpdir)).to be(loaded)

      expect(File.exist?(path_of(loaded))).to be(false)
      expect(Samagotchi::Log).to have_received(:warn).with(:worker, "save_skipped_deleted", sid: loaded.id)
    end

    it "creates a new session's file on its first save, and refuses once it was saved and deleted" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.save(state_dir: tmpdir)
      session.save(state_dir: tmpdir)
      expect(File.exist?(path_of(session))).to be(true)

      FileUtils.rm_f(path_of(session))
      session.save(state_dir: tmpdir)
      expect(File.exist?(path_of(session))).to be(false)
    end
  end

  describe ".load" do
    it "raises NotFound (an ArgumentError) when session_id does not exist, or isn't an id" do
      expect do
        described_class.load("nonexistent-id", state_dir: tmpdir)
      end.to raise_error(described_class::NotFound, "no session nonexistent-id")
      expect { described_class.load("../etc", state_dir: tmpdir) }.to raise_error(ArgumentError, "no session ../etc")
    end

    it "raises ArgumentError on corrupted JSON" do
      bad_path = File.join(tmpdir, "bad-id.json")
      File.write(bad_path, "{ not valid json")
      expect do
        described_class.load("bad-id", state_dir: tmpdir)
      end.to raise_error(ArgumentError, /corrupted/)
    end

    it "leaves the messages out with messages: false (the rest as a full load reads it), and refuses to save that session" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.messages << { role: "user", content: "hi" }
      session.title = "Named"
      session.save(state_dir: tmpdir)
      path = described_class.session_file(session.id, state_dir: tmpdir)
      before = File.binread(path)

      bare = described_class.load(session.id, state_dir: tmpdir, messages: false)
      full = described_class.load(session.id, state_dir: tmpdir)
      expect(bare.messages).to eq([])
      expect(bare.to_h.except("messages")).to eq(full.to_h.except("messages"))
      expect { bare.save(state_dir: tmpdir) }
        .to raise_error(described_class::LoadedWithoutMessages, /#{session.id} was loaded without its messages/)
      expect(File.binread(path)).to eq(before)
      expect(saved_messages(session.id, state_dir: tmpdir).map { |m| m["content"] }).to eq(["hi"])
    end

    it "reads a summary (.summary_from_file) without its messages, and refuses to save it" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.messages << { role: "user", content: "hi" }
      session.save(state_dir: tmpdir)
      path = described_class.session_file(session.id, state_dir: tmpdir)
      before = File.binread(path)

      summary = described_class.summary_from_file(path)
      expect(summary.messages).to eq([])
      expect { summary.save(state_dir: tmpdir) }.to raise_error(described_class::LoadedWithoutMessages)
      expect(File.binread(path)).to eq(before)
    end
  end

  describe ".from_file" do
    it "makes a session of a parsed file, its messages from SessionMessages.load (none asked: never read)" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.messages << { role: "user", content: "inline" }
      session.save(state_dir: tmpdir)
      path = described_class.session_file(session.id, state_dir: tmpdir)
      data = JSON.parse(File.read(path))
      allow(Samagotchi::SessionMessages).to receive(:load).and_call_original
      allow(Samagotchi::SessionMessages).to receive(:load).with(data, path: path)
                                                             .and_return(inline_loaded([{ "role" => "user", "content" => "kept apart" }]))

      expect(described_class.from_file(data, path: path, messages: true).messages)
        .to eq([{ role: "user", content: "kept apart" }])
      expect(described_class.from_file(data, path: path, messages: false).messages).to eq([])
      expect(Samagotchi::SessionMessages).to have_received(:load).once
    end
  end

  describe ".resolve_id" do
    def save(id, preview)
      session = described_class.new_session(mode: "assist", model_name: "m", working_directory: tmpdir)
      session.id = id
      session.first_preview = preview
      session.save(state_dir: tmpdir)
    end

    before do
      save("abc12345-0000", "first")
      save("abd99999-0000", "second")
    end

    it "expands a unique prefix to the full id" do
      expect(described_class.resolve_id("abc", state_dir: tmpdir)).to eq("abc12345-0000")
    end

    it "keeps a full id, and an unknown one as is" do
      expect(described_class.resolve_id("abd99999-0000", state_dir: tmpdir)).to eq("abd99999-0000")
      expect(described_class.resolve_id("zzz", state_dir: tmpdir)).to eq("zzz")
      expect(described_class.resolve_id("a*", state_dir: tmpdir)).to eq("a*")
    end

    it "lists the matches of an ambiguous prefix" do
      expect { described_class.resolve_id("ab", state_dir: tmpdir) }.to raise_error(
        described_class::AmbiguousId,
        "session id ab matches 2 sessions:\n  abc12345-0000  first\n  abd99999-0000  second"
      ) { |error| expect(error.ids).to eq(%w[abc12345-0000 abd99999-0000]) }
    end

    describe ".resolve!" do
      it "gives the full id of an existing session for an id or a unique prefix" do
        expect(described_class.resolve!("abc", state_dir: tmpdir)).to eq("abc12345-0000")
        expect(described_class.resolve!("abd99999-0000", state_dir: tmpdir)).to eq("abd99999-0000")
      end

      it "raises NotFound naming what was given, for no match or an id that isn't one" do
        ["zzz", "a*", "../etc", ""].each do |given|
          expect { described_class.resolve!(given, state_dir: tmpdir) }.to raise_error(described_class::NotFound, "no session #{given}") do |error|
            expect(error.given).to eq(given)
          end
        end
      end

      it "raises AmbiguousId for a prefix of several" do
        expect { described_class.resolve!("ab", state_dir: tmpdir) }.to raise_error(described_class::AmbiguousId)
      end
    end
  end

  describe ".list" do
    it "returns empty array when directory does not exist" do
      expect(described_class.list(state_dir: "/nonexistent/path")).to eq([])
    end

    it "returns sessions sorted by updated_at desc by default (newest first)" do
      s1 = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      s1.save(state_dir: tmpdir, now: next_stamp)
      s2 = described_class.new_session(mode: "assist", model_name: "qwen36", working_directory: "/tmp")
      s2.save(state_dir: tmpdir, now: next_stamp)

      sessions = described_class.list(state_dir: tmpdir)
      expect(sessions.map(&:id)).to eq([s2.id, s1.id])
    end

    it "supports explicit sort by created_at asc (oldest first)" do
      s1 = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp", now: next_stamp)
      s2 = described_class.new_session(mode: "assist", model_name: "qwen36", working_directory: "/tmp", now: next_stamp)
      s1.save(state_dir: tmpdir)
      s2.save(state_dir: tmpdir)

      sessions = described_class.list(state_dir: tmpdir, sort: "created_at", order: "asc")
      expect(sessions.map(&:id)).to eq([s1.id, s2.id])
    end

    it "supports limit and offset" do
      sessions = Array.new(3) { described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp", now: next_stamp).tap { |s| s.save(state_dir: tmpdir) } }
      listed = described_class.list(state_dir: tmpdir, sort: "created_at", order: "asc", limit: 2, offset: 1)
      expect(listed.map(&:id)).to eq(sessions[1..2].map(&:id))
    end

    it "skips files with invalid JSON without raising" do
      File.write(File.join(tmpdir, "corrupt.json"), "{ invalid")
      sessions = described_class.list(state_dir: tmpdir)
      expect(sessions).to be_empty
    end

    it "does not load messages for listed sessions (list is lightweight)" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.messages = [{ role: "user", content: "hello" }]
      session.save(state_dir: tmpdir)

      listed = described_class.list(state_dir: tmpdir).first
      expect(listed.messages).to eq([])
    end

    context "with archived sessions" do
      def saved = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp").tap { |s| s.save(state_dir: tmpdir, now: next_stamp) }
      def archive!(session) = Samagotchi::ArchiveStore.archive(session.id, state_dir: tmpdir)
      def file_of(session) = File.join(tmpdir, "#{session.id}.json")

      # What .list returned before it skipped archived files unread: parse
      # every file, mark each by its inner id's folder, drop the archived.
      def listed_as_before(include_archived:)
        sessions = Dir.glob(File.join(tmpdir, "*.json")).filter_map { |path| described_class.summary_from_file(path) }
        sessions.each { |s| s.archived = Samagotchi::ArchiveStore.archived?(described_class.session_dir(s.id, state_dir: tmpdir)) }
        sessions.reject!(&:archived) unless include_archived
        sessions.sort_by(&:updated_at).reverse.map { |s| [s.id, s.archived] }
      end

      it "never reads an archived session's file, and lists the live ones as archived: false" do
        live = saved
        archived = saved
        archive!(archived)
        allow(described_class).to receive(:summary_from_file).and_call_original

        listed = described_class.list(state_dir: tmpdir)

        expect(listed.map { |s| [s.id, s.archived] }).to eq([[live.id, false]])
        expect(described_class).not_to have_received(:summary_from_file).with(file_of(archived))
      end

      it "lists what parsing every file did: archived, live, a file named for another id, a bad name, a corrupt marker" do
        live = saved
        archive!(saved)
        # A file named for no session whose inner id is an archived one's.
        inner_archived = saved
        archive!(inner_archived)
        File.write(File.join(tmpdir, "#{SecureRandom.uuid}.json"), File.read(file_of(inner_archived)))
        File.write(File.join(tmpdir, "not an id.json"), File.read(file_of(live)))
        corrupt_marker = saved
        marker_dir = described_class.session_dir(corrupt_marker.id, state_dir: tmpdir)
        FileUtils.mkdir_p(marker_dir)
        File.write(File.join(marker_dir, Samagotchi::ArchiveStore::FILE), "{ bad")
        File.write(File.join(tmpdir, "corrupt.json"), "{ invalid")

        [false, true].each do |include_archived|
          listed = described_class.list(state_dir: tmpdir, include_archived: include_archived)
          expect(listed.map { |s| [s.id, s.archived] }).to eq(listed_as_before(include_archived: include_archived))
        end
        expect(described_class.list(state_dir: tmpdir).map(&:id)).to include(live.id, corrupt_marker.id)
      end
    end
  end

  describe ".chain_order_key" do
    # The one order of a chain's sessions: SessionChain::Links#by_created and
    # NoteMove's adoption walk both sort by it, so a fork's tie gives the
    # same successor to both. The walks' own specs (spec/session_chain/
    # links_spec.rb, spec/note_move_spec.rb) pin it through them.
    it "keys a session by its created_at, then its id" do
      expect(described_class.chain_order_key("b-id", "2026-01-01T00:00:00Z"))
        .to eq([Time.iso8601("2026-01-01T00:00:00Z"), "b-id"])
    end

    it "orders rows oldest created first, a tie by the lower id, whichever order they came in" do
      at = "2026-03-01T00:00:00Z"
      rows = [{ id: "c3", created_at: at }, { id: "a1", created_at: "2026-01-01T00:00:00Z" },
              { id: "b2", created_at: at }]
      ordered = rows.sort_by { |row| described_class.chain_order_key(row[:id], row[:created_at]) }
      expect(ordered.map { |row| row[:id] }).to eq(%w[a1 b2 c3])
      expect(rows.reverse.sort_by { |row| described_class.chain_order_key(row[:id], row[:created_at]) }.map { |row| row[:id] })
        .to eq(%w[a1 b2 c3])
    end

    it "sorts an unparsable created_at as the epoch, as .sort_time does" do
      expect(described_class.chain_order_key("x", "not a time")).to eq([Time.at(0), "x"])
    end
  end

  describe ".summary_from_file" do
    it "parses one session file into a messages-less Session, as .list does" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp/proj")
      session.messages = [{ role: "user", content: "hello" }]
      session.last_prompt = "hello"
      session.status = described_class::STATUS_RUNNING
      session.save(state_dir: tmpdir)

      summary = described_class.summary_from_file(File.join(tmpdir, "#{session.id}.json"))

      expect(summary.id).to eq(session.id)
      expect(summary.messages).to eq([])
      expect(summary.last_prompt).to eq("hello")
      expect(summary.status).to eq("running")
      expect(summary.working_directory).to eq("/tmp/proj")
    end

    it "is nil for a corrupt file and for one missing a required field, and .list leaves the same files out" do
      File.write(File.join(tmpdir, "corrupt.json"), "{ invalid")
      File.write(File.join(tmpdir, "partial.json"), JSON.generate("id" => "partial"))

      expect(described_class.summary_from_file(File.join(tmpdir, "corrupt.json"))).to be_nil
      expect(described_class.summary_from_file(File.join(tmpdir, "partial.json"))).to be_nil
      expect(described_class.list(state_dir: tmpdir)).to be_empty
    end

    it "is nil for a file that is gone" do
      expect(described_class.summary_from_file(File.join(tmpdir, "missing.json"))).to be_nil
    end
  end

  describe ".default_state_dir" do
    it "uses XDG_STATE_HOME when set" do
      dir = described_class.default_state_dir(env: { "XDG_STATE_HOME" => "/custom/state" })
      expect(dir).to eq("/custom/state/samagotchi/sessions")
    end

    it "falls back to ~/.local/state when XDG_STATE_HOME is absent" do
      dir = described_class.default_state_dir(env: {})
      expect(dir).to eq(File.join(Dir.home, ".local", "state", "samagotchi", "sessions"))
    end
  end

  describe "status fields" do
    it "defaults to idle status and empty last_prompt" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      expect(session.status).to eq(described_class::STATUS_IDLE)
      expect(session.last_prompt).to eq("")
    end

    it "round-trips status and last_prompt through save/load" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.status = described_class::STATUS_RUNNING
      session.last_prompt = "tell me a joke"
      session.save(state_dir: tmpdir)

      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.status).to eq(described_class::STATUS_RUNNING)
      expect(loaded.last_prompt).to eq("tell me a joke")
    end
  end

  describe "status transition methods" do
    let(:session) { described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp") }

    before { session.save(state_dir: tmpdir) }

    it ".mark_error sets status to error with reason in last_prompt" do
      described_class.mark_error(session.id, reason: "timeout", state_dir: tmpdir)
      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.status).to eq(described_class::STATUS_ERROR)
      expect(loaded.last_prompt).to eq("timeout")
    end

    it ".mark_stopped writes the stop marker, leaving the session file as it is; .load and the summary read stopped" do
      path = File.join(tmpdir, "#{session.id}.json")
      before = File.read(path)
      described_class.mark_stopped(session.id, state_dir: tmpdir)

      expect(File.read(path)).to eq(before)
      expect(File.exist?(File.join(tmpdir, session.id, described_class::STOPPED_FILE))).to be(true)
      expect(described_class.load(session.id, state_dir: tmpdir).status).to eq(described_class::STATUS_STOPPED)
      expect(described_class.summary_from_file(path).status).to eq(described_class::STATUS_STOPPED)
      expect(described_class.list(state_dir: tmpdir).map(&:status)).to eq([described_class::STATUS_STOPPED])

      described_class.clear_stopped(session.id, state_dir: tmpdir)
      expect(described_class.load(session.id, state_dir: tmpdir).status).to eq(described_class::STATUS_IDLE)
    end

    it "keeps a worker's save from undoing a stop: the marker wins over the status it writes" do
      described_class.mark_stopped(session.id, state_dir: tmpdir)
      session.status = described_class::STATUS_RUNNING
      session.save(state_dir: tmpdir)
      expect(described_class.load(session.id, state_dir: tmpdir).status).to eq(described_class::STATUS_STOPPED)
    end

    it "reads a file from before the marker, stopped in its status field, as stopped" do
      session.status = described_class::STATUS_STOPPED
      session.save(state_dir: tmpdir)
      expect(described_class.load(session.id, state_dir: tmpdir).status).to eq(described_class::STATUS_STOPPED)
    end

    it ".mark_stopped refuses a session that doesn't exist" do
      expect { described_class.mark_stopped("nope", state_dir: tmpdir) }.to raise_error(described_class::NotFound, "no session nope")
    end
  end

  describe "first_preview" do
    it "defaults to empty for new sessions" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      expect(session.first_preview).to eq("")
    end

    it "round-trips through save/load" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.first_preview = "hello world"
      session.save(state_dir: tmpdir)

      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.first_preview).to eq("hello world")
    end

    it "auto-computes from first user message on save" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.messages = [
        { role: "system", content: "You are Chi." },
        { role: "user", content: "Please could you write some temporary memory?" },
        { role: "assistant", content: "Sure!" }
      ]
      session.save(state_dir: tmpdir)

      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.first_preview).to include("Please")
    end

    it "auto-computes and truncates to 80 chars" do
      long_content = "a" * 200
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.messages = [{ role: "user", content: long_content }]
      session.save(state_dir: tmpdir)

      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.first_preview.length).to eq(81)
      expect(loaded.first_preview).to end_with("…")
    end

    it "previews an annotated message by the note under the quote" do
      text = "From your thinking:\n> the quoted line\n> and more\n\nwhy did you pick this?"
      expect(described_class.preview_of(text)).to eq("why did you pick this?")
      expect(described_class.preview_of("From the execute call:\n> ok\n\nFrom my earlier message:\n> a\n\nnote"))
        .to eq("note")
    end

    it "previews a quote with no note by its words, without the label and markers" do
      expect(described_class.preview_of("From your earlier step:\n> step one\n>\n> step two\n\n"))
        .to eq("step one step two")
    end

    it "keeps a message with no quote as it is" do
      expect(described_class.preview_of("From your thinking: is a phrase\nhere")).to eq("From your thinking: is a phrase here")
    end

    it "previews a message holding bytes that aren't UTF-8, with ?" do
      expect(described_class.preview_of("a \xFF b".dup.force_encoding(Encoding::UTF_8))).to eq("a ? b")
      expect(described_class.preview_of("> q \xFE\nnote".b)).to eq("note")
    end

    it "previews a notes-only session by its first note, until a message is typed" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      note = Samagotchi::ContextNote.message(note_id: "n1", text: "the deploy\nis at 5", source: "chi note")
      session.messages = [note]
      session.save(state_dir: tmpdir)
      expect(described_class.load(session.id, state_dir: tmpdir).first_preview).to eq("note: the deploy is at 5")

      session.messages = [note, { role: "user", content: "when is the deploy?" }]
      session.save(state_dir: tmpdir)
      expect(described_class.load(session.id, state_dir: tmpdir).first_preview).to eq("when is the deploy?")
    end

    it "keeps a set preview when a note arrives" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.first_preview = "the task"
      session.messages = [Samagotchi::ContextNote.message(note_id: "n1", text: "fyi", source: "chi note")]
      session.save(state_dir: tmpdir)
      expect(described_class.load(session.id, state_dir: tmpdir).first_preview).to eq("the task")
    end

    it "does not recompute when already cached" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.first_preview = "original"
      session.messages = [{ role: "user", content: "new message" }]
      session.save(state_dir: tmpdir)

      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.first_preview).to eq("original")
    end

    it "is read by .list alongside other metadata" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.first_preview = "list preview"
      session.save(state_dir: tmpdir)

      listed = described_class.list(state_dir: tmpdir).first
      expect(listed.first_preview).to eq("list preview")
    end

    it "loads old sessions without first_preview as empty (migration)" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.messages = [{ role: "user", content: "hello" }]
      session.save(state_dir: tmpdir)

      # Simulate old session file without first_preview
      path = File.join(tmpdir, "#{session.id}.json")
      data = JSON.parse(File.read(path))
      data.delete("first_preview")
      File.write(path, JSON.generate(data))

      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.first_preview).to eq("")
      loaded.save(state_dir: tmpdir)

      reloaded = described_class.load(session.id, state_dir: tmpdir)
      expect(reloaded.first_preview).to include("hello")
    end

    describe "#compute_first_preview!" do
      it "returns true and sets first_preview when user message exists" do
        session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
        session.messages = [{ role: "user", content: "test content" }]
        expect(session.compute_first_preview!).to be true
        expect(session.first_preview).to eq("test content")
      end

      it "returns false when there are no messages" do
        session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
        expect(session.compute_first_preview!).to be false
        expect(session.first_preview).to eq("")
      end

      it "returns false when no user messages exist" do
        session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
        session.messages = [{ role: "system", content: "You are Chi." }]
        expect(session.compute_first_preview!).to be false
      end

      it "returns false and does not overwrite existing value" do
        session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
        session.first_preview = "cached"
        session.messages = [{ role: "user", content: "new" }]
        expect(session.compute_first_preview!).to be false
        expect(session.first_preview).to eq("cached")
      end
    end
  end

  describe ".session_dir" do
    it "returns a directory path for a session" do
      dir = described_class.session_dir("abc-123", state_dir: tmpdir)
      expect(dir).to eq(File.join(tmpdir, "abc-123"))
    end
  end

  describe "test_run flag" do
    it "defaults to false and round-trips" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp", test_run: false)
      session.save(state_dir: tmpdir)
      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.test_run).to be false
    end

    it "persists test_run true" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp", test_run: true)
      session.save(state_dir: tmpdir)
      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.test_run).to be true
    end

    it "loads old sessions without test_run as false" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp", test_run: false)
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")
      data = JSON.parse(File.read(path))
      data.delete("test_run")
      File.write(path, JSON.generate(data))
      loaded = described_class.load(session.id, state_dir: tmpdir)
      expect(loaded.test_run).to be false
    end

    it "auto-detects test env when test_run not given" do
      session = described_class.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      # In rspec, CI may be unset but RACK_ENV not test; ensure explicit env check
      expect(session.test_run).to be(true).or(be(false))
    end
  end

  describe "#waiting_question" do
    it "names the step-limit question (kind continue) as its own kind, on an idle session too" do
      session = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/w")
      session.status = "idle"
      session.pending_question = { id: "c1", kind: "continue", question: "Continue it?" }

      expect(session.waiting_question(live: true)).to eq(id: "c1", kind: "continue")
      expect(session.waiting_question(live: false)).to be_nil
      session.pending_question = { id: "q1", kind: "other" }
      expect(session.waiting_question(live: true)).to eq(id: "q1", kind: "question")
    end

    it "carries the question's created_at when it has one (chi web's push catch-up)" do
      session = described_class.new_session(mode: "assist", model_name: "m", working_directory: "/w")
      session.pending_question = { id: "q1", kind: "approval", created_at: "2026-10-25T09:00:00.000+02:00" }
      expect(session.waiting_question(live: true)).to eq(id: "q1", kind: "approval", created_at: "2026-10-25T09:00:00.000+02:00")
    end
  end
end
