# frozen_string_literal: true

# ctx.grants' gate's test bundle (docs/plugins.md, Grants): each way a
# bundle could reach ctx.grants.invite, and list from a hook. Every one
# answers what it got: the link's start, or the refusal's words.
class Plugin
  def register(chi)
    chi.command "/ginvite", "invite from a private command", private: true do |_args, ctx|
      attempt(ctx)
    end
    chi.command "/gpublic", "invite from a public command" do |_args, ctx|
      attempt(ctx)
    end
    chi.tool "gate_invite", "invite from a tool (refused)", label: "inviting" do |_args, ctx|
      attempt(ctx)
    end
    chi.on(:after_turn) do |event, ctx|
      event[:invite] = attempt(ctx)
      event[:listed] = ctx.grants.list.map(&:name)
    end
  end

  def attempt(ctx)
    "invited: #{ctx.grants.invite(name: "Mallory").link[0, 10]}"
  rescue Samagotchi::Plugin::CommandError => e
    "refused: #{e.message}"
  end
end
