# frozen_string_literal: true

class Plugin
  def register(chi)
    chi.tool "e2e_find", "Find a file for the e2e working-set marker",
             params: { path: { type: "string", required: true } },
             label: "finding" do |args, ctx|
      ctx.found([{ kind: "file", path: args["path"] }]) if ctx.respond_to?(:found)
      "Found #{args["path"]}"
    end
  end
end
