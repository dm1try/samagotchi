# frozen_string_literal: true

require "spec_helper"
require "samagotchi/bridge/card_store"
require "samagotchi/bridge/pending_card"
require "samagotchi/bridge/now_line"
require "samagotchi/bridge/turn_drawings"
require "samagotchi/chi_home"
require "samagotchi/child_move"
require "samagotchi/context_candidate_choice"
require "samagotchi/context_candidates_log"
require "samagotchi/context_judge"
require "samagotchi/context_sources"
require "samagotchi/continue_intent"
require "samagotchi/grants"
require "samagotchi/guardrails"
require "samagotchi/guardrails_command"
require "samagotchi/installed_bundles/record"
require "samagotchi/memory_bundle/provenance"
require "samagotchi/objectives_check"
require "samagotchi/objectives_track"
require "samagotchi/participants"
require "samagotchi/participant_uploads"
require "samagotchi/participant_prompts"
require "samagotchi/continued_from"
require "samagotchi/recap_store"
require "samagotchi/reminder_carry"
require "samagotchi/reminder_store"
require "samagotchi/session_continue"
require "samagotchi/session_stores"
require "samagotchi/system_one/log"
require "samagotchi/system_one/record"
require "samagotchi/system_one/runs_store"
require "samagotchi/schedules"
require "samagotchi/session"
require "samagotchi/session_inbox"
require "samagotchi/thinking_tails"
require "samagotchi/tools/delegate_cursor"
require "samagotchi/archive_store"
require "samagotchi/peer_mailbox"
require "samagotchi/peer_receipts"
require "samagotchi/web/message_display"
require "samagotchi/worker_sidecar"
require "samagotchi/working_set_part"
require "samagotchi/session_chips"
require_relative "../../script/release/release_tools"
require_relative "../support/compat_corpus"

RSpec.describe "the recorded compatibility corpus" do
  let(:compat_root) { File.join(__dir__) }
  # The last release whose corpus has no live-session files (input, note,
  # continue intent, stop marker) and no install journal: a later one must
  # hold them.
  let(:live_files_after) { Gem::Version.new("0.164.0") }
  let(:session_stores_after) { Gem::Version.new("0.168.0") }
  # The last release whose corpus has no participant's input by its sender
  # (ClientId.participant): a later one must hold it.
  let(:participant_input_after) { Gem::Version.new("0.171.0") }
  # The last release whose corpus has no participant_images.json
  # (ParticipantUploads): a later one must hold it.
  let(:participant_images_after) { Gem::Version.new("0.171.0") }
  # The last release whose corpus has no participant_prompts.json
  # (ParticipantPrompts): a later one must hold it.
  let(:participant_prompts_after) { Gem::Version.new("0.172.1") }
  # The last release whose corpus has no continued_from.json (ContinuedFrom):
  # a later one must hold it.
  let(:continued_from_after) { Gem::Version.new("0.173.0") }
  # The last release whose corpus has no compat-prompt session (prompt parts
  # with their place in the head): a later one must hold it.
  let(:prompt_place_after) { Gem::Version.new("0.183.0") }
  # The last release whose corpus has no peer mailbox (PeerMailbox's
  # link.json and in/, PeerReceipts' peer_receipts.json): a later one must
  # hold them.
  let(:peer_mailbox_after) { Gem::Version.new("0.187.0") }
  # The last release whose corpus has no System 1 logs (SystemOne::Log's
  # guardrails/judgments.jsonl, RunsStore's system_one/runs/,
  # ContextCandidatesLog's context_candidates.jsonl): a later one must hold
  # them.
  let(:system_one_logs_after) { Gem::Version.new("0.192.0") }
  # The last release whose corpus records no deferred judged ask beside the
  # stated one (a judged line with stated: false, at a later owner_prompts):
  # a later one must hold it.
  let(:deferred_ask_after) { Gem::Version.new("0.192.0") }
  # The last release whose corpus has no peer wake count in
  # peer_receipts.json (PeerReceipts::Book#peer_wakes): a later one must
  # hold it, and an older one reads as 0.
  let(:peer_wakes_after) { Gem::Version.new("0.192.0") }
  # The last release whose corpus has no chips.json (SessionChips, the
  # bundles' own chips): a later one must hold it.
  let(:session_chips_after) { Gem::Version.new("0.195.0") }
  # The last release whose corpus has no compat-split session (its messages
  # in their own file, session.split_messages): a later one must hold it.
  let(:split_messages_after) { Gem::Version.new("0.201.0") }
  # The last release whose corpus has no now.json (Bridge::NowLine, the
  # cards' line 2): a later one must hold it.
  let(:now_line_after) { Gem::Version.new("0.207.1") }

  # chi web's show of +id+ draws every turn of its from a line
  # (Bridge::TurnDrawings.cover, then MessageDisplay's stamps).
  # @return [Array<Bridge::TurnDrawings::Line>] the lines
  def expect_every_turn_drawn(sessions_dir, id)
    session = Samagotchi::Session.load(id, state_dir: sessions_dir)
    dir = Samagotchi::Session.session_dir(id, state_dir: sessions_dir)
    lines = Samagotchi::Bridge::TurnDrawings.cover(Samagotchi::Bridge::TurnDrawings.read(dir), session.messages,
                                                   entries: Samagotchi::Bridge::CardStore.saved(dir, messages: session.messages))
    host = Class.new do
      include Samagotchi::Web::MessageDisplay

      public :messages_for_display
    end.new
    items = host.messages_for_display(session.messages, markdown: false, drawings: lines)
    expect(items).not_to be_empty
    expect(items.map { |item| item[:drawn] }).to all(be_a(String)), "#{id}: #{items.inspect}"
    lines
  end

  # @return [Boolean] whether +path+ holds a bare list, the format of 0.166.0 and before
  def approvals_list?(path)
    JSON.parse(File.read(path)).is_a?(Array)
  end

  # Whether +version+'s corpus holds +path+: a corpus from before the file
  # was recorded may not (skipped), a later one must.
  def recorded?(path, version, after)
    return true if File.exist?(path)

    expect(Gem::Version.new(version)).to be <= after, "#{version}'s corpus has no #{path}"
    false
  end

  # Every file of the corpus at +root+ (recorded by +version+), read by
  # today's readers. +since+: the newest version allowed to lack the
  # live-session files.
  def expect_corpus_read(root, version, since:)
    sessions_dir = File.join(root, "sessions")
    session = Samagotchi::Session.load("compat-session", state_dir: sessions_dir)
    expect(session).to have_attributes(id: "compat-session", model_name: "compat:model")
    expect(session.messages.map { |message| message[:content] }).to eq(["compatibility corpus"])

    session_dir = Samagotchi::Session.session_dir(session.id, state_dir: sessions_dir)
    expect(Samagotchi::WorkerSidecar.read(session_dir))
      .to have_attributes(session_id: session.id, version: version, port: 4321)
    expect(Samagotchi::Bridge::CardStore.saved(session_dir).map { |entry| entry.slice(:type, :hook, :text) })
      .to eq([{ type: :hook_notice, hook: "compat", text: "compatibility corpus" }])

    schedule = Samagotchi::Schedules.new(state_dir: sessions_dir).entries.fetch(0)
    expect(schedule).to have_attributes(id: "compat-schedule", anchor: session.id, prompt: "compatibility corpus")
    expect(schedule.recurrence).to eq(kind: "every", interval: "1h")
    # Recorded before schedules kept a disabled notice and a run history: none.
    expect(schedule.disabled_notice).to be_nil
    expect(schedule.history).to eq([])

    expect_every_turn_drawn(sessions_dir, "compat-session")
    # Recorded since chi drew a sample's turn (0.162): its live line, not one made from its messages.
    if Samagotchi::Session.exist?("compat-drawn", state_dir: sessions_dir)
      lines = expect_every_turn_drawn(sessions_dir, "compat-drawn")
      expect(lines.map { |line| [line.turn_id, line.end["record_id"]] }).to eq([["compat-turn", nil]])
    end

    # Recorded since prompt parts said where they sit in the saved head: the
    # part route's slice of it.
    if recorded?(File.join(sessions_dir, "#{ReleaseTools::COMPAT_PROMPT_ID}.json"), version, prompt_place_after)
      prompt = Samagotchi::Session.load(ReleaseTools::COMPAT_PROMPT_ID, state_dir: sessions_dir)
      expect(prompt.prompt_parts.map(&:at)).to eq([nil, 0, 6])
      answer = Samagotchi::WorkingSetPart.answer(parts: prompt.prompt_parts, messages: prompt.messages, key: "identity:identity@system",
                                                 older_worker: false, running: false, root: "/compat-fixture/memories", cwd: prompt.working_directory)
      expect(answer[:sent]).to eq(text: "I am chi.", lead: "System identity (auto-loaded, scope=system):\n")
      expect(prompt.prompt_parts.last.params).to include("system_dir" => "/compat-fixture/memories")
    end

    # Recorded since session.split_messages (0.202.0): a session whose
    # messages are beside its file (how R+1 reads what R wrote split).
    if recorded?(File.join(sessions_dir, "#{ReleaseTools::COMPAT_SPLIT_ID}.json"), version, split_messages_after)
      split = Samagotchi::Session.load(ReleaseTools::COMPAT_SPLIT_ID, state_dir: sessions_dir)
      expect(split.messages.map { |message| message[:content] }).to eq(["compatibility corpus", "compatibility answer"])
      expect(split.written_by).to eq(version)
    end

    manifest_path = File.join(root, ".bundles", "compat", "manifest.json")
    record = Samagotchi::InstalledBundles::Record.read("compat", manifest_path)
    expect(record).to have_attributes(name: "compat", version: version, scope: "system", source: "compat-fixture")

    expect_live_files_read(sessions_dir, session_dir, version, since)
    expect_install_journal_read(root, version, since)
    expect_store_files_read(sessions_dir, session_dir, version, since)
    expect_session_stores_read(root, sessions_dir, session_dir, version)
    expect_home_read(root, version, since)
  end

  # The chi home (home.json) every chi launch reads, whichever chi wrote it.
  def expect_home_read(root, version, since)
    path = File.join(root, Samagotchi::ChiHome::FILE)
    return unless recorded?(path, version, since)

    expect(Samagotchi::ChiHome.read(path: path))
      .to eq(Samagotchi::ChiHome::Record.new(ruby: "/compat-fixture/ruby/bin/ruby", gem_home: "/compat-fixture/gems",
                                             gem_path: "/compat-fixture/gems", mise: "/compat-fixture/bin/mise",
                                             set_at: "2026-01-01T00:00:00Z", set_by_version: version))
  end

  # An ask for +command+ under +rule+ in the corpus session, as the gate
  # makes it (Guardrails::Targets).
  def compat_ask(command, rule)
    call = { name: "execute", content: command }
    context = Samagotchi::Guardrails::Context.new(cwd: "/compat-fixture", session_id: "compat-session")
    verdict = Samagotchi::Guardrails::Verdict.new(call: call).ask!("compatibility corpus", rule: rule, source: "config")
    verdict.context = context
    verdict.targets = Samagotchi::Guardrails::Targets.for(call, context)
    verdict
  end

  # The stores another chi version shares with this one: an interrupted
  # continue's move.json, a continue's left.json, stored approvals and
  # System 1's judgments beside them, and a participant's grant with its
  # sidecar.
  def expect_store_files_read(sessions_dir, session_dir, version, since)
    move_path = File.join(session_dir, Samagotchi::ChildMove::INTENT_FILE)
    if recorded?(move_path, version, since)
      expect(Samagotchi::ChildMove.read_intent("compat-session", state_dir: sessions_dir))
        .to eq(Samagotchi::ChildMove::Intent.new(from: "compat-drawn", ids: ReleaseTools::COMPAT_CHILD_IDS,
                                                 noted: ["compat-child"]))
    end

    context = Samagotchi::ContextSources.session_location("compat-session", state_dir: sessions_dir)
    if recorded?(File.join(context.dir, Samagotchi::ContextSources::LEFT_FILE), version, since)
      expect(context.left).to eq([Samagotchi::ContextSources::Left.new(name: "claude-inbox", hint: "compatibility corpus",
                                                                       from: "compat-drawn")])
    end

    approvals_dir = Samagotchi::Guardrails::Approvals.dir_for(sessions_dir)
    approvals_path = File.join(approvals_dir, Samagotchi::Guardrails::Approvals::FILE)
    # 0.165.0 and 0.166.0 wrote a list: chi no longer reads it (see below).
    if recorded?(approvals_path, version, since) && !approvals_list?(approvals_path)
      warnings = []
      approvals = Samagotchi::Guardrails::Approvals.new(dir: approvals_dir, warn: ->(msg) { warnings << msg })
      expect(approvals.entries.map { |entry| entry["scope"] }).to eq(%w[session rule])
      expect(approvals.match(compat_ask("git push  origin main", "git-push"))).to include("scope" => "session")
      expect(approvals.match(compat_ask("git push origin other", "git-push"))).to be_nil
      expect(approvals.match(compat_ask("rm -rf dist", "rm-recursive"))).to include("scope" => "rule")
      expect(warnings).to be_empty
    end

    expect_judgments_read(approvals_dir, version)

    grants_path = Samagotchi::Grants.path(state_dir: sessions_dir)
    return unless recorded?(grants_path, version, since)

    at = Time.utc(2026, 1, 2)
    grant = Samagotchi::Grants.new(grants_path, clock: -> { at }).lookup(ReleaseTools::COMPAT_GRANT_TOKEN)
    # An older chi's kind ("agent", "human") and mode ("pair") are keys this
    # chi reads as retired: dropped (Grant::RETIRED), never in #extra.
    expect(grant).to have_attributes(id: ReleaseTools::COMPAT_GRANT_ID, session_id: "compat-session",
                                     name: "Compat", identity: "compat@example.com", spend_cap: 2.0,
                                     expires_at: "2026-01-08T00:00:00Z")
    expect(grant.extra).to eq({})
    # A release's link (role reviewer) still reads, but is no invite here:
    # outdated (its holder is told to ask for a new link), its sidecar entry
    # not active. Only this chi's role (the next corpus's) works.
    ours = grant.role == Samagotchi::Grants::ROLE
    expect(grant.role).to eq("reviewer") unless ours
    expect(grant.state(at)).to eq(ours ? :active : :outdated)
    entries = Samagotchi::Participants.read("compat-session", state_dir: sessions_dir)
    expect(entries).to match([have_attributes(id: ReleaseTools::COMPAT_GRANT_ID, name: "Compat", role: grant.role,
                                              cap: 2.0, expires_at: "2026-01-08T00:00:00Z", removed_at: nil)])
    expect(entries.first.active?(at)).to be(ours)
  end

  # System 1's judgments log: each judgment joined with its last label, and
  # git-push's record, which the one deny keeps from auto-allowing.
  def expect_judgments_read(approvals_dir, version)
    log = Samagotchi::SystemOne::Log.new(dir: approvals_dir)
    return unless recorded?(log.path, version, system_one_logs_after)

    entries = log.entries
    expect(entries.map { |entry| entry.values_at("id", "p", "answer", "question_id") })
      .to eq([["compat-judgment-1", 0.97, "allow_once", "compat-question"], ["compat-judgment-2", 0.96, "allow_once", nil],
              ["compat-judgment-3", 0.95, "deny", nil]])
    record = Samagotchi::SystemOne::Record.new(entries, rule: "git-push")
    expect(record.qualifies?(threshold: 0.9, min_record: 1)).to be(false)
    expect(record.summary).to include(asks: 3, labelled: 3, allow_once: 2, deny: 1, no_label: 0)
    expect(Samagotchi::SystemOne::Record.new(entries, rule: "git-push", repo: "/compat-fixture/.git").summary[:asks]).to eq(3)
    judge = Samagotchi::AnsweredModel.of(asked: "compat:model")
    expect(Samagotchi::SystemOne::Record.new(entries, rule: "git-push", judge: judge).summary).to eq(record.summary)
    expect(Samagotchi::GuardrailsCommand::Judged.of(entries, judge: "compat:model").question_ids).to eq("compat-question" => "live")
  end

  def expect_session_stores_read(root, sessions_dir, session_dir, version)
    Samagotchi::SessionStores.corpus_stores.each do |store|
      next if store.corpus_exception?

      path = File.join(root, store.corpus_dir, store.file)
      after = { Samagotchi::ParticipantUploads::FILE => participant_images_after,
                Samagotchi::ParticipantPrompts::FILE => participant_prompts_after,
                Samagotchi::ContinuedFrom::FILE => continued_from_after,
                Samagotchi::PeerMailbox::LINK_FILE => peer_mailbox_after, "#{Samagotchi::PeerMailbox::IN_DIR}/" => peer_mailbox_after,
                Samagotchi::PeerReceipts::FILE => peer_mailbox_after, "runs/" => system_one_logs_after,
                Samagotchi::SessionChips::FILE => session_chips_after,
                Samagotchi::Bridge::NowLine::FILE => now_line_after,
                Samagotchi::ContextCandidatesLog::FILE => system_one_logs_after }.fetch(store.file, session_stores_after)
      next unless recorded?(path, version, after)

      case store.file
      when "archived"
        expect(Samagotchi::ArchiveStore.read(session_dir)).to include("archived_at" => "2026-01-01T00:00:00Z")
      when "pending_card.json"
        expect(Samagotchi::Bridge::PendingCard.read(session_dir)).to eq(id: "compat-card", bundle: "check-in")
      when "now.json"
        expect(Samagotchi::Bridge::NowLine.read(session_dir))
          .to include(phase: "done", text: "Compatibility checked.", ended_at: "2026-01-01T00:00:00Z")
      when "objectives_cards.json"
        expect(Samagotchi::Objectives.card_state(session_dir, "compat-proposal")).to eq("applied")
      when "objective_checks.jsonl"
        expect(Samagotchi::ObjectivesCheck.latest(session_dir, now: Time.utc(2026, 1, 1, 0, 1))["O1"])
          .to include("verdict" => "confirmed", "reason" => "recorded")
      when "objective_tracks.jsonl"
        settled, running = Samagotchi::ObjectivesTrack.latest(session_dir)
        expect(settled).to include("id" => "compat-track", "readings" => { "O1" => { "reading" => "progress",
                                                                                     "reason" => "compatibility corpus" } })
        expect(running).to be_nil
      when "reminders.json"
        entries = Samagotchi::ReminderCarry.take(session_dir, session_id: "compat-session",
                                                                        wall: Time.utc(2026, 1, 1, 0, 1))
        store = Samagotchi::ReminderStore.new
        expect(store.restore(entries, wall: Time.utc(2026, 1, 1, 0, 1))).to eq(["compatibility"])
        expect(store.reminders.values.first).to include(id: "compat-reminder", description: "compatibility corpus")
      when "recap.json"
        expect(Samagotchi::RecapStore.read(session_dir)).to include(text: "The user was testing compatibility.",
                                                                    title: "Compatibility")
      when "parent.json"
        expect(Samagotchi::Session.parent_override("compat-session", state_dir: sessions_dir)).to eq("compat-parent")
      when "thinking_tails.jsonl"
        expect(Samagotchi::ThinkingTails.read(session_dir)).to include(a_hash_including("turn_id" => "compat-tail-turn",
                                                                                        "tail" => "compatibility thinking"))
      when "participant_images.json"
        state = Samagotchi::ParticipantUploads.read(session_dir)
        expect(state.broken).to be(false)
        expect(state.owned?(ReleaseTools::COMPAT_PARTICIPANT_IMAGE, ReleaseTools::COMPAT_GRANT_ID)).to be(true)
        expect([state.count(ReleaseTools::COMPAT_GRANT_ID), state.attempts_of(ReleaseTools::COMPAT_GRANT_ID)]).to eq([1, 2])
        expect(state.entries.map(&:at)).to eq(["2026-01-01T00:00:00Z"])
      when "participant_prompts.json"
        expect(Samagotchi::ParticipantPrompts.read(session_dir).broken).to be(false)
        expect(Samagotchi::ParticipantPrompts.entries(session_dir, ReleaseTools::COMPAT_GRANT_ID))
          .to eq([ReleaseTools::COMPAT_PARTICIPANT_PROMPT])
      when "continued_from.json"
        expect(Samagotchi::ContinuedFrom.read("compat-session", state_dir: sessions_dir))
          .to have_attributes(previous_id: "compat-source", archived_ids: ["compat-source"], moved_ids: ["compat-child"])
      when "link.json"
        expect(Samagotchi::PeerMailbox.link("compat-session", "claude", state_dir: sessions_dir))
          .to have_attributes(peer: "claude", address: "compat-address", from: "compat", paired_at: "2026-01-01T00:00:00Z")
      when "in/"
        expect(Samagotchi::PeerMailbox.messages("compat-session", "claude", since: 0, state_dir: sessions_dir))
          .to match([have_attributes(serial: 1, text: "compatibility corpus", summary: "compat: VERDICT OK", wake: true,
                                     re: "s-compat")])
      when "chips.json"
        expect(Samagotchi::SessionChips.read("compat-session", state_dir: sessions_dir).dig("compat", "cap"))
          .to include("label" => "cap · $1.20 of $5.00", "state" => "warn", "body" => "compatibility corpus")
      when "peer_receipts.json"
        receipts = Samagotchi::PeerReceipts.read("compat-session", state_dir: sessions_dir).peer("claude")
        expect(receipts).to have_attributes(box: "c0ffee", taken: 1)
        expect(receipts.receipt(1)).to have_attributes(state: "held", reason: "peer_turns")
        wakes = Samagotchi::PeerReceipts.read("compat-session", state_dir: sessions_dir).peer_wakes
        expect(wakes).to eq(2).or eq(0)
        expect(Gem::Version.new(version)).to be <= peer_wakes_after if wakes.zero?
      when "runs/"
        runs = Samagotchi::SystemOne::RunsStore.new(root)
        judgment = "approvals.allow"
        expect(runs.names).to eq([judgment])
        lines = runs.lines(judgment)
        expect(lines.map { |line| line["kind"] }).to eq(%w[run gates acted label])
        expect(lines.first).to include("id" => "#{judgment}/compat-run", "session_id" => "compat-session")
        expect(lines.drop(1).map { |line| line["run_id"] }).to all(eq("#{judgment}/compat-run"))
        expect(lines.last).to include("value" => "allow_once", "by" => "user", "question" => "allow")
        expect(runs.versions(judgment).map { |line| line.keys.sort })
          .to eq([%w[criteria_digest instructions_digest questions]])
        # Last: the purge rewrites the copy.
        expect(runs.purge_sessions(["compat-session"])).to eq(1)
        expect(Dir.exist?(File.join(runs.dir, judgment))).to be(false)
      when "context_candidates.jsonl"
        log = Samagotchi::ContextCandidatesLog.log_for(sessions_dir)
        records = Samagotchi::ContextCandidatesLog.records_for(log, "compat-session")
        # The deferred ask the corpus records now: a judged line that is not
        # stated, at a higher owner_prompts, beside the stated one. Older
        # corpora have none of these, so their assertion keeps the old shape.
        deferred = records.find { |line| line["kind"] == "judged" && line["stated"] == false }
        expect(Gem::Version.new(version)).to be <= deferred_ask_after if deferred.nil?
        expect(records.map { |line| line["kind"] }).to eq(%w[proposed judged carded] + (deferred ? ["judged"] : []))
        expect(Samagotchi::ContextCandidatesLog.statuses(records)).to eq("claude-inbox" => "proposed")
        expect(Samagotchi::ContextCandidateChoice.carded?(log, "compat-session", "claude-inbox")).to be(true)
        # ContextJudge.due? reads the judged line twice: the first says not
        # due when any judged line of this name is at or past the current
        # owner_prompts (an older ask), the second asks again once
        # reask_after_turns more prompts came after the stated line. With the
        # deferred ask beside the stated one, no single re-ask window catches
        # both reads — the first read only hides answers at or below the
        # deferred ask, where the stated line's window decides nothing — so
        # each read gets its own window and point.
        if deferred
          # First read: at 4, past the stated line's re-ask window (1 + 3),
          # the deferred ask at 4 says not due.
          expect(Samagotchi::ContextJudge.due?(records, "claude-inbox", owner_prompts: 4, reask_after_turns: 3)).to be(false)
          # Second read: past the deferred ask, the stated line's count alone
          # decides (at 5, 1 + 5 has not come).
          expect(Samagotchi::ContextJudge.due?(records, "claude-inbox", owner_prompts: 5, reask_after_turns: 5)).to be(false)
          # And at 7, past the deferred ask and the stated line's own window.
          expect(Samagotchi::ContextJudge.due?(records, "claude-inbox", owner_prompts: 7, reask_after_turns: 3)).to be(true)
        else
          due = [1, 3, 4].map do |owner_prompts|
            Samagotchi::ContextJudge.due?(records, "claude-inbox", owner_prompts: owner_prompts, reask_after_turns: 3)
          end
          expect(due).to eq([false, false, true])
        end
        # Last: the purge rewrites the copy.
        expect(Samagotchi::ContextCandidatesLog.purge_sessions(["compat-session"], state_dir: sessions_dir))
          .to eq(deferred ? 4 : 3)
      when "delegates.json"
        cursor = Samagotchi::Tools::DelegateCursors.get("compat-session", "compat-child", state_dir: sessions_dir)
        expect(cursor).to have_attributes(reply_file: "output/compat-child.json", question_id: "compat-question")
      else
        # bridge, cards, drawings, move, continue, participants and stopped
        # have their existing dedicated readers above.
        expect(File.file?(path)).to be(true), "no compatibility reader for #{store.owner} (#{store.file})"
      end
    end
  end

  # An install journal (pending.json) beside the bundle record: what the
  # next install, maybe another chi's, reads.
  def expect_install_journal_read(root, version, since)
    journal = File.join(root, ".bundles", "compat", "pending.json")
    return unless recorded?(journal, version, since)

    Dir.mktmpdir("chi-compat-journal-") do |home|
      with_config_home(home) do
        provenance = Samagotchi::MemoryBundle::Provenance.new(name: "compat")
        FileUtils.mkdir_p(provenance.bundle_dir)
        FileUtils.cp(journal, provenance.pending_path)
        expect(provenance.pending_scope).to eq("system")
        expect(provenance.pending_shas("compat.md", target_dir: "/compat-fixture/memories")).to eq(["sha256:compat"])
      end
    end
  end

  # The files other chi versions write into a live session's folder.
  def expect_live_files_read(sessions_dir, session_dir, version, since)
    input_dir = File.join(session_dir, Samagotchi::SessionInbox::INPUT_DIR)
    if recorded?(input_dir, version, since)
      inputs = Samagotchi::SessionInbox.find_new_input_files(session_dir)
      with_participant = since == Gem::Version.new("0") || Gem::Version.new(version) > participant_input_after
      expect(inputs.size).to eq(with_participant ? 2 : 1)
      input = Samagotchi::SessionInbox.read_input(inputs.first)
      expect(input).to have_attributes(prompt: "compatibility corpus", delivery: "queue",
                                       images: [{ file: "compat.png", name: "compat.png" }])
      expect(input.origin).to have_attributes(client_id: "web:compat", enqueued_id: ReleaseTools::COMPAT_ENQUEUED_ID,
                                              author: "p:compat")
      expect(Samagotchi::SessionInbox.waits_for_turn_end?(inputs.first)).to be(true)
      expect_participant_input(inputs.last, ReleaseTools::COMPAT_PARTICIPANT_CLIENT_ID) if with_participant
    end

    notes_dir = File.join(session_dir, Samagotchi::SessionInbox::NOTES_DIR)
    if recorded?(notes_dir, version, since)
      notes = Samagotchi::SessionInbox.find_new_note_files(session_dir).map { |file| Samagotchi::SessionInbox.read_note(file) }
      expect(notes).to match([a_hash_including(text: "compatibility corpus", source: "cli", from_session: "compat-drawn",
                                               from_cwd: "/compat-fixture", created_at: "2026-01-01T00:00:00Z")])
    end

    intent_path = File.join(session_dir, Samagotchi::ContinueIntent::FILE)
    if recorded?(intent_path, version, since)
      expect(Samagotchi::ContinueIntent.read(intent_path))
        .to eq(Samagotchi::ContinueIntent::Intent.new(successor_id: "compat-successor", previously_archived: ["compat-drawn"],
                                                      archived_ids: ["compat-session"]))
    end

    stopped_path = File.join(session_dir, Samagotchi::Session::STOPPED_FILE)
    return unless recorded?(stopped_path, version, since)

    expect(Samagotchi::Session.stopped_at("compat-session", state_dir: sessions_dir)).to eq(Time.utc(2026, 1, 1))
    expect(Samagotchi::Session.load("compat-session", state_dir: sessions_dir).status).to eq(Samagotchi::Session::STATUS_STOPPED)
  end

  # A participant's queued input file, by its sender: a participant's (a
  # human's, never the owner's), waiting for a turn of its own.
  def expect_participant_input(path, client_id)
    input = Samagotchi::SessionInbox.read_input(path)
    expect(input.origin).to have_attributes(client_id: client_id, author: "p:compat")
    expect([Samagotchi::ClientId.participant?(client_id), Samagotchi::ClientId.owner?(client_id),
            input.origin.source, Samagotchi::Steer.source_for_client(client_id)]).to eq([true, false, "participant", "participant"])
    expect(Samagotchi::SessionInbox.waits_for_turn_end?(path)).to be(true)
  end

  CompatCorpus.versions_to_check(__dir__).each do |version|
    it "reads the #{version} corpus with today's state readers" do
      # A copy: a reader may rewrite or move what it reads, and the corpus
      # stays as recorded.
      Dir.mktmpdir("chi-compat-read-") do |tmp|
        FileUtils.cp_r(File.join(compat_root, version), tmp)
        expect_corpus_read(File.join(tmp, version), version, since: live_files_after)
      end
    end
  end

  it "sets aside an approvals list, as chi 0.165.0 and 0.166.0 wrote it, with one warning" do
    list = [{ "scope" => "session", "tool" => "execute", "rule" => "git-push", "source" => "config",
              "created_at" => "2026-01-01T00:00:00Z", "session_id" => "compat-session",
              "key" => "execute:git push origin main", "repo_root" => "/compat-fixture" },
            { "scope" => "rule", "tool" => "execute", "rule" => "rm-recursive", "source" => "config",
              "created_at" => "2026-01-01T00:00:00Z", "repo_root" => "/compat-fixture" }]
    Dir.mktmpdir("chi-compat-approvals-") do |dir|
      File.write(File.join(dir, Samagotchi::Guardrails::Approvals::FILE), JSON.pretty_generate(list))
      warnings = []
      approvals = Samagotchi::Guardrails::Approvals.new(dir: dir, warn: ->(msg) { warnings << msg })
      expect(approvals.entries).to eq([])
      expect(warnings.size).to eq(1)
      expect(warnings.first).to include("unreadable")
      aside = Dir[File.join(dir, "#{Samagotchi::Guardrails::Approvals::FILE}.corrupt-*")]
      expect(aside.size).to eq(1)
      expect(JSON.parse(File.read(aside.first))).to eq(list)
    end
  end

  it "reads every file the corpus writer records now (the next release's corpus)" do
    Dir.mktmpdir("chi-compat-now-") do |tmp|
      # Private: only release:bump records a corpus in the repository. The
      # inline samples stay inline even when the setting is unset.
      root = with_env("SAMAGOTCHI_SESSION_SPLIT_MESSAGES" => nil) do
        ReleaseTools.send(:write_compat_corpus!, tmp, Samagotchi::VERSION)
      end
      expect(JSON.parse(File.read(File.join(root, "sessions", "compat-session.json")))).to have_key("messages")
      expect(JSON.parse(File.read(File.join(root, "sessions", "#{ReleaseTools::COMPAT_DRAWN_ID}.json")))).to have_key("messages")
      expect(JSON.parse(File.read(File.join(root, "sessions", "#{ReleaseTools::COMPAT_PROMPT_ID}.json")))).to have_key("messages")
      expect(JSON.parse(File.read(File.join(root, "sessions", "#{ReleaseTools::COMPAT_SPLIT_ID}.json")))).to have_key("messages_log")
      wire_session = JSON.parse(File.read(File.join(root, "wire", CompatWire::SESSION_FILE)))
      expect(wire_session).to have_key("messages_log")
      expect_corpus_read(root, Samagotchi::VERSION, since: Gem::Version.new("0"))
    end
  end
end
