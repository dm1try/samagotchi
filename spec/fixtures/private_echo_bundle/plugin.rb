# frozen_string_literal: true

require "securerandom"

# The private command road's test bundle (docs/plugins.md, Commands:
# private: and params:): /pecho answers with the typed name and a link
# made in the handler (so it exists only in the answer), /psleep sleeps,
# /preply answers with a reply (rows, asked actions, a secret with its QR
# code: ctx.reply), /pubreply is a public command returning one (its
# error), and /pubecho is a public control.
class Plugin
  PECHO = { name: { required: true, rest: true, max: 64 }, cap: { type: "number" } }.freeze
  PSLEEP = { seconds: { type: "number", required: true } }.freeze
  PREPLY = { action: { enum: %w[list cap], default: "list" }, who: {}, dollars: { type: "number", label: "Cap $" },
             account: { placeholder: "Their account", help: "The link opens only for them.", input: "email" } }.freeze
  # The secret's text starts so; its label, its note and a row's title carry
  # markers too: a run's files are searched for them.
  SECRET = "https://example.com/j/SECRETMARK"

  def register(chi)
    chi.command "/pecho", "answer with the name and a fresh link, only to the asker", private: true, params: PECHO do |values, _ctx|
      "pecho answer: #{values["name"]} cap=#{values["cap"].inspect} link=chp_#{SecureRandom.hex(12)}"
    end
    chi.command "/psleep", "sleep N seconds, then answer", private: true, params: PSLEEP do |values, _ctx|
      sleep values["seconds"] # sleep-ok: the slowness is the behaviour under test
      "psleep done after #{values["seconds"]}s"
    end
    chi.command "/preply", "answer with a reply, only to the asker", private: true, params: PREPLY do |values, ctx|
      reply(ctx, values)
    end
    chi.command "/pubreply", "public: a reply is its error" do |_args, ctx|
      ctx.reply(body: "never shown")
    end
    chi.command "/pubecho", "public control: answer with the words", anytime: true do |args, _ctx|
      "pubecho answer: #{args}"
    end
  end

  def reply(ctx, values)
    capped = values["action"] == "cap"
    ctx.reply(title: "People", body: "**Two** here", warn: "Anyone with the link can join.",
              rows: [{ title: "ROWMARK Alex", note: "here now", sub: capped ? "cap $#{values["dollars"]}" : "spent $1",
                       dot: true, state: :ok },
                     { title: "Bo", sub: "capped", dot: :off, state: :warn },
                     { title: "Cy", sub: "revoked", group: "Ended" }],
              actions: [{ label: "Cap", row: 0, command: "/preply", values: { action: "cap", who: "p_ab12cd", dollars: 2 },
                          ask: ["dollars"] },
                        { label: "Revoke", row: 0, command: "/preply cap p_ab12cd 0", confirm: "End Alex's access?" },
                        { label: "Invite", command: "/preply", ask: %w[account], open: true, primary: true },
                        { label: "Help", url: "https://example.com/help" }],
              secret: (capped ? nil : secret))
  end

  def secret
    { text: "#{SECRET}#{SecureRandom.hex(4)}", label: "LABELMARK Alex's link", note: "NOTEMARK shown once", qr: true }
  end
end
