# frozen_string_literal: true

require "securerandom"
require "tmpdir"
require "spec_helper"
require "samagotchi/continue_intent"
require "samagotchi/session_chain/sharing"
require_relative "../support/pruned_anchor"
require_relative "../support/transition_holder"

# SessionChain::Sharing.under: each holder condition → the value
# (spec/session_transition_sharing_spec.rb drives the sites).
RSpec.describe Samagotchi::SessionChain::Sharing do
  include TransitionHolder
  include PrunedAnchor

  let(:root) { Dir.mktmpdir("sharing-value") }
  let(:tmpdir) { File.join(root, "sessions") }
  let(:session) { saved_session }

  after { FileUtils.rm_rf(root) }

  def saved_session(continues: nil)
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: root, continues: continues)
                       .tap { |s| s.save(state_dir: tmpdir) }
  end

  def sharing(id = session.id) = described_class.under(id, state_dir: tmpdir) { |value| value }

  it "yields nil when the shared hold is taken" do
    expect(sharing).to be_nil
  end

  it "fails closed for an id that is no session id: held, nobody named, nothing made" do
    ["../etc", "a/b", "", nil].each do |id|
      held = sharing(id)

      expect(held).to have_attributes(class: described_class::Held, kind: nil)
      expect(held.refusal).to be_a(Samagotchi::SessionTransition::Busy)
    end
    expect(Dir.exist?(tmpdir)).to be(false)
  end

  it "yields nil to the thread that holds the lock exclusively" do
    held = Samagotchi::SessionTransition.exclusive([session.id], kind: :delete, state_dir: tmpdir) { sharing }

    expect(held).to be_nil
  end

  it "moves to a continue's new link in flight, saved or not" do
    following = SecureRandom.uuid
    moved = holding_transition(session.id, state_dir: tmpdir, successor: following) { sharing }
    expect(moved).to have_attributes(class: described_class::Moved, kind: :continue, id: following, in_flight?: true)
    expect(moved.refusal.message).to eq("session #{session.id[0, 8]} is being continued as #{following}")

    saved = saved_session(continues: session.id).id
    moved = holding_transition(session.id, state_dir: tmpdir, successor: saved) { sharing }
    expect(moved).to have_attributes(kind: :continue, id: saved, in_flight?: true)
  end

  it "is held with the holder's kind when nobody is named" do
    { nil => "busy with another change", continue: "being continued", delete: "being deleted",
      stop: "being stopped", archive: "being archived" }.each do |kind, words|
      held = holding_transition(session.id, state_dir: tmpdir, kind: kind) { sharing }

      expect(held).to have_attributes(class: described_class::Held, kind: kind)
      expect(held.refusal).to be_a(Samagotchi::SessionTransition::Busy)
      expect(held.refusal.message).to eq("session #{session.id[0, 8]} is #{words}; try again in a moment")
    end
  end

  it "reads no crashed continue's intent under a stop" do
    FileUtils.mkdir_p(Samagotchi::Session.session_dir(session.id, state_dir: tmpdir))
    Samagotchi::ContinueIntent.write(File.join(Samagotchi::Session.session_dir(session.id, state_dir: tmpdir),
                                               Samagotchi::ContinueIntent::FILE), successor_id: saved_session.id,
                                                                                  previously_archived: [])

    expect(holding_transition(session.id, state_dir: tmpdir, kind: :stop) { sharing })
      .to have_attributes(class: described_class::Held, kind: :stop)
  end

  it "moves to a saved successor under every kind, the holder's kind kept" do
    following = saved_session(continues: session.id).id

    [nil, :continue, :delete, :archive].each do |kind|
      moved = holding_transition(session.id, state_dir: tmpdir, kind: kind) { sharing }

      expect(moved).to have_attributes(class: described_class::Moved, kind: kind, id: following, in_flight?: false)
      expect(moved.refusal.message).to eq("session #{session.id[0, 8]} was continued as #{following}")
      expect(moved.busy.kind).to eq(kind)
    end
  end

  it "names no schedule's anchor head: a pruned anchor held is held" do
    chain = pruned_anchor_chain(tmpdir)

    expect(holding_transition(chain.anchor, state_dir: tmpdir) { sharing(chain.anchor) })
      .to have_attributes(class: described_class::Held, kind: nil)
  end
end
