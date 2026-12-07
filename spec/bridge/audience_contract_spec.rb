# frozen_string_literal: true

require "spec_helper"
require "samagotchi/bridge/audience_contract"
require "samagotchi/bridge/audience_text_guard"
require "samagotchi/bridge/audience_gate"
require "samagotchi/redact"
require "support/participants_bundle"
require "samagotchi/web/participant_view"

# The contract a bundle's audience speaks (Bridge::AudienceContract): its
# lists are pinned. Changing one, or the shape of a listed owner event,
# bumps VERSION and the shipped bundle in the same commit.
RSpec.describe Samagotchi::Bridge::AudienceContract do
  it "pins version 1's outputs and interest" do
    expect(described_class::VERSION).to eq(1)
    expect(described_class::OUTPUTS).to eq(%w[
      turn_started turn_completed turn_canceled turn_failed verdict_recorded generation_chunk
      generation_completed context_status working_set_updated generation_retrying tool_call_started
      tool_call_completed turn_enqueued turn_dequeued prompt_restored input_merged question_requested
      question_answered question_cancelled continue_offered continue_resolved
    ])
    expect(described_class::INTEREST).to eq(described_class::OUTPUTS + %w[answer_display])
    expect(described_class::OUTPUTS & Samagotchi::Bridge::AudienceGate::NEVER).to eq([])
  end

  # The participants bundle's lists are the participant page's events
  # (ParticipantView::EVENTS, core's), all of them.
  it "holds the participants bundle's lists" do
    declaration = ParticipantsBundle.declaration
    page = Samagotchi::Web::ParticipantView::EVENTS.keys - %w[snapshot reset]
    expect(declaration.outputs).to match_array(page)
    expect(declaration.outputs - described_class::OUTPUTS).to eq([])
    expect(declaration.interest).to match_array(page + %w[answer_display])
    expect(declaration.interest - described_class::INTEREST).to eq([])
  end

  # REPLY_TEXT: where core's text guard reads a reply's text. Anywhere else
  # a key block split over two texts gets only Redact, which can't see it.
  describe "REPLY_TEXT" do
    let(:guard) { Samagotchi::Bridge::AudienceTextGuard.new(viewer: -> { Samagotchi::Redact::Viewer.new(secrets: []) }, blind: false) }
    let(:first) { "Here:\n-----BEGIN RSA PRIVATE KEY-----\nKEYONE\n" }
    let(:second) { "KEYTWO\n-----END RSA PRIVATE KEY-----\nafter\n" }

    it "is a generation_chunk's text, an assistant item's content and a drawing's chunk text" do
      expect(described_class::REPLY_TEXT).to eq(event: %w[generation_chunk text], item: %w[assistant content],
                                                drawing: %w[generation_chunk text])
      expect(Samagotchi::Bridge::AudienceTextGuard::CHUNK).to eq("generation_chunk")

      shown = [first, second].flat_map do |text|
        guard.event({ "type" => "generation_chunk" }, [{ type: :generation_chunk, text: text }])
      end
      expect(shown.map { |out| out[:text] }.join).not_to include("KEYONE", "KEYTWO")

      items = guard.items([{ role: "assistant", content: first }, { role: "assistant", content: second }])
      expect(items.map { |item| item[:content] }.join).not_to include("KEYONE", "KEYTWO")
    end

    it "is the only place: the second half of a block in another field gets only Redact" do
      viewer = Samagotchi::Redact::Viewer.new(secrets: [])
      shown = [first, second].flat_map do |text|
        guard.event({ "type" => "tool_call_started" }, [{ type: :tool_call_started, title: text }])
      end
      titles = shown.map { |out| Samagotchi::Redact.deep(out, viewer)[:title] }
      expect(titles.first).not_to include("KEYONE")
      expect(titles.last).to include("KEYTWO")
    end
  end
end
