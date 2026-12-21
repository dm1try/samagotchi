# frozen_string_literal: true

require "spec_helper"
require "samagotchi/session_manager"
require "samagotchi/session_continue"
require "samagotchi/session_stores"

RSpec.describe Samagotchi::SessionStores do
  it "registers every literal sidecar filename constant used to build a session-directory path" do
    # A store is in scope when a literal FILE constant is joined to a session
    # directory, or passed to JsonlStore, which joins it there.
    # These similarly named constants have paths outside the session sidecar:
    # the context-source catalog, machine-wide approvals/index, plugin payloads,
    # the prompt-file name, and a peer bundle's start lock (its plugin session
    # dir, removed with state.json's row).
    outside_sidecar = %w[subscriptions.json approvals.json .index.lock chi-peer-SKILL.md AGENTS.md start.lock]
    files = Dir.glob(File.join(__dir__, "../lib/samagotchi/**/*.rb")).flat_map do |path|
      source = File.read(path)
      constants = source.scan(/^\s*((?:[A-Z][A-Z0-9_]*_)?FILE)\s*=\s*"([^"]+)"/)
      constants.filter_map do |name, file|
        # session_dir, dir, Session.session_dir(...) or SessionPaths.session_dir(...), its arguments included.
        joined_to_session = source.match?(
          /File\.join\(\s*(?:session_dir|dir|(?:Session|SessionPaths)\.session_dir)\b(?:\([^()\n]*\))?[^,\n]*,\s*#{Regexp.escape(name)}\b/
        )
        stored_as_jsonl = source.match?(/JsonlStore\.new\(\s*#{Regexp.escape(name)}\s*\)/)
        file if joined_to_session || stored_as_jsonl
      end
    end.uniq - outside_sidecar

    expect(files - described_class::STORES.map(&:file)).to be_empty
  end

  it "uses the registry's removal categories without adding file-by-file cleanup" do
    expect(Samagotchi::SessionManager::SESSION_STATE_STORES).to eq(described_class.removal_stores)
    expect(Samagotchi::SessionManager::SESSION_STATE_STORES)
      .to contain_exactly(:session_files, :plugin_session_state, :context_sources, :participants, :system_one_runs,
                          :context_candidates_log, :peer_mailbox, :peer_presence, :peer_outbox)
  end

  it "registers the temporary peer outbox and its separate flags without a compatibility corpus" do
    stores = described_class::STORES.select { |store| store.owner == "PeerOutbox" }
    expect(stores.map(&:file)).to eq(["peer_outbox/<peer>/", "<peer>/{waiting,offered,ended}/<peer session>/<id>"])
    expect(stores.map { |store| [store.removal, store.cross_version, store.continue, store.corpus_dir] })
      .to eq([[:session_files, false, :peers, nil], [:peer_outbox, false, :peers, nil]])
  end

  it "registers the peer mailbox's files (the peer's folder) and the worker's receipts (the session's)" do
    stores = described_class::STORES.select { |store| %w[PeerMailbox PeerReceipts].include?(store.owner) }
    expect(stores.map { |store| [store.file, store.owner, store.removal, store.cross_version, store.corpus_dir] })
      .to eq([["link.json", "PeerMailbox", :peer_mailbox, true, described_class::MAILBOX],
              ["in/", "PeerMailbox", :peer_mailbox, true, described_class::MAILBOX],
              ["lock", "PeerMailbox", :peer_mailbox, false, nil],
              ["peer_receipts.json", "PeerReceipts", :session_files, true, described_class::SIDE_CAR]])
    expect(described_class::MAILBOX).to eq("mailbox/compat-session/claude")
  end

  it "registers the peers here (PeerPresence): a session's wait, carried by a continue, and its pairings' files" do
    stores = described_class::STORES.select { |store| store.owner == "PeerPresence" }
    expect(stores.map { |store| [store.file, store.removal, store.cross_version, store.continue] })
      .to eq([["waiting/<id>.json", :peer_presence, false, :peers],
              ["paired/<peer session>/<id>", :peer_presence, false,
               "a pairing's file names the link that paired; a resume pairs through the chain's live link"]])
    expect(stores.map(&:corpus_exception)).to all(include("outside the session's folder"))
  end

  it "registers the audiences' views: a folder per audience and viewer, removed with the session, not carried, no corpus" do
    store = described_class::STORES.find { |row| row.owner == "AudienceViewStore" }
    expect(store).to have_attributes(file: "view/<audience>-<viewer>/", removal: :session_files, cross_version: false,
                                     continue: "a continue ends the previous link's participants", corpus_dir: nil)
    expect(store.corpus_exception).to eq("participants keep no compatibility (epic r6)")
  end

  it "records System 1's saved runs and the context candidates' record in the corpus, beside the sessions folder" do
    stores = described_class::STORES.select { |store| %w[SystemOne::RunsStore ContextCandidatesLog].include?(store.owner) }
    expect(stores.map { |store| [store.file, store.cross_version, store.corpus_dir] })
      .to eq([["runs/", true, "system_one"], ["context_candidates.jsonl", true, described_class::STATE]])
    expect(described_class::STATE).to eq(".")
  end

  it "registers a session's messages file (SessionMessages' generation): removed with the folder, not carried" do
    store = described_class::STORES.find { |row| row.owner == "SessionMessages" }
    expect(store).to have_attributes(file: "messages-<gen>.jsonl", removal: :session_files, cross_version: true,
                                     continue: "the conversation stays with the previous link; the new link saves its own",
                                     corpus_dir: nil)
    expect(store.corpus_exception).to include("generation-named")
  end

  it "marks a cross-version store for the corpus or explains why it cannot be recorded" do
    expect(described_class.corpus_stores.reject { |store| store.corpus_dir || store.corpus_exception? }).to be_empty
    exception = described_class.corpus_stores.find { |store| store.file == "starting" }
    expect(exception).to have_attributes(
      file: "starting",
      corpus_exception: "the corpus marker would always be stale, so it cannot pin the live-start handshake"
    )
    expect(described_class.corpus_stores.find { |store| store.file == "peer_exchanges.jsonl" })
      .to have_attributes(corpus_exception: "older readers do not read peer exchange metadata")
  end

  it "registers AskCreate's notice result as session-file state that a continue leaves behind" do
    store = described_class::STORES.find { |row| row.file == "create_notice_result.json" }
    expect(store).to have_attributes(owner: "Web::AskCreate", removal: :session_files, cross_version: false,
                                     continue: "create-scoped retry metadata is not carried into a continue")
  end
end
