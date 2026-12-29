# frozen_string_literal: true

# One command, which the bundle's button on an answer runs too.
class Plugin
  def register(chi)
    chi.command("/e2e-later", "the on-demand e2e bundle's command") { |args, _ctx| "later ran: #{args.lines.last}" }
  end
end
