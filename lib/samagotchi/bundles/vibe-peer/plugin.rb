# frozen_string_literal: true

require "samagotchi/plugin/peer"
require "json"
require "shellwords"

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
  rescue ArgumentError => e # why chi took nothing: the outbox is full, the message too long
    raise SendError, e.message
  end

  def paired_lines(hint) = ["**paired** with a Vibe session", "Vibe session: `#{hint}`"]
  def transport_line = "Handed over by Vibe's hooks (chi peer mail): checked on Vibe 3.2.4."
  def command_description = "Vibe pairing: status, pair, unpair, validate, context, last or install-skill"
  def send_label = "for Vibe"
  def sent_words(kind, title, _where) = "waiting for Vibe: #{kind} · #{title}"
  def follow_up(_kind) = "it gets this with your next message there, or when its running turn ends (a validate or a question)."
  def command_send_result(sent, kind, last:) = "#{sent}; #{follow_up(kind)}"
  def last_send_detail(_sent) = ""
  def peer_dir = ENV.fetch("VIBE_HOME", "").strip.empty? ? File.join(Dir.home, ".vibe") : File.expand_path(ENV["VIBE_HOME"])

  def setup_paragraph(_ctx)
    say = JSON.generate("#{chi_path} peer say")
    pair = JSON.generate("#{chi_path} peer pair")
    setup = "After installing, quit Vibe and run `vibe --resume <id>`: an open Vibe does not load new hooks, even with " \
      "`/reload-plugins`. Add these lines to `#{File.join(peer_dir, "config.toml")}` (into its existing " \
      "`[tools.bash]` section if present):\n\n```toml\n[tools.bash]\nallowlist_extra = [#{say}, #{pair}]\n```\n\n" \
      "Without these lines, Vibe asks for your OK each time it runs chi (to pair and to send each answer).\n\n" \
      "chi never edits config.toml."
    [setup, launcher_warning].compact.join("\n\n")
  end

  # hook_chi as a plain path, not quoted for the shell.
  def chi_path = Shellwords.split(hook_chi).first

  def start_here(_ctx) = USAGE

  def plugin_root = File.join(peer_dir, "plugins", "chi-peer")

  def install_files(ctx)
    source = self.class::SCRIPTS_DIRS.map { |dir| File.join(dir, SKILL_FILE) }.find { |path| File.file?(path) }
    return nil unless source

    manifest = { "$schema" => "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json",
                 "name" => "chi-peer", "version" => "0.1.0",
                 "extensions" => { "ai.mistral.vibe" => { "schemaVersion" => 1 } } }
    skill = File.read(source).gsub("__CHI_SHIM__", hook_chi)
    {
      File.join(plugin_root, "plugin.json") => "#{JSON.pretty_generate(manifest)}\n",
      File.join(plugin_root, "ai.mistral.vibe", "hooks.toml") => hooks_text(ctx),
      File.join(plugin_root, "skills", "chi-peer", "SKILL.md") => skill
    }
  end

  def hooks_text(ctx)
    flags = Shellwords.escape(File.join(File.dirname(ctx.session_state_dir), "peer_outbox", PEER))
    chi = hook_chi
    uuid = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
    prefix = "in=$(cat); sid=$(printf '%s' \"$in\" | sed -n 's/.*\"session_id\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p'); " \
             "printf '%s\\n' \"$sid\" | grep -Eq '^#{uuid}$' || exit 0; "
    waiting = "[ -d #{flags}/waiting/\"$sid\" ]"
    offered = "[ -d #{flags}/offered/\"$sid\" ]"
    ended = "[ -d #{flags}/ended/\"$sid\" ]"
    pair = "printf '%s' \"$in\" | grep -iEq '\"prompt\"[[:space:]]*:[[:space:]]*\"([^\"\\\\]|\\\\.)*pair with chi'"
    tail = "; [ -x #{chi} ] || exit 0; printf '%s' \"$in\" | #{chi} peer mail vibe 2>/dev/null || true"
    [["mail", "pre_agent", "#{waiting} || #{offered} || #{pair}"],
     ["llm", "pre_llm", offered],
     ["end", "post_agent", "#{waiting} || #{offered} || #{ended}"]].map do |name, type, test|
      command = "#{prefix}#{test} || exit 0#{tail}"
      "[[hooks]]\nname = #{JSON.generate(name)}\ntype = #{JSON.generate(type)}\nmatch = \"main\"\n" \
        "timeout = 10\ncommand = #{JSON.generate(command)}\n"
    end.join("\n")
  end

  def skill_differs?(ctx)
    files = install_files(ctx)
    files && files.keys.any? { |path| File.exist?(path) } &&
      files.any? { |path, text| !File.file?(path) || File.read(path) != text }
  end

  def skill_installed?(ctx)
    files = install_files(ctx)
    files && files.all? { |path, text| File.file?(path) && File.read(path) == text }
  rescue SystemCallError
    false
  end

  def install_skill(ctx, yes:)
    files = install_files(ctx)
    return "/vibe install-skill: skill missing; reinstall vibe-peer" unless files

    if yes
      return "/vibe install-skill: it writes Vibe's plugin, so it runs only when you tap Install or type it" unless ctx.user_typed?

      files.each do |path, text|
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, text)
      end
      ctx.card(id: SKILL_CARD, title: "Vibe's chi-peer skill",
               body: "Installed `#{plugin_root}`. #{setup_paragraph(ctx)}")
      return nil
    end

    changed = files.any? { |path, text| !File.file?(path) || File.read(path) != text }
    body = files.map do |path, text|
      state = if !File.file?(path)
                "Not installed yet:\n\n```\n#{text}\n```"
              elsif File.read(path) == text
                "Installed and up to date."
              else
                "Different:\n\n```diff\n#{diff(path, text)}\n```"
              end
      "`#{path}`\n\n#{state}"
    end
    actions = changed ? [{ label: "Install or replace", command: "/vibe install-skill --yes" }] : []
    ctx.card(id: SKILL_CARD, title: "Vibe's chi-peer skill", body: (body + [setup_paragraph(ctx)]).join("\n\n"),
             actions: actions)
    nil
  rescue SystemCallError => e
    "/vibe install-skill: #{e.message}"
  end

  def status_extra_lines(ctx)
    lines = [launcher_warning].compact
    return lines unless ctx.session_id

    rows = ctx.peers.outbox(PEER)
    recent = rows.last(10)
    older = rows.length - recent.length
    lines << "… #{older} older" if older.positive?
    lines + recent.map do |row|
      state = row.state == "delivered" ? "handed over #{Time.iso8601(row.delivered_at).localtime.strftime("%H:%M")}" : row.state
      "#{state} · #{row.kind} · #{row.title} · #{row.ref}"
    end
  end

  def launcher_warning
    path = chi_path
    return nil if File.file?(path) && File.executable?(path)

    "chi's launcher `#{path}` is missing or not executable: start a chi session worker or restart one " \
      "with `chi sessions restart <id>`."
  end
end
