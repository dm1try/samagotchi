# frozen_string_literal: true

require "tmpdir"
require "spec_helper"
require "support/participants_bundle"
require "samagotchi/share_terms"

RSpec.describe Samagotchi::ShareTerms, :participants_installed do
  let(:root) { Dir.mktmpdir("share-terms") }
  let(:state_dir) { File.join(root, "sessions") }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: root)
  end

  after { FileUtils.rm_rf(root) }

  def live(features:, audiences:)
    Samagotchi::WorkerLink::Live.new(
      sidecar: Samagotchi::WorkerSidecar.new(port: 4321, features: features, audiences: audiences)
    )
  end

  it "allows an invite when one live worker read serves the participant audience" do
    link = live(features: [Samagotchi::Delivery::PARTICIPANT_ROLE_FEATURE], audiences: { "participant" => 1 })
    expect(Samagotchi::WorkerLink).to receive(:live).with(session.id, state_dir: state_dir).once.and_return(link)
    expect(Samagotchi::WorkerLink).not_to receive(:live_features)

    terms = described_class.of(session, state_dir: state_dir)

    expect(terms.refusal).to be_nil
    expect(terms.warning).to include("a participant's turns act in this session")
  end

  it "refuses an invite when the live worker does not serve the participant audience" do
    link = live(features: [Samagotchi::Delivery::PARTICIPANT_ROLE_FEATURE], audiences: {})
    allow(Samagotchi::WorkerLink).to receive(:live).and_return(link)

    terms = described_class.of(session, state_dir: state_dir)

    expect(terms.code).to eq(described_class::AUDIENCE_NOT_SERVED)
    expect(terms.refusal).to include(session.id[0, 8], "doesn't serve participants", "participants bundle",
                                     "chi sessions restart #{session.id[0, 8]}")
  end

  it "does not refuse when no worker is live" do
    allow(Samagotchi::WorkerLink).to receive(:live).and_return(nil)

    expect(described_class.of(session, state_dir: state_dir).refusal).to be_nil
  end

  it "refuses an N-1 worker as too old before checking its missing audience" do
    allow(Samagotchi::WorkerLink).to receive(:live).and_return(live(features: [], audiences: {}))

    terms = described_class.of(session, state_dir: state_dir)

    expect(terms.code).to eq(described_class::OLDER_WORKER)
    expect(terms.refusal).to include("worker is too old", "restart the session first")
  end
end
