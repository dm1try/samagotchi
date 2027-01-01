# frozen_string_literal: true

require "samagotchi/tool_declarations"
require "samagotchi/toolkit"
require "samagotchi/tools/builtins"

# The rendered texts are pinned byte-for-byte by prompt_snapshot_spec; this
# checks the schema table itself: the built-ins' (plugin tools' schemas are
# flattened for the native prompts, below).
RSpec.describe Samagotchi::ToolDeclarations do
  def closed_surface(tools, **registry_options)
    registry = Samagotchi::Tools::Builtins.registry(**registry_options)
    kits = Samagotchi::Toolkit.kits(config: { "spec" => { "tools" => tools } })
    toolkit = Samagotchi::Toolkit.new(name: "spec").resolve(kits)
    Samagotchi::Tools::ToolSurface.for(registry, toolkit: toolkit)
  end

  it "is the built-in registry's schemas, in order, and declares every built-in tool class" do
    expect(Samagotchi::Tools::ToolSurface.for(Samagotchi::Tools::Builtins.default).schemas).to eq(described_class::TOOL_SCHEMAS)
    expect(described_class::TOOL_SCHEMAS.map { |s| s[:name] })
      .to match_array(Samagotchi::Tools::Builtins::CLASSES.map { |t| t::NAME })
  end

  it "describes forward in a few short sentences, without the word sessions are searched by" do
    schema = described_class::TOOL_SCHEMAS.find { |tool| tool[:name] == "forward" }

    expect(schema[:description]).to eq("Your user's message is for another project? Pass it on with this, word for word, also after they " \
                                       "told you which project: don't work in that project's folder from here, unless they ask you to. " \
                                       "It runs there and nothing comes back: tell your user where it went. At most 3 a turn.")
    expect(schema[:description]).not_to match(/session/i)
  end

  it "describes list_projects without the sessions search keyword" do
    schema = described_class::TOOL_SCHEMAS.find { |tool| tool[:name] == "list_projects" }

    expect(schema[:description]).to eq("List your user's projects: name, folder, last activity, open questions and a one-line card.")
  end

  it "doesn't tell the model that a big forget asks the user" do
    expect(described_class::FORGET_OUTPUTS_SCHEMA[:description]).to end_with("restore takes its id (like b3f9a) too.")
  end

  it "keeps execute's description byte-identical when both task tools are declared" do
    expected = "Run any shell command in a working directory (defaults to the project root) and see stdout, stderr, and " \
               "exit code. Large output may be truncated to a head+tail preview with metadata. A command still running " \
               "at the time limit, or after a few seconds when a message from the user is waiting, keeps running as a " \
               "background task (by default): the result gives its task_id, and task_wait waits for it. Don't " \
               "background with &; use task_create."
    expect(described_class::TOOL_SCHEMAS.first[:description]).to eq(expected)

    [{}, { task_finish_notes: true }, { command_description: false },
     { task_finish_notes: true, command_description: false }].each do |options|
      surface = closed_surface(%w[execute task_create task_wait], **options)
      schemas = surface.schemas
      expected_description = expected
      if options[:task_finish_notes]
        expected_description = expected_description.sub(
          "and task_wait waits for it.", "and task_wait waits for it; #{described_class::TASK_FINISH_LINE}"
        )
      end
      expect(schemas.find { |schema| schema[:name] == "execute" }[:description]).to eq(expected_description)
      expect(described_class.gemma_declarations(schemas))
        .to eq(described_class.gemma_declarations(surface.declared.map(&:schema)))
      expect(described_class.qwen_declarations(schemas))
        .to eq(described_class.qwen_declarations(surface.declared.map(&:schema)))
      expect(described_class.chat_schemas(schemas)).to eq(described_class.chat_schemas(surface.declared.map(&:schema)))
    end
  end

  it "mentions only task tools the closed toolkit declares in execute's description" do
    without_tasks = closed_surface(%w[execute]).schemas.find { |schema| schema[:name] == "execute" }[:description]
    with_wait = closed_surface(%w[execute task_wait]).schemas.find { |schema| schema[:name] == "execute" }[:description]
    with_create = closed_surface(%w[execute task_create]).schemas.find { |schema| schema[:name] == "execute" }[:description]
    with_finish_without_wait = closed_surface(%w[execute], task_finish_notes: true)
      .schemas.find { |schema| schema[:name] == "execute" }[:description]

    expect(without_tasks).to include("the result gives its task_id", "Don't background with &.")
    expect(without_tasks).not_to include("task_wait", "task_create")
    expect(with_wait).to include("the result gives its task_id", "task_wait waits for it")
    expect(with_wait).not_to include("task_create")
    expect(with_create).to include("the result gives its task_id", "use task_create")
    expect(with_create).not_to include("task_wait")
    expect(with_finish_without_wait).to include("If you end your turn before it finishes")
    expect(with_finish_without_wait).not_to include("task_wait", "task_create")
  end

  # The row title (ToolView, ToolActivity.tool_title); only execute has it:
  # task_create's commands are mostly one step, their own title.
  it "offers execute an optional description after its command, and only execute" do
    execute = described_class::TOOL_SCHEMAS.find { |s| s[:name] == "execute" }
    expect(execute[:parameters][:properties].keys).to eq(%i[command description cwd])
    expect(execute[:parameters][:required]).to eq(["command"])
    with = described_class::TOOL_SCHEMAS.select { |s| s.dig(:parameters, :properties, :description) }.map { |s| s[:name] }
    expect(with).to eq(%w[execute memory_write register_reminder])
  end

  it "declares no description on execute with execute.description off, in every format" do
    schemas = Samagotchi::Tools::ToolSurface.for(Samagotchi::Tools::Builtins.registry(command_description: false)).schemas
    execute = schemas.find { |s| s[:name] == "execute" }
    expect(execute[:parameters][:properties].keys).to eq(%i[command cwd])
    expect(schemas - [execute]).to eq(described_class::TOOL_SCHEMAS.reject { |s| s[:name] == "execute" })
    expect(described_class.gemma_declarations(schemas)).not_to include("What this command does")
    expect(described_class.qwen_declarations(schemas)).not_to include("What this command does")
    expect(described_class.chat_schemas(schemas).to_s).not_to include("What this command does")
    expect(described_class.gemma_declarations).to include("What this command does")
    expect(described_class::TOOL_SCHEMAS.find { |s| s[:name] == "execute" }.dig(:parameters, :properties))
      .to include(:description)
  end

  it "tells the model a task it leaves running is reported when it finishes, only for a worker's finish wake" do
    schemas = Samagotchi::Tools::ToolSurface.for(Samagotchi::Tools::Builtins.registry(task_finish_notes: true)).schemas
    changed = schemas.reject { |s| described_class::TOOL_SCHEMAS.include?(s) }
    expect(changed.map { |s| s[:name] }).to eq(%w[execute task_create])
    expect(changed.map { |s| s[:description] }).to all(include("end your turn before it finishes, chi tells you when it does"))
    expect(Samagotchi::Tools::ToolSurface.for(Samagotchi::Tools::Builtins.registry).schemas).to eq(described_class::TOOL_SCHEMAS)
  end

  it "only overrides parameters that exist" do
    described_class::GEMMA_PARAM_OVERRIDES.each do |tool, params|
      schema = described_class::TOOL_SCHEMAS.find { |s| s[:name] == tool }
      expect(schema).not_to be_nil, "unknown tool #{tool}"
      expect(schema[:parameters][:properties].keys).to include(*params.keys)
    end
  end
end

# The chat loop's tools: the shared schemas plus what only a JSON Schema
# consumer uses (F3); the native prompts render the shared table unchanged.
RSpec.describe Samagotchi::ToolDeclarations, ".chat_schemas" do
  let(:schemas) { described_class.chat_schemas }

  it "limits the memory scopes to project and system" do
    %w[memory_read memory_write].each do |name|
      scope = schemas.find { |schema| schema[:name] == name }[:parameters][:properties][:scope]
      expect(scope[:enum]).to eq(%w[project system])
    end
  end

  it "limits a forward's message to the three it can send" do
    message = schemas.find { |schema| schema[:name] == "forward" }[:parameters][:properties][:message]
    expect(message[:enum]).to eq(Samagotchi::Tools::Forward::MESSAGES)
  end

  it "lets memory_write go without content (the description-only form)" do
    params = schemas.find { |schema| schema[:name] == "memory_write" }[:parameters]
    expect(params[:required]).to eq(%w[name scope])
    expect(params[:properties][:description][:description]).to include("without content")
    expect(params[:properties][:remove][:type]).to eq("boolean")
  end

  it "states memory_write's description limit from the tool's own constant" do
    params = schemas.find { |schema| schema[:name] == "memory_write" }[:parameters]
    limit = Samagotchi::Tools::MemoryWrite::DESCRIPTION_LIMIT
    expect(params[:properties][:description][:description]).to include("at most #{limit} characters")
    guide = File.read(File.expand_path("../lib/samagotchi/bundles/system/memory_guide.md", __dir__))
    expect(guide).to include("at most #{limit} characters")
  end

  it "closes every tool's parameters with additionalProperties: false" do
    expect(schemas.map { |schema| schema[:parameters][:additionalProperties] }.uniq).to eq([false])
  end

  it "leaves the shared schemas and the Qwen declarations without them" do
    schemas
    expect(JSON.generate(described_class::TOOL_SCHEMAS)).not_to include("enum", "additionalProperties")
    expect(described_class.qwen_declarations).not_to include("enum", "additionalProperties")
  end
end

# A plugin tool's schema on the native paths: flat, in the built-ins' shape.
RSpec.describe Samagotchi::ToolDeclarations, ".flat_schema" do
  let(:schema) do
    { name: "save_note", description: "Save a note.",
      parameters: { type: "object",
                    properties: { path: { type: "string", description: "Where" },
                                  format: { type: "string", enum: %w[plain markdown], description: "How" },
                                  meta: { type: "object", description: "Extra",
                                          properties: { tags: { type: "array", items: { type: "string" } },
                                                        level: { type: "string", enum: %w[lo hi] } },
                                          additionalProperties: false },
                                  ids: { type: "array", items: { type: "integer" } },
                                  maybe: { type: %w[null integer] } },
                    required: ["path"], additionalProperties: false } }
  end

  it "keeps a type and a description per parameter, the rest in words" do
    expect(described_class.flat_schema(schema)).to eq(
      name: "save_note", description: "Save a note.",
      parameters: { type: "object", required: ["path"], properties: {
        path: { type: "string", description: "Where" },
        format: { type: "string", description: 'How. One of: "plain", "markdown".' },
        meta: { type: "object", description: 'Extra. A JSON object with tags (array), level (string: "lo"|"hi").' },
        ids: { type: "array", description: "A list of integer values." },
        maybe: { type: "integer", description: "" }
      } }
    )
  end

  it "declares no enum, additionalProperties or nesting in either native format" do
    flat = [described_class.flat_schema(schema)]
    expect(described_class.qwen_declarations(flat)).not_to include('"enum"', "additionalProperties", '"items"', '"properties": {\n          "tags"')
    expect(described_class.gemma_declarations(flat)).to include("meta:{description:<|\"|>Extra.").and include("type:<|\"|>OBJECT<|\"|>}")
  end

  it "leaves the built-ins as they are, and the chat path gets a plugin's schema whole" do
    registry = Samagotchi::Tools::Builtins.registry
    registry.register("save_note", schema: schema, handler: ->(*) { "" }, source: "sample-plugin")
    native = described_class.native_schemas(Samagotchi::Tools::ToolSurface.for(registry))
    expect(native.first(described_class::TOOL_SCHEMAS.size)).to eq(described_class::TOOL_SCHEMAS)
    expect(native.last).to eq(described_class.flat_schema(schema))
    expect(described_class.chat_schemas(Samagotchi::Tools::ToolSurface.for(registry).schemas).last).to eq(schema)
  end
end
