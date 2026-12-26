# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require "samagotchi/memory_index/changes"
require "samagotchi/memory_paths"
require "samagotchi/model_profile"
require "samagotchi/system_prompt"
require "samagotchi/tools/registry"
require "samagotchi/working_set_part"

# A new worker's prompt with the memory lists the last one sent.
RSpec.describe Samagotchi::SystemPrompt, "#keep_index" do
  let(:tmp) { File.realpath(Dir.mktmpdir("keep-index")) }
  let(:changes) { changes_to(old_list, new_list) }
  let(:old_list) { "# Memory index\n\n- **one** · project · 2026-12-01 · 10 — first\n" }
  let(:new_list) { "#{old_list}- **two** · project · 2026-12-02 · 20 — second\n" }

  around do |example|
    with_config_home(File.join(tmp, "config")) { Dir.chdir(tmp) { example.run } }
  ensure
    FileUtils.rm_rf(tmp)
  end

  before { write_index(old_list) }

  def builder(**)
    described_class.new(profile: -> { Samagotchi::ModelProfile.qwen36 }, tools: -> { Samagotchi::Tools::Registry.new },
                        session: -> {}, thinking: -> {},
                        model: -> { described_class::ModelIdentity.new(ref: "box:m", host: "box", key: "m") }, **)
  end

  def write_index(text, scope: "project")
    dir = Samagotchi::MemoryPaths.scope_dir(scope)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "index.md"), text)
  end

  def changes_to(old, now)
    Samagotchi::MemoryIndex::Changes.between(old: { "project" => old, "system" => "" }, now: { "project" => now, "system" => "" })
  end

  it "builds the first prompt again byte for byte from the lists cut out of it" do
    [true, false].each do |chat|
      write_index(old_list)
      sent = builder.built_for(chat: chat)
      write_index(new_list)
      again = builder
      fresh = again.built_for(chat: chat)
      expect(Samagotchi::PromptPart.changes(sent.prompt_parts, fresh.prompt_parts)).to eq(%w[indexes@project])

      head = [{ role: "system", content: sent.prompt }]
      texts = sent.prompt_parts.select { |part| part.kind == "indexes" }.to_h do |part|
        [part.ref, Samagotchi::WorkingSetPart.sent_text(part, sent.prompt_parts, head)]
      end
      again.keep_index(texts, changes)
      kept = again.built_for(chat: chat)
      expect(kept.prompt).to eq(sent.prompt)
      expect(kept.prompt_parts).to eq(sent.prompt_parts)
      expect(kept.memory_index).to eq(sent.memory_index)
      expect(kept.index_changes).to equal(changes)
      expect(fresh.index_changes).to be_nil
    end
  end

  it "keeps the lists for every build until a reset, which reads the files again" do
    prompt = builder(muted_memory_names: %w[one])
    prompt.keep_index({ "project" => old_list, "system" => "kept system list" }, changes)
    [false, true].each do |chat|
      # As sent: a mute isn't applied a second time.
      expect(prompt.build(chat: chat)).to include(old_list, "System memories:\nkept system list")
    end

    write_index(new_list)
    prompt.reset!
    built = prompt.built_for
    expect(built.prompt).to include("**two**")
    expect(built.index_changes).to be_nil
  end
end
