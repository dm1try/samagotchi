# frozen_string_literal: true

class Plugin
  def register(chi)
    chi.tool "knowledge_search", "Find a file and memory for the e2e working-set marker", declare: :always,
             params: { path: { type: "string", required: true }, memory: { type: "string", required: true } },
             label: "searching" do |args, ctx|
      if ctx.respond_to?(:found)
        ctx.found([{ kind: "file", path: args["path"] }, { kind: "memory", name: args["memory"] }])
      end
      "Found #{args["path"]} and memory #{args["memory"]}"
    end
  end
end
