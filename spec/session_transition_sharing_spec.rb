# frozen_string_literal: true

require "securerandom"
require "tmpdir"
require "spec_helper"
require "support/participants_bundle"
require "samagotchi/continue_intent"
require "samagotchi/context_command"
require "samagotchi/context_sources"
require "samagotchi/peer_mailbox"
require "samagotchi/session_access/local"
require "samagotchi/session_inbox"
require "samagotchi/session_manager"
require_relative "support/pruned_anchor"
require_relative "support/transition_holder"

# "Shared hold, or moved to whom?": every arrival that takes a session's
# transition lock shared (SessionTransition.shared) and meets it held
# exclusively by another, at every site, under every holder
# (docs/internals/session-lifecycle.md, The transition lock). One row per
# holder condition, one cell per site: the words it answers and which link
# it names, nothing written. The lock is held for real, on another thread
# (TransitionHolder).
#
# Holders: A a continue whose intent names Y (Y not saved yet; A_saved: Y
# saved), B a holder that names nothing (an older chi's, a raw flock),
# B_continue a continue before its intent, C a delete, C_stop a stop over a
# crashed continue's intent, D B with a saved successor S, E a delete with a
# saved successor S. F (a schedule's pruned anchor, its head H) never
# reaches a site's hold: the anchor is archived, and each site's free-side
# check (Local#continued_as, the archive refusal) answers first.
#
# Sites: changing (a context add, ContextChange), say/pair/push
# (Local#peer_say, #peer_pair, #context_push), send (a turn's seat,
# InboxDelivery::Hold.under through follow_guard), invite
# (Participants.invite through Local#invite).
RSpec.describe "a shared hold meeting a transition", :participants_installed do
  include TransitionHolder

  let(:tmpdir) { Dir.mktmpdir("sharing") }
  let(:access) { Samagotchi::SessionAccess::Local.new(state_dir: tmpdir) }
  let(:session) { saved_session }
  let(:own) { Samagotchi::ContextSources.session_location(session.id, state_dir: tmpdir) }
  let(:names) { { y: SecureRandom.uuid } }

  after { FileUtils.rm_rf(tmpdir) }

  before do
    allow(Samagotchi::Config).to receive(:get).and_call_original
    allow(Samagotchi::Config).to receive(:get).with("context.wake").and_return(false)
    Samagotchi::PeerMailbox.pair(session.id, "claude", address: nil, from: "spec", state_dir: tmpdir)
    own.add(Samagotchi::ContextSources::Source.new(name: "notes", cmd: nil, every_seconds: nil, why: nil, hint: nil,
                                                   scope: "session", added_by: "spec", created_at: nil))
    access.context_push(target, "notes", fetched("before"))
  end

  def saved_session(**attrs)
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: tmpdir).tap do |s|
      attrs.each { |key, value| s.public_send(:"#{key}=", value) }
      s.save(state_dir: tmpdir)
    end
  end

  def target = Samagotchi::ContextCommand::Target.new(session_id: session.id, project_root: tmpdir, cwd: tmpdir, label: "session")
  def fetched(text) = Samagotchi::ContextSources::Fetched.new(text: text, summary: nil, wake: false, hint: nil)

  def mailbox = Dir.glob(File.join(Samagotchi::PeerMailbox.root(state_dir: tmpdir), "**", "*")).select { |f| File.file?(f) }
                   .to_h { |f| [f, File.binread(f)] }

  # A moved_on site's answer: its status, the link it names and how.
  def moved(result)
    return result.status.to_s unless result.status == :continued

    "continued #{result.next_id}#{" in flight" if result.in_flight}"
  end

  sites = {
    changing: lambda do
      source = Samagotchi::ContextSources::Source.new(name: "new", cmd: "echo hi", every_seconds: 60, why: nil, hint: nil,
                                                      scope: nil, added_by: "spec", created_at: nil)
      access.context_add(target, source)
      "added"
    rescue Samagotchi::ContextSources::Held => e
      e.message
    end,
    say: lambda do
      said = access.peer_say(session.id, "claude", text: "an answer", summary: nil, wake: false, re: nil)
      "#{moved(said)} | #{said.line("claude")}"
    end,
    pair: lambda do
      Samagotchi::PeerMailbox.unpair(session.id, "claude", state_dir: tmpdir)
      paired = access.peer_pair(session.id, "claude", address: nil, from: "spec")
      "#{moved(paired)} | #{paired.refusal}"
    end,
    push: -> { moved(access.context_push(target, "notes", fetched("after"))) },
    send: lambda do
      sent = Samagotchi::SessionManager.deliver_turn(session.id, prompt: "hi", client_id: "cli:send", state_dir: tmpdir,
                                                                 bridge: -> {})
      "#{sent.ack["error"]} #{sent.ack["successor_id"]} | #{sent.detail}".squeeze(" ")
    end,
    invite: lambda do
      access.invite(session.id, name: "Ann")
      "invited"
    rescue Samagotchi::SessionAccess::BadRequest => e
      e.message
    end
  }

  # Each condition: the holder around the block, and the ids it names.
  def under(condition, &)
    case condition
    when :A then holding_transition(session.id, state_dir: tmpdir, successor: names[:y], &)
    when :A_saved then holding_transition(session.id, state_dir: tmpdir, successor: saved_session(continues: session.id).id.tap { |y| names[:y] = y }, &)
    when :B then holding_transition(session.id, state_dir: tmpdir, &)
    when :B_continue then holding_transition(session.id, state_dir: tmpdir, kind: :continue, &)
    when :C then holding_transition(session.id, state_dir: tmpdir, kind: :delete, &)
    when :C_stop
      crashed = saved_session.id
      Samagotchi::ContinueIntent.write(File.join(Samagotchi::Session.session_dir(session.id, state_dir: tmpdir),
                                                 Samagotchi::ContinueIntent::FILE), successor_id: crashed, previously_archived: [])
      holding_transition(session.id, state_dir: tmpdir, kind: :stop, &)
    when :D then holding_transition(session.id, state_dir: tmpdir, &)
    when :E then holding_transition(session.id, state_dir: tmpdir, kind: :delete, &)
    end
  end

  # Today's answers (%<x>s: the session's short id, %<y>s: a continue's new
  # link, %<s>s: a saved successor). A refactor step flips only the cells
  # its commit names; an invite names who continues the session (A,
  # A_saved, D, E: "invite there") since chi share's wording change.
  busy = "session %<x>s is busy with another change; try again in a moment"
  deleting = "session %<x>s is being deleted; try again in a moment"
  being_as_y = "session %<x>s is being continued as %<y>s"
  peer_busy = "this session is busy with another change; try again in a moment"
  expected_cells = {
    A: { changing: "#{being_as_y}; try again in a moment",
         say: "continued %<y>s in flight | this session is being continued as %<y>s: say it again in a moment",
         pair: "continued %<y>s in flight | this session is being continued as %<y>s: pair again in a moment",
         push: "continued %<y>s in flight",
         send: "link_continued %<y>s | #{being_as_y}; send again in a moment",
         invite: "#{being_as_y}: invite there in a moment" },
    A_saved: { changing: "#{being_as_y}; try again in a moment",
               # 1d: in flight while the continue holds it, as the other sites say.
               say: "continued %<y>s in flight | this session is being continued as %<y>s: say it again in a moment",
               pair: "continued %<y>s in flight | this session is being continued as %<y>s: pair again in a moment",
               push: "continued %<y>s in flight",
               send: "link_continued %<y>s | #{being_as_y}; send again in a moment",
               invite: "#{being_as_y}: invite there in a moment" },
    B: { changing: busy, say: "busy | #{peer_busy}", pair: "busy | #{peer_busy}", push: "busy",
         send: "transition_busy | #{busy}", invite: busy },
    B_continue: { changing: "session %<x>s is being continued; try again in a moment",
                  say: "busy | #{peer_busy}", pair: "busy | #{peer_busy}", push: "busy",
                  send: "transition_busy | session %<x>s is being continued; try again in a moment",
                  invite: "session %<x>s is being continued; try again in a moment" },
    C: { changing: deleting, say: "busy | #{peer_busy}", pair: "busy | #{peer_busy}", push: "busy",
         send: "transition_busy | #{deleting}", invite: deleting },
    C_stop: { changing: "session %<x>s is being stopped; try again in a moment",
              say: "busy | #{peer_busy}", pair: "busy | #{peer_busy}", push: "busy",
              send: "transition_busy | session %<x>s is being stopped; try again in a moment",
              invite: "session %<x>s is being stopped; try again in a moment" },
    # 1e: a context change names the saved successor, as the inbox does.
    D: { changing: "session %<x>s was continued as %<s>s: change it there",
         say: "continued %<s>s | this session was continued as %<s>s: say it there",
         pair: "continued %<s>s | this session was continued as %<s>s: pair with it",
         push: "continued %<s>s",
         send: "link_continued %<s>s | session %<x>s was continued as %<s>s; send again in a moment",
         invite: "session %<x>s was continued as %<s>s: invite there" },
    E: { changing: deleting,
         say: "continued %<s>s | this session was continued as %<s>s: say it there",
         pair: "continued %<s>s | this session was continued as %<s>s: pair with it",
         push: "continued %<s>s",
         send: "transition_busy | #{deleting}", invite: "session %<x>s was continued as %<s>s: invite there" }
  }

  expected_cells.each do |condition, cells|
    describe "held by #{condition}" do
      cells.each do |site, expected|
        it "answers #{site}, writing nothing" do
          names[:s] = saved_session(continues: session.id).id if %i[D E].include?(condition)
          before = [mailbox, own.sources.map(&:name), own.snapshot("notes").text, access.participants(session.id)]

          got = under(condition) { instance_exec(&sites.fetch(site)) }

          expect(got).to eq(format(expected, x: session.id[0, 8], y: names[:y], s: names[:s]))
          after = [mailbox, own.sources.map(&:name), own.snapshot("notes").text, access.participants(session.id)]
          expect(after.drop(1)).to eq(before.drop(1))
          expect(after.first).to eq(before.first) unless site == :pair
          expect(Samagotchi::PeerMailbox.link(session.id, "claude", state_dir: tmpdir)).to be_nil if site == :pair
        end
      end
    end
  end

  # F: a schedule's pruned anchor, held, its head H saved. The sites that
  # take the hold before any archive check name nobody (Sharing looks for
  # no anchor's head); say, pair and push answer H from their free-side
  # check (Local#continued_as) before the hold.
  describe "held by F (a pruned anchor)" do
    include PrunedAnchor

    let(:root) { Dir.mktmpdir("sharing-anchor") }
    let(:dir) { File.join(root, "sessions") }
    let(:chain) { pruned_anchor_chain(dir) }
    let(:local) { Samagotchi::SessionAccess::Local.new(state_dir: dir) }

    after { FileUtils.rm_rf(root) }

    it "answers each site" do
      anchor = chain.anchor
      busy = "session #{anchor[0, 8]} is busy with another change; try again in a moment"
      at = Samagotchi::ContextCommand::Target.new(session_id: anchor, project_root: root, cwd: root, label: "session")
      source = Samagotchi::ContextSources::Source.new(name: "new", cmd: "echo hi", every_seconds: 60, why: nil, hint: nil,
                                                      scope: nil, added_by: "spec", created_at: nil)
      got = holding_transition(anchor, state_dir: dir) do
        {
          changing: (begin
            local.context_add(at, source)
            "added"
          rescue Samagotchi::ContextSources::Held => e
            e.message
          end),
          send: Samagotchi::SessionManager.deliver_turn(anchor, prompt: "hi", client_id: "cli:send", state_dir: dir,
                                                                bridge: -> {}).detail,
          invite: (begin
            local.invite(anchor, name: "Ann")
            "invited"
          rescue Samagotchi::SessionAccess::BadRequest => e
            e.message
          end),
          push: local.context_push(at, "notes", fetched("after")).then { |r| [r.status, r.next_id] }
        }
      end

      expect(got).to eq(changing: busy, send: busy, invite: busy, push: [:continued, chain.head])
    end
  end
end
