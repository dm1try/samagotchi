# frozen_string_literal: true

# A stub on a kernel member ChatLoop doesn't ask goes silent:
# verify_partial_doubles raises only for a method the kernel doesn't have,
# and KernelLoop has llm_context_view and turn_settings for its own loop (the
# rest of what both loops use is on its ToolHost, where a stub works for
# both). So a spec that builds a ChatLoop stubs none of them on a kernel. (A
# module: constants in a describe block would be top-level ones.)
module ChatLoopStubGate
  ROOT = File.expand_path("../..", __dir__)

  MEMBERS = %w[llm_context_view turn_settings].freeze

  STUB = /(?:allow|expect)\((\w*kernel\w*)\)\.to\s+receive\(:(#{MEMBERS.map { |m| Regexp.escape(m) }.join("|")})\)/
  STUBS = /(?:allow|expect)\((\w*kernel\w*)\)\.to\s+receive_messages\(([^)]*)\)/
end

RSpec.describe "ChatLoop specs' kernel stubs" do
  def chat_loop_specs
    Dir.glob(["spec/**/*_spec.rb", "lib/samagotchi/bundles/*/spec/**/*_spec.rb"], base: ChatLoopStubGate::ROOT)
       .reject { |path| path == "spec/llm/chat_loop_kernel_stub_gate_spec.rb" }
       .select { |path| File.read(File.join(ChatLoopStubGate::ROOT, path)).include?("ChatLoop") }
  end

  def stubs
    chat_loop_specs.flat_map do |path|
      File.readlines(File.join(ChatLoopStubGate::ROOT, path)).each_with_index.flat_map do |line, index|
        members = line.scan(ChatLoopStubGate::STUB).map(&:last)
        line.scan(ChatLoopStubGate::STUBS).each do |(_, keys)|
          members.concat(keys.scan(/(\w+!?):/).flatten & ChatLoopStubGate::MEMBERS)
        end
        members.map { |member| [member, "#{path}:#{index + 1}"] }
      end
    end
  end

  it "stubs none of the native loop's own members on a ChatLoop spec's kernel" do
    expect(stubs).to eq([])
  end
end
