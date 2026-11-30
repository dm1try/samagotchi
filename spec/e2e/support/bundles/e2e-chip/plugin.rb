# frozen_string_literal: true

# The e2e suite's bundle chip (ctx.chips): /e2e-chip sets a warn chip whose
# card has one button, /e2e-chip next; that one changes the chip and says so,
# for the plugin chip scenario.
class Plugin
  def register(chi)
    chi.command("/e2e-chip", "sets the e2e chip: /e2e-chip, /e2e-chip next", anytime: true) do |args, ctx|
      if args.to_s.strip == "next"
        ctx.chips.set("probe", label: "probe · next", body: "Moved on.")
        "e2e-chip: next"
      else
        ctx.chips.set("probe", label: "probe · first", state: :warn, title: "the e2e chip",
                               body: "The **e2e** chip.\n\nIts second line.",
                               actions: [{ label: "Next", command: "/e2e-chip next", primary: true }])
        "e2e-chip: set"
      end
    end
  end
end
