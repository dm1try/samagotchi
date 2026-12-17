# frozen_string_literal: true

require "samagotchi/plugin/peer"

class Plugin < Samagotchi::Plugin::Peer
  PEER = "vibe"
  BUNDLE = "vibe-peer"
  NAME = "Vibe"
  APP = "Vibe"
  COMMAND = "/vibe"
  TOOL = "vibe_send"
  READ_TOOL = "vibe_read"
  LEGACY_INBOX = nil
  LEGACY_OUTBOX = nil
  STATUS_CARD = "vibe"
  SKILL_CARD = "vibe-skill"
  INLINE_CHARS = MAX_CHARS
  UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/
  SCRIPTS_DIRS = [File.join(__dir__, "scripts"), File.expand_path("../scripts", __dir__)].freeze
  USAGE = "usage: /vibe — status; /vibe pair or unpair; /vibe validate|context <text>; /vibe last; /vibe install-skill"
  TOOL_DESCRIPTION = "Send a part of this session's work to the paired Vibe session for validation, context or a " \
                     "question. Only when the user asks, or in reply to its peer turn. Messages wait for the user's " \
                     "next message in Vibe or the end of its running turn. Never send secrets or the whole conversation."
  TOOL_PARAMS = {
    kind: { type: "string", enum: KINDS, required: true, description: "validate, context or question" },
    title: { type: "string", required: true, description: "A short title" },
    text: { type: "string", required: true, description: "The part and what to check or ask" }
  }.freeze

  private

  def check_hint!(hint)
    raise SendError, "the pairing's address isn't a Vibe session id: pair again from Vibe" unless hint.match?(UUID)
  end

  # Temporary transport: remove when Vibe can receive messages itself (mistral-vibe#1238).
  def deliver_post(ctx, hint, kind:, title:, text:, ref:, message:)
    ctx.peers.outbox_add(PEER, address: hint, ref: ref, kind: kind, title: title, text: text)
  rescue Samagotchi::PeerMailbox::Invalid => e
    raise SendError, e.message
  end

  def paired_lines(hint) = ["**paired** with a Vibe session", "Vibe session: `#{hint}`"]
  def transport_line = "Handed over by Vibe's hooks (chi peer mail): checked on Vibe 3.2.4."
  def send_label = "for Vibe"
  def sent_words(kind, title, _where) = "waiting for Vibe: #{kind} · #{title}"
  def follow_up(_kind) = "it gets this with your next message there, or when its running turn ends (a validate or a question)."
  def peer_dir = ENV.fetch("VIBE_HOME", "").strip.empty? ? File.join(Dir.home, ".vibe") : File.expand_path(ENV["VIBE_HOME"])
  def setup_paragraph(_ctx) = "Quit Vibe and run `vibe --resume <id>` after installing."
  def start_here(_ctx) = USAGE

  def status_extra_lines(ctx)
    ctx.peers.outbox(PEER).map do |row|
      state = row.state == "delivered" ? "handed over #{Time.iso8601(row.delivered_at).localtime.strftime("%H:%M")}" : row.state
      "#{state} · #{row.kind} · #{row.title} · #{row.ref}"
    end
  end
end
