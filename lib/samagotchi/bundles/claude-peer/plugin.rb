# frozen_string_literal: true

require "io/wait"
require "json"
require "socket"
require "samagotchi/plugin/peer"

# claude-peer (docs/bundles.md, The claude-peer bundle): a live link between
# this chi session and a Claude Code session the user works with. Claude
# pairs (its chi-peer skill, scripts/pair: `chi peer pair claude <id>
# --address <socket>`), the pairing's address being its per-session inbox
# socket (CLAUDE_CODE_MESSAGING_SOCKET); its answers come back as messages
# in the session's mailbox (`chi peer say claude <id>`), each a note that may
# wake chi (docs/peers.md).
#
# The claude_send tool sends a part of the work (a plan step, a diff, a
# finding) to that socket as one JSON line, the format Claude Code's inbox
# takes: {"type":"user","message":{"role":"user","content":"…"}}. It is
# undocumented (found in Claude Code 2.1.296), and a line it can't parse is
# dropped silently, so the format lives in one place: #line. The message
# starts with a header, `chi <id> · <kind> · <title>`, and `ref: <send id>`
# (the answer's re); a short part follows inline, a long one goes to a file
# under the bundle's data dir (sessions/<id>/, removed with the session) and
# the message names it (`payload: <path>`). No auth line: optional on macOS and Linux; native
# Windows, which needs one, isn't supported.
#
# The tool is declared whether or not Claude is paired, so pairing never
# changes the tools (no prompt rebuild). Without a paired Claude it fails
# with how to pair.
#
# /claude (anytime: it only reads files, writes one and posts to a socket)
# lets the user send without the model: `/claude` alone is a status card
# (paired or not, the socket and whether it is there, the last send, the
# last message from Claude); `/claude validate|context <text>` sends the
# text as it is, titled by its first line; `/claude last` sends the model's
# last completed answer as context (mid-turn, a worker's ctx.messages holds
# the running turn's partial text, so the before_turn and after_turn hooks
# keep what was completed); `/claude install-skill` shows a card with
# Claude's chi-peer skill's target and an Install action (`--yes`), the card
# being the user's consent: the copy happens in-process, where no guardrail
# sees it; and "Add the start hook…" (`/claude install-hook`: the merged
# settings as a diff), whose card's Add (`--yes`, only on the user's own
# tap) merges the SessionStart hook that runs `chi
# peer announce claude` into Claude Code's settings.json. `/claude pair`
# pairs with a Claude Code session here, no id copied (Plugin::PeerPairing). The skill is scripts/chi-peer-SKILL.md beside this file, with the
# installed scripts/pair path and the payload folder written in.
#
# In the web, selecting text offers "Confirm with Claude" (chi.annotation):
# it fills the composer with
# `/claude validate` and the quote, for the user to add what to confirm.
# Such a text is titled by its first quoted line, not the quote's
# `From your thinking:` label.
#
# What the peer bundles share (the tool, the command, the cards, payloads)
# is Samagotchi::Plugin::Peer; this class has Claude's strings and the
# socket transport.
class Plugin < Samagotchi::Plugin::Peer
  PEER = "claude"
  # The context sources an older claude-peer paired through: only the
  # status card's "paired the old way" line reads them. Remove after the
  # next release.
  LEGACY_INBOX = "claude-inbox"
  LEGACY_OUTBOX = "claude-outbox"
  BUNDLE = "claude-peer"
  NAME = "Claude"
  APP = "Claude Code"
  COMMAND = "/claude"
  TOOL = "claude_send"
  READ_TOOL = "claude_read"
  # The socket must take the line within this long.
  WRITE_SECONDS = 5
  # The Claude Code version the wire format was checked on.
  CHECKED_ON = "Claude Code 2.1.296"
  STATUS_CARD = "claude"
  SKILL_CARD = "claude-skill"
  USAGE = "usage: /claude — whether a Claude Code session is paired (else the ones here); /claude pair — pair the one " \
          "here, or wait for one and list them; /claude pair <id8> — pair that one; /claude show <id8> — bring its kitty " \
          "window to the front; /claude start — open Claude Code in a kitty window, paired when it starts; /claude show — " \
          "bring that window to the front; /claude unpair — end the pairing or the wait; /claude validate <text> | context <text> — " \
          "send the text to it; /claude last — send the last answer as context; /claude install-skill — install Claude's " \
          "chi-peer skill, which pairs; /claude install-hook [--yes] — Claude Code's start hook, which lists a Claude here"
  # The shipped bundle keeps scripts/ beside plugin.rb; an installed one
  # has plugin/plugin.rb and scripts/ beside plugin/.
  SCRIPTS_DIRS = [File.join(__dir__, "scripts"), File.expand_path("../scripts", __dir__)].freeze

  TOOL_DESCRIPTION = "Send a part of this session's work (a plan step, a diff, a finding, your " \
                     "last answer) to the Claude Code session paired with it, for Claude to " \
                     "validate, to take as context, or to answer a question about. Only when the " \
                     "user asks for it, or to reply to its answer in a peer turn. Needs a paired " \
                     "Claude Code session: without one it fails, and the user pairs from Claude. " \
                     "Claude's answer comes back later as a message from your peer agent Claude, " \
                     "with its text (a validate's wakes you): don't wait or poll. Never send " \
                     "secrets or the whole conversation."
  TOOL_PARAMS = {
    kind: { type: "string", enum: KINDS, required: true,
            description: "validate: check this part and answer with a verdict; context: for Claude to know, no " \
                         "answer expected; question: answer the question in text" },
    title: { type: "string", required: true,
             description: "A short one-line title for the part; Claude's answer names it" },
    text: { type: "string", required: true,
            description: "The part itself and what to check or ask, as Claude should read it; name the files, " \
                         "functions or diff range to look at. A long text goes to a file Claude reads" }
  }.freeze

  # Claude lists itself here (its start hook, chi peer announce): /claude
  # pair finds the sessions open in this project.
  def announces? = true

  # Its inbox socket missing: that Claude ended (a resume pairs again with a
  # new one). No address (answers only) isn't gone.
  def link_gone?(link) = link.socket_gone?

  # Its start hook (Claude Code's SessionStart: chi peer announce claude),
  # added to settings.json from the skill card's "Add the start hook".
  def start_hook? = true

  # The one JSON line Claude Code's inbox socket takes.
  def line(content) = "#{JSON.generate(type: "user", message: { role: "user", content: content })}\n"

  private

  # The paired Claude's inbox socket: the pairing's address.
  def check_hint!(hint)
    raise SendError, "the pairing's address isn't a socket path (#{hint}): pair again from Claude" unless hint.start_with?("/")
  end

  def paired_lines(socket)
    there = File.socket?(socket) ? "there" : "**missing**: that Claude session ended or restarted, pair again"
    ["**paired** with a Claude Code session", "socket: `#{socket}` (#{there})"]
  end

  def transport_line
    "The inbox's format is undocumented: checked on #{CHECKED_ON}. A Claude that bypasses permissions holds peer " \
      "messages for approval."
  end

  def setup_paragraph(ctx)
    rule = "Read(#{tilde(ctx.data_dir)}/**)"
    "So Claude isn't asked before reading a long part's file, add `#{rule}` to Claude Code's permissions " \
      "(`permissions.allow` in its settings.json); chi never changes Claude's settings without your tap."
  end

  # Claude Code's config folder: CLAUDE_CONFIG_DIR, else ~/.claude.
  def peer_dir
    dir = ENV.fetch("CLAUDE_CONFIG_DIR", "").strip
    dir.empty? ? File.join(Dir.home, ".claude") : File.expand_path(dir)
  end

  def post(socket, text)
    UNIXSocket.open(socket) { |conn| write_all(conn, line(text)) }
  rescue Errno::ENOENT, Errno::ECONNREFUSED, Errno::ENOTSOCK
    raise SendError, "that Claude session is gone (no inbox at #{socket}): pair again from Claude"
  rescue SystemCallError, IOError => e
    raise SendError, "couldn't send to Claude: #{e.message}"
  end

  def write_all(conn, data)
    data = data.b
    until data.empty?
      written = conn.write_nonblock(data, exception: false)
      if written == :wait_writable
        raise SendError, "Claude's inbox didn't take the message in #{WRITE_SECONDS} s" unless conn.wait_writable(WRITE_SECONDS)

        next
      end
      data = data.byteslice(written..)
    end
  end
end
