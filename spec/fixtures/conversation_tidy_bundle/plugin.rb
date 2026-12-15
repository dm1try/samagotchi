# frozen_string_literal: true

# A sample bundle that changes what the model is sent with ctx.conversation
# alone (docs/plugins.md, "Editing what the model is sent"):
# - a before_generation hook masks an API key in the user's messages (a
#   replace: chi asks the user first, once per message);
# - /tidy drops big tool outputs between turns, when that frees more than
#   the next turn reads again; /tidy undo BATCH takes its edit back.
class Plugin
  KEY = /sk-[A-Za-z0-9]{6,}/
  BIG = 1000

  def register(chi)
    @asked = {}
    chi.on(:before_generation) { |_event, ctx| redact(ctx) }
    chi.command("/tidy", "drop big tool outputs from what the model is sent (/tidy undo BATCH)") { |args, ctx| tidy(args, ctx) }
  end

  private

  def redact(ctx)
    return unless ctx.respond_to?(:conversation)

    ctx.conversation.entries(kind: :message).each do |row|
      next if @asked[row.ref] || !row.text.match?(KEY)

      @asked[row.ref] = true
      ctx.conversation.edit([{ op: :replace, ref: row.ref, text: row.text.gsub(KEY, "[redacted]") }], note: "redact: API key")
    end
  end

  def tidy(args, ctx)
    verb, batch = args.split
    if verb == "undo"
      done = ctx.conversation.restore(batch)
      return done.refused.empty? ? "restored #{batch}. #{done.cost}" : "#{batch}: #{done.refused.first[:why]}"
    end

    refs = ctx.conversation.entries(kind: :tool_result).select { |row| row.tokens >= BIG && row.state == "sent" }.map(&:ref)
    return "nothing to tidy" if refs.empty?

    ops = [{ op: :drop, refs: refs }]
    plan = ctx.conversation.edit(ops, note: "tidy: big outputs", dry_run: true)
    return "not worth it: #{plan.cost}" unless plan.freed_tokens > plan.tail_tokens

    done = ctx.conversation.edit(ops, note: "tidy: big outputs")
    "dropped #{done.stored.join(", ")} (#{done.batch}). #{done.cost}"
  end
end
