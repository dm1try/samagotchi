# frozen_string_literal: true

require "samagotchi/terminal_ui"

# A one-shot run (chi -p X --non-interactive) whose turn was canceled: its
# line, by what the canceller said. The whole run is in chi_prompt_spec.
RSpec.describe Samagotchi::TerminalUI, "a one-shot turn that was stopped" do
  before { allow_any_instance_of(Samagotchi::Client).to receive(:server_props).and_return(nil) }

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "alpha:gemma-small") { example.run } }

  let(:registry) { Samagotchi::HostRegistry.new(hosts_config: { "alpha" => { host: "alpha.test", port: 1111 } }) }
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "alpha:gemma-small", working_directory: Dir.pwd) }

  # The run's end and its line, once the turn's controller was canceled so.
  def line_for(*cancel)
    ui = described_class.new(host_registry: registry, prompt: "hi")
    allow(ui.engine).to receive(:run_turn) do |*, cancel_controller:, **|
      cancel_controller.cancel!(*cancel)
      Samagotchi::LLM::ModelResult.new(text: "half", canceled: true, cancellation_reason: cancel.first)
    end
    ended = nil
    lines = nil
    expect { lines = capture_stderr { ended = ui.send(:run_one_shot_turn, session) } }.not_to output.to_stdout
    expect(ended).to eq(:turn_stopped)
    lines
  end

  def capture_stderr
    before = $stderr
    $stderr = StringIO.new
    yield
    $stderr.string
  ensure
    $stderr = before
  end

  it "names who and why as far as they are known" do
    on = "; continue it with: chi --resume #{session.id}\n"

    expect(line_for(:hook, Samagotchi::Cut.hook(by: "loop-guard", reason: "it went\n round"))).to eq("chi: the turn was stopped by loop-guard: it went round#{on}")
    expect(line_for(:hook, Samagotchi::Cut.hook(by: "loop-guard"))).to eq("chi: the turn was stopped by loop-guard#{on}")
    expect(line_for(:hook, Samagotchi::Cut.hook(reason: "over the cap"))).to eq("chi: the turn was stopped: over the cap#{on}")
    expect(line_for(:manual)).to eq("chi: the turn was stopped#{on}")
  end
end
