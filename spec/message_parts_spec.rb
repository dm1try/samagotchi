# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "samagotchi/message_parts"
require "samagotchi/tools/builtins"

RSpec.describe Samagotchi::MessageParts do
  def qwen_call(name, params)
    body = params.map { |k, v| "<parameter=#{k}>\n#{v}\n</parameter>\n" }.join
    "<tool_call>\n<function=#{name}>\n#{body}</function>\n</tool_call>"
  end

  describe ".for_message on the native loop's markup (a profile, llama.cpp)" do
    it "reads the thinking, each call's params and its piece of the joined output" do
      content = "<think>\nLook first.\n</think>\n\nLet me check.\n#{qwen_call("execute", command: "ls -la")}\n" \
                "#{qwen_call("read", path: "README.md", start_line: 1, end_line: 3)}"
      response = { role: "tool_response", content: "[execute]\na\nb\n\n---\n\n[read]\n1: # Title" }

      expect(described_class.for_message({ role: "model", content: content }, [response])).to eq(
        thinking: "Look first.",
        tools: [
          { tool: "execute", params: 'command="ls -la"', title: "ls -la", view: { command: "ls -la", steps: [{ text: "ls -la" }] }, output: "[execute]\na\nb" },
          { tool: "read", params: 'path="README.md" lines=1-3', title: "README.md", output: "[read]\n1: # Title" }
        ]
      )
    end

    it "keeps an output that holds the joiner itself whole (the split is at the next [tool] tag)" do
      content = "#{qwen_call("read", path: "a.md")}#{qwen_call("execute", command: "true")}"
      response = { content: "[read]\nabove\n\n---\n\nbelow\n\n---\n\n[execute]\n" }

      tools = described_class.for_message({ content: content }, [response])[:tools]
      expect(tools.map { |t| t[:output] }).to eq(["[read]\nabove\n\n---\n\nbelow", "[execute]\n"])
    end

    it "takes thinking the chat template opened (no <think> in the saved text)" do
      expect(described_class.for_message({ content: "planning\n</think>\n\nThe answer." }, [])).to eq(thinking: "planning")
    end

    it "reads Gemma's thought channel and tool-call markup" do
      content = '<|channel>thought pondering<channel|>Sure.<|tool_call>call:execute{command:<|"|>pwd<|"|>}<tool_call|>'
      parts = described_class.for_message({ "role" => "model", "content" => content }, [{ "content" => "[execute]\n/tmp" }])

      expect(parts).to eq(thinking: "pondering", tools: [{ tool: "execute", params: 'command="pwd"', title: "pwd", view: { command: "pwd", steps: [{ text: "pwd" }] }, output: "[execute]\n/tmp" }])
    end

    it "gives no parts for a plain answer" do
      expect(described_class.for_message({ content: "Just text." }, [])).to be_nil
    end

    it "gives no parts for a message .something? says has nothing (no call, content or thinking)" do
      [{ content: "" }, { content: "  \n", thinking: " " }, { "content" => "", "tool_calls" => [] }].each do |message|
        expect(described_class.something?(message)).to be(false)
        expect(described_class.for_message(message, [])).to be_nil
      end
      [{ content: "", thinking: "hm" }, { "content" => "", "tool_calls" => [{ "id" => "c1", "name" => "read", "arguments" => "{}" }] },
       { content: qwen_call("execute", command: "ls") }].each do |message|
        expect(described_class.something?(message)).to be(true)
        expect(described_class.for_message(message, [])).not_to be_nil
      end
    end

    it "caps a long output" do
      part = described_class.for_message({ content: qwen_call("read", path: "big") }, [{ content: "x" * 5000 }])[:tools].first

      expect(part[:output].length).to eq(described_class::OUTPUT_MAX)
      expect(part[:output_truncated]).to be(true)
    end

    it "keeps a long execute output's tail too: its verdict and exit line" do
      output = "[execute]\nstdout:\n#{(1..400).map { |i| "line #{i}" }.join("\n")}\n12 examples, 0 failures\nexit: 0"
      part = described_class.for_message({ content: qwen_call("execute", command: "rspec") }, [{ content: output }])[:tools].first

      expect(part[:output]).to start_with("[execute]\nstdout:\nline 1\n")
      expect(part[:output]).to end_with("12 examples, 0 failures\nexit: 0")
      expect(part[:output]).to match(/^\[cut: \d+ of #{output.length} chars not shown\]$/)
      expect(part[:output].length).to be <= described_class::OUTPUT_MAX
      expect(part[:output_truncated]).to be(true)
    end

    it "leaves the output out when there is no tool_response (a canceled turn)" do
      expect(described_class.for_message({ content: qwen_call("execute", command: "sleep 9") }, [])).to eq(
        tools: [{ tool: "execute", params: 'command="sleep 9"', title: "sleep 9", view: { command: "sleep 9", steps: [{ text: "sleep 9" }] } }]
      )
    end

    it "gives an execute its view, the full command uncut, both storage shapes" do
      command = "cd /p/app && #{"rg -n foo lib | " * 8}head -5"
      native = described_class.for_message({ content: qwen_call("execute", command: command, cwd: "lib") }, [])
      chat = described_class.for_message({ content: "", tool_calls: [{ id: "c1", name: "task_create",
                                                                       arguments: { "command" => command } }] }, [])

      expect(native[:tools].first[:params].length).to be < command.length
      expect(native[:tools].first[:view]).to include(command: command, cwd: "lib", cd: "/p/app")
      expect(native[:tools].first[:view][:steps].last).to eq(text: "rg -n foo lib", op: "|", limit: "head 5")
      expect(chat[:tools].first[:view]).to eq(native[:tools].first[:view].except(:cwd))
    end

    it "keeps the name the model called an aliased tool by (bash run as execute), both storage shapes" do
      native = described_class.for_message({ content: qwen_call("bash", command: "ls") }, [])
      chat = described_class.for_message({ content: "", tool_calls: [{ id: "c1", name: "bash",
                                                                       arguments: { "command" => "ls" } }] }, [])

      [native, chat].each { |parts| expect(parts[:tools].first).to include(tool: "execute", called_as: "bash") }
      plain = described_class.for_message({ content: qwen_call("execute", command: "ls") }, [])
      expect(plain[:tools].first).not_to have_key(:called_as)
    end

    it "titles a reloaded command by its description as the live row did, both storage shapes" do
      args = { command: "cd /p && ls | head -3 && pwd", description: "List the project" }
      native = described_class.for_message({ content: qwen_call("execute", **args) }, [])
      chat = described_class.for_message({ content: "", tool_calls: [{ id: "c1", name: "execute",
                                                                       arguments: args.transform_keys(&:to_s) }] }, [])

      [native, chat].each do |parts|
        expect(parts[:tools].first).to include(title: "List the project", params: 'command="cd /p && ls | head -3 && pwd"')
        expect(parts[:tools].first[:view]).to include(description: "List the project", cd: "/p")
      end
    end
  end

  describe ".for_message on the chat loop's tool_calls (api: openai)" do
    it "pairs each call with its tool_response by id (symbol keys from disk)" do
      message = { role: "model", content: "Checking.",
                  tool_calls: [{ id: "c1", name: "execute", arguments: { "command" => "true" } },
                               { id: "c2", name: "read", arguments: { "path" => "README.md" } }] }
      responses = [{ role: "tool_response", content: "[read]\nhello", tool_call_id: "c2" },
                   { role: "tool_response", content: "[execute]\n", tool_call_id: "c1" }]

      expect(described_class.for_message(message, responses)).to eq(
        tools: [{ tool: "execute", params: 'command="true"', title: "true", view: { command: "true", steps: [{ text: "true" }] }, output: "[execute]\n" },
                { tool: "read", params: 'path="README.md"', title: "README.md", output: "[read]\nhello" }]
      )
    end

    it "reloads a built-in run through call_tool as that built-in's row with via, a refused call_tool as call_tool" do
      message = { role: "model", content: "",
                  tool_calls: [{ id: "c1", name: "call_tool",
                                 arguments: { "tool" => "chi/delegate", "args" => { "task" => "look" } } },
                               { id: "c2", name: "call_tool", arguments: { "tool" => "read", "args" => { "path" => "x" } } }] }
      responses = [{ role: "tool_response", content: "[delegate]\nstarted", tool_call_id: "c1" },
                   { role: "tool_response", content: "[call_tool]\nError: no tool read. Search with find_tools.",
                     tool_call_id: "c2" }]

      tools = described_class.for_message(message, responses)[:tools]
      expect(tools[0]).to include(tool: "delegate", via: "call_tool", params: 'task="look"', output: "[delegate]\nstarted")
      expect(tools[1]).to include(tool: "call_tool")
      expect(tools[1]).not_to have_key(:via)
    end

    it "reloads a plugin tool run through call_tool (chi/web_search) as its own row with via, registry or not" do
      message = { role: "model", content: "",
                  tool_calls: [{ id: "c1", name: "call_tool",
                                 arguments: { "tool" => "chi/web_search", "args" => { "query" => "ruby" } } },
                               { id: "c2", name: "call_tool", arguments: { "tool" => "web_search", "args" => { "query" => "x" } } },
                               { id: "c3", name: "call_tool", arguments: { "tool" => "chi/web_search", "args" => {} } },
                               { id: "c4", name: "call_tool", arguments: { "tool" => "web_search", "args" => {} } }] }
      responses = [{ role: "tool_response", content: "[web_search]\nfound ruby", tool_call_id: "c1",
                     tool_labels: "searching the web" },
                   { role: "tool_response", content: "[web_search]\nfound x", tool_call_id: "c2" },
                   { role: "tool_response", content: "Error: web_search isn't loaded in this session (toolkit lean)",
                     tool_call_id: "c3" },
                   { role: "tool_response", content: "Error: web_search isn't loaded in this session (toolkit lean)",
                     tool_call_id: "c4" }]

      tools = described_class.for_message(message, responses)[:tools]
      expect(tools[0]).to include(tool: "web_search", via: "call_tool", params: 'query="ruby"', label: "searching the web",
                                  output: "[web_search]\nfound ruby")
      expect(tools[1]).to include(tool: "web_search", via: "call_tool")
      expect(tools[2]).to include(tool: "web_search", via: "call_tool")
      # A bare name with no lead could be any source's: it stays call_tool.
      expect(tools[3]).to include(tool: "call_tool")
      call = Samagotchi::Tools::BuiltinCalls.build("call_tool", { "tool" => "chi/web_search", "args" => '{"query":"ruby"}' })
      expect(Samagotchi::Tools::BuiltinCalls.unwrap_saved(call, "[web_search]\nfound ruby"))
        .to eq(name: "web_search", content: '{"query":"ruby"}', path: nil, scope: nil, args: { "query" => "ruby" },
               via: "call_tool")
    end

    it "reloads a direct call of an MCP tool (a host that loads tools) as the call_tool row it ran as" do
      message = { role: "model", content: "",
                  tool_calls: [{ id: "c1", name: "mcp_fs_read_file", arguments: { "path" => "a.txt" } },
                               { id: "c2", name: "mcp_fs_gone", arguments: { "path" => "b.txt" } }] }
      responses = [{ role: "tool_response", content: "[call_tool]\nhello", tool_call_id: "c1",
                     tool_params: "fs/read_file path=a.txt", tool_labels: "mcp" },
                   { role: "tool_response", content: "Error: no such tool. Available: read", tool_call_id: "c2" }]

      tools = described_class.for_message(message, responses)[:tools]
      expect(tools[0]).to include(tool: "call_tool", params: "fs/read_file path=a.txt", label: "mcp",
                                  output: "[call_tool]\nhello")
      expect(tools[1]).to include(tool: "mcp_fs_gone")
    end

    it "reloads a built-in call_tool refused by its name before the gate as that built-in's row, as live" do
      message = { role: "model", content: "",
                  tool_calls: [{ id: "c1", name: "call_tool",
                                 arguments: { "tool" => "chi/memory_write", "args" => { "name" => "x", "scope" => "project" } } },
                               { id: "c2", name: "call_tool", arguments: { "tool" => "chi/delegate", "args" => {} } }] }
      responses = [{ role: "tool_response", content: "Error: memory_write isn't loaded in this session (toolkit child)",
                     tool_call_id: "c1" },
                   { role: "tool_response", content: "Error: call_tool isn't loaded in this session (toolkit lean)",
                     tool_call_id: "c2" }]

      tools = described_class.for_message(message, responses)[:tools]
      expect(tools[0]).to include(tool: "memory_write", via: "call_tool")
      expect(tools[1]).to include(tool: "call_tool")
    end

    it "reads a Bridge snapshot's string keys" do
      message = { "role" => "model", "content" => "",
                  "tool_calls" => [{ "id" => "c1", "name" => "execute", "arguments" => { "command" => "echo hi" } }] }

      expect(described_class.for_message(message, [{ "content" => "[execute]\nhi", "tool_call_id" => "c1" }])).to eq(
        tools: [{ tool: "execute", params: 'command="echo hi"', title: "echo hi", view: { command: "echo hi", steps: [{ text: "echo hi" }] }, output: "[execute]\nhi" }]
      )
    end

    it "reads the reasoning the chat loop saved as thinking (trimmed), next to the calls" do
      message = { role: "model", content: "", thinking: "\nrun it first\n",
                  tool_calls: [{ id: "c1", name: "execute", arguments: { "command" => "true" } }] }

      expect(described_class.for_message(message, [{ content: "[execute]\n", tool_call_id: "c1" }])).to eq(
        thinking: "run it first", tools: [{ tool: "execute", params: 'command="true"', title: "true", view: { command: "true", steps: [{ text: "true" }] }, output: "[execute]\n" }]
      )
    end

    it "gives an answer's saved thinking as its only part (string keys too)" do
      expect(described_class.for_message({ "role" => "model", "content" => "Done.", "thinking" => "it passed" }, [])).to eq(
        thinking: "it passed"
      )
    end

    it "gives nothing for an older message without the key, or a blank one" do
      expect(described_class.for_message({ role: "model", content: "Done." }, [])).to be_nil
      expect(described_class.for_message({ role: "model", content: "Done.", thinking: " \n" }, [])).to be_nil
    end
  end

  describe "with no registry given" do
    # The default is ToolNames::BuiltinRegistry, the built-ins' names alone:
    # each row reads as with the built-ins' own registry, a built-in without
    # words of its own (the reminder tools) and a tool no registry knows too.
    it "draws every row as Tools::Builtins.default does" do
      calls = Samagotchi::ToolNames::NAMES.map { |name| { id: "c-#{name}", name: name, arguments: { "content" => "x", "when" => "5m" } } }
      calls << { id: "c-echo", name: "echo_args", arguments: { "text" => "BANANA42" } }
      chat = { content: "", tool_calls: calls }
      responses = calls.map { |call| { content: "[#{call[:name]}]\nok", tool_call_id: call[:id] } }
      qwen = { content: calls.map { |call| qwen_call(call[:name], content: "x", when: "5m") }.join("\n") }

      [[chat, responses], [qwen, [{ content: "ok" }]]].each do |message, after|
        light = described_class.for_message(message, after)
        expect(light).to eq(described_class.for_message(message, after, registry: Samagotchi::Tools::Builtins.default))
        expect(light[:tools].length).to eq(calls.length)
      end
    end
  end

  describe "a plugin tool" do
    let(:qwen) { qwen_call("echo_args", text: "BANANA42", times: 3) }
    let(:output) { [{ content: "[echo_args]\necho: text=BANANA42 times=3 (Integer)" }] }

    it "shows its arguments as key=\"value\" without a registry that knows it (the web's reload)" do
      gemma = '<|tool_call>call:echo_args{text:<|"|>BANANA42<|"|>,times:3}<tool_call|>'
      chat = { content: "", tool_calls: [{ id: "c1", name: "echo_args", arguments: { "text" => "BANANA42", "times" => 3 } }] }
      [described_class.for_message({ content: qwen }, output), described_class.for_message({ content: gemma }, output),
       described_class.for_message(chat, [{ content: "x", tool_call_id: "c1" }])].each do |parts|
        expect(parts[:tools].first).to include(tool: "echo_args", params: 'text="BANANA42" times="3"')
      end
    end

    it "shows its preview from a registry that has it" do
      registry = Samagotchi::Tools::Builtins.registry
      registry.register("echo_args", schema: { parameters: { properties: { times: { type: "integer" } } } },
                                     handler: ->(*) { "" }, source: "sample-plugin",
                                     preview: ->(call) { "#{call[:args]["text"]} ×#{call[:args]["times"]}" })
      expect(described_class.for_message({ content: qwen }, output, registry: registry)[:tools].first[:params]).to eq("BANANA42 ×3")
    end

    it "prefers the params line saved with the result (tool_params) over the registry" do
      saved = [{ content: output.first[:content], tool_params: ["BANANA42 ×3"] }]
      expect(described_class.for_message({ content: qwen }, saved)[:tools].first[:params]).to eq("BANANA42 ×3")
      chat = { content: "", tool_calls: [{ id: "c1", name: "echo_args", arguments: { "text" => "BANANA42" } }] }
      expect(described_class.for_message(chat, [{ "content" => "x", "tool_call_id" => "c1", "tool_params" => "saved" }])[:tools].first[:params])
        .to eq("saved")
    end

    it "keeps a built-in's own params next to a saved plugin line (nil in the list)" do
      content = qwen_call("execute", command: "ls") + qwen
      saved = [{ content: "[execute]\nok\n\n---\n\n#{output.first[:content]}", tool_params: [nil, "BANANA42 ×3"] }]
      expect(described_class.for_message({ content: content }, saved)[:tools].map { |t| t[:params] })
        .to eq(['command="ls"', "BANANA42 ×3"])
    end

    it "gives the part the label saved with the result (tool_labels), none for a built-in" do
      content = qwen_call("execute", command: "ls") + qwen
      saved = [{ content: "[execute]\nok\n\n---\n\n#{output.first[:content]}", tool_labels: [nil, "echo: args"] }]
      tools = described_class.for_message({ content: content }, saved)[:tools]
      expect(tools.map { |t| t[:label] }).to eq([nil, "echo: args"])
      expect(tools.first).not_to have_key(:label)
      chat = { content: "", tool_calls: [{ id: "c1", name: "echo_args", arguments: {} }] }
      expect(described_class.for_message(chat, [{ "content" => "x", "tool_call_id" => "c1", "tool_labels" => "echo: args" }])[:tools].first)
        .to include(tool: "echo_args", label: "echo: args")
    end

    it "gives the part the refs saved with the result (tool_refs), checked again: a file outside the cwd is dropped" do
      ticket = { "kind" => "issue", "target" => { "id" => "T-1" }, "label" => "T-1",
                 "actions" => [{ "id" => "open", "label" => "Open", "url" => "https://t.test/T-1" }] }
      file = { "kind" => "file", "target" => { "path" => "/proj/a.rb", "line" => 2 } }
      outside = { "kind" => "file", "target" => { "path" => "/etc/hosts" } }
      content = qwen_call("execute", command: "ls") + qwen
      saved = [{ content: "[execute]\nok\n\n---\n\n#{output.first[:content]}", tool_refs: [nil, [ticket, outside, file]] }]
      tools = described_class.for_message({ content: content }, saved, cwd: "/proj")[:tools]
      expect(tools.first).not_to have_key(:refs)
      expect(tools.last[:refs]).to eq([
        { kind: "issue", target: { id: "T-1" }, label: "T-1",
          actions: [{ id: "open", label: "Open", url: "https://t.test/T-1" }] },
        { kind: "file", target: { path: "/proj/a.rb", line: 2 }, actions: [] }
      ])
      chat = { content: "", tool_calls: [{ id: "c1", name: "echo_args", arguments: {} }] }
      expect(described_class.for_message(chat, [{ "content" => "x", "tool_call_id" => "c1", "tool_refs" => [ticket] }],
                                         cwd: "/proj")[:tools].first[:refs].map { |ref| ref[:target] }).to eq([{ id: "T-1" }])
      expect(described_class.for_message(chat, [{ "content" => "x", "tool_call_id" => "c1", "tool_refs" => "junk" }])[:tools].first)
        .not_to have_key(:refs)
    end

    it "ignores a saved list whose length doesn't match the calls" do
      saved = [{ content: output.first[:content], tool_params: %w[a b] }]
      expect(described_class.for_message({ content: qwen }, saved)[:tools].first[:params]).to eq('text="BANANA42" times="3"')
    end
  end

  describe "a message it can't read" do
    it "gives no tools for an unclosed call block" do
      expect(described_class.for_message({ content: "<tool_call>\n<function=execute>\n<parameter=command>\nls" }, [])).to be_nil
    end

    it "gives nil, not an error, when parsing raises" do
      allow_any_instance_of(Samagotchi::ToolCallParser::Qwen).to receive(:parse).and_raise(ArgumentError, "boom")

      expect(described_class.for_message({ content: qwen_call("execute", command: "ls") }, [])).to be_nil
    end
  end

  describe "a call's images (the tool row's thumbs after a reload)" do
    let(:shot) { { "file" => "images/aaaaaaaaaaaaaaaa.png", "name" => "shot.png", "width" => 3, "height" => 2, "mime" => "image/png", "bytes" => 9, "source" => "tool" } }
    let(:gif) { shot.merge("file" => "images/bbbbbbbbbbbbbbbb.gif", "name" => "a.gif") }
    let(:shown) { { file: "images/aaaaaaaaaaaaaaaa.png", name: "shot.png", width: 3, height: 2 } }

    it "native: splits the joined list by image_counts, each call its own" do
      content = "#{qwen_call("read", path: "a.png")}#{qwen_call("execute", command: "true")}#{qwen_call("shots", {})}"
      response = { "content" => "[read]\nImage\n\n---\n\n[execute]\n\n\n---\n\n[shots]\ntwo",
                   "images" => [shot, gif, shot], "image_counts" => [1, 0, 2] }

      tools = described_class.for_message({ content: content }, [response])[:tools]
      expect(tools.map { |t| t[:images]&.map { |i| i[:name] } }).to eq([["shot.png"], nil, ["a.gif", "shot.png"]])
      expect(tools.first[:images]).to eq([shown])
    end

    it "native, an older session without image_counts: a lone call gets them, several get none" do
      one = described_class.for_message({ content: qwen_call("read", path: "a.png") }, [{ content: "[read]\nx", images: [shot] }])
      expect(one[:tools].first[:images]).to eq([shown])
      two = described_class.for_message({ content: "#{qwen_call("read", path: "a")}#{qwen_call("read", path: "b")}" },
                                        [{ content: "[read]\nx\n\n---\n\n[read]\ny", images: [shot] }])
      expect(two[:tools].map { |t| t[:images] }).to eq([nil, nil])
    end

    it "chat: each call's images from its own tool_response" do
      message = { role: "model", content: "", tool_calls: [{ id: "c1", name: "execute", arguments: {} },
                                                           { id: "c2", name: "shots", arguments: {} }] }
      responses = [{ content: "[execute]\n", tool_call_id: "c1" }, { content: "[shots]\ntwo", tool_call_id: "c2", images: [shot] }]
      tools = described_class.for_message(message, responses)[:tools]
      expect(tools.map { |t| t[:images] }).to eq([nil, [shown]])
    end
  end

  describe "titles" do
    it "gives each call its title, a path relative to the given cwd" do
      content = "#{qwen_call("execute", command: "cd /p/app && rspec")}#{qwen_call("edit", path: "/p/app/lib/a.rb", old_string: "a", new_string: "b")}"
      tools = described_class.for_message({ content: content }, [], cwd: "/p/app")[:tools]
      expect(tools.map { |t| t[:title] }).to eq(["rspec", "lib/a.rb"])
      expect(tools.first[:params]).to eq('command="cd /p/app && rspec"')
    end

    it "names a task_wait's task by its command from the session's task record" do
      Dir.mktmpdir do |cwd|
        dir = File.join(cwd, "tmp", "tasks", "t1")
        FileUtils.mkdir_p(dir)
        File.write(File.join(dir, "task.json"), JSON.generate("id" => "t1", "command" => "bundle exec rspec"))
        content = "#{qwen_call("task_wait", id: "t1", timeout: 300)}#{qwen_call("task_wait", id: "t2")}"
        tools = described_class.for_message({ content: content }, [], cwd: cwd)[:tools]
        expect(tools.map { |t| t[:title] }).to eq(["bundle exec rspec · up to 300s", nil])
        expect(tools.first[:params]).to eq('id="t1" timeout="300"')
      end
    end

    it "leaves the title out where there is none (a plugin tool)" do
      tools = described_class.for_message({ content: qwen_call("echo_args", text: "x") }, [], cwd: "/p")[:tools]
      expect(tools.first).not_to have_key(:title)
    end
  end

  describe "LLM context edits (the ✂ marks)" do
    def edit(kind, note, applied: true, staged_at: "s1", keep: nil)
      { "kind" => kind, "note" => note, "by" => kind == "stale" ? "chi" : "model", "staged_at" => staged_at,
        "applied_at" => applied ? "a1" : nil, "keep" => keep }.compact
    end

    let(:big) { "[read]\n#{"x" * 4000}" }
    let(:messages) do
      [{ role: "user", content: "go" },
       { role: "model", content: "", tool_calls: [{ id: "c1", name: "read", arguments: { "path" => "a.rb" } }] },
       { role: "tool_response", content: big, tool_call_id: "c1", tool_ids: ["t1"],
         edits: { t1: edit("stale", "a.rb: superseded by a later read") } },
       { role: "model", content: "", tool_calls: [{ id: "c2", name: "execute", arguments: { "command" => "ls" } },
                                                  { id: "c3", name: "read", arguments: { "path" => "b.rb" } }] },
       { role: "tool_response", content: "[execute]\nout", tool_call_id: "c2", tool_ids: ["t2"],
         edits: { "t2" => edit("forget", "ls shows 3 files") } },
       { role: "tool_response", content: "[read]\nb", tool_call_id: "c3", tool_ids: ["t3"],
         edits: { "t3" => edit("forget", "ls shows 3 files", keep: [[12, 40]]) } },
       { role: "model", content: "", tool_calls: [{ id: "c4", name: "execute", arguments: { "command" => "pwd" } }] },
       { role: "tool_response", content: "[execute]\n/p", tool_call_id: "c4", tool_ids: ["t4"],
         edits: { "t4" => edit("forget", "where we are", applied: false, staged_at: "s2") } }]
    end

    it "marks each edited output by id: a stale stub's reason, a forget call's note on its first output, staged ones" do
      expect(described_class.edit_marks(messages)).to eq(
        "t1" => { kind: "stale", note: "superseded by a later read" },
        "t2" => { kind: "forget", note: "ls shows 3 files" },
        "t3" => { kind: "forget", with: "t2", kept: "12-40" },
        "t4" => { kind: "forget", staged: true, note: "where we are" }
      )
    end

    it "gives a part its output's id and its mark; an applied stale stub says what it frees (its whole output)" do
      marks = described_class.edit_marks(messages)
      first = described_class.for_message(messages[1], [messages[2]], marks: marks)[:tools].first
      second = described_class.for_message(messages[3], messages[4..5], marks: marks)[:tools]

      expect(first).to include(tool_id: "t1", edit: { kind: "stale", note: "superseded by a later read", tokens: 1002 },
                               output_truncated: true)
      expect(second.map { |part| [part[:tool_id], part[:edit]] })
        .to eq([["t2", { kind: "forget", note: "ls shows 3 files" }], ["t3", { kind: "forget", with: "t2", kept: "12-40" }]])
    end

    it "marks a user's drop by its author, with what it frees" do
      drop = { "kind" => "drop", "note" => "", "by" => "user", "staged_at" => "s3", "applied_at" => "a3" }
      dropped = messages.dup
      dropped[2] = messages[2].merge(edits: { "t1" => drop })
      marks = described_class.edit_marks(dropped)

      expect(marks["t1"]).to eq(kind: "drop", by: "user")
      expect(described_class.for_message(dropped[1], [dropped[2]], marks: marks)[:tools].first[:edit])
        .to eq(kind: "drop", by: "user", tokens: 1002)
    end

    it "marks an output chi cut, with what it frees" do
      cut = { "kind" => "cut", "note" => "", "by" => "chi", "staged_at" => "s3", "applied_at" => "s3", "text" => "(removed)" }
      shortened = messages.dup
      shortened[2] = messages[2].merge(edits: { "t1" => cut })
      marks = described_class.edit_marks(shortened)

      expect(marks["t1"]).to eq(kind: "cut", by: "chi")
      expect(described_class.for_message(shortened[1], [shortened[2]], marks: marks)[:tools].first[:edit])
        .to eq(kind: "cut", by: "chi", tokens: 1002)
    end

    [nil, "", "dup"].each do |id|
      it "pairs results by position when their tool_call_id is #{id.inspect} (omitted, empty or repeated)" do
        message = { role: "model", content: "", tool_calls: [{ id: id, name: "read", arguments: { "path" => "a.txt" } },
                                                             { id: id, name: "read", arguments: { "path" => "b.txt" } }] }
        responses = [{ role: "tool_response", content: "[read]\na", tool_call_id: id, tool_ids: ["t1"] },
                     { role: "tool_response", content: "[read]\nb", tool_call_id: id, tool_ids: ["t2"],
                       edits: { "t2" => edit("stale", "b.txt: superseded by a later read") } }]

        tools = described_class.for_message(message, responses, marks: described_class.edit_marks(responses))[:tools]

        expect(tools.map { |part| [part[:title], part[:output], part[:tool_id], part.key?(:edit)] })
          .to eq([["a.txt", "[read]\na", "t1", false], ["b.txt", "[read]\nb", "t2", true]])
      end
    end

    it "reads a native entry's ids by call, and string-keyed messages (a Bridge snapshot) the same" do
      content = "#{qwen_call("read", path: "a.rb")}#{qwen_call("execute", command: "ls")}"
      response = { "role" => "tool_response", "content" => "[read]\n#{"y" * 200}\n\n---\n\n[execute]\nz",
                   "tool_ids" => %w[t5 t6], "edits" => { "t6" => edit("forget", "nothing there") } }
      parts = described_class.for_message({ "role" => "model", "content" => content }, [response],
                                          marks: described_class.edit_marks([JSON.parse(JSON.generate(response))]))

      expect(parts[:tools].map { |part| [part[:tool_id], part[:edit]] })
        .to eq([["t5", nil], ["t6", { kind: "forget", note: "nothing there" }]])
    end
  end
end
