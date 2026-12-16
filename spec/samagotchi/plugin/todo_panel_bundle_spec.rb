# frozen_string_literal: true

require "spec_helper"
require "digest"
require "yaml"
require "samagotchi/testing/rspec"

# spec/fixtures/todo_panel_bundle: the walkthrough's panel with a form
# (docs/bundle-authoring-ui.md, "A panel with a form"), shown whole there and
# run here on the test kit as a bundle's own spec would: a private command
# with params: answering with a reply, and a view: panel naming it.
RSpec.describe "The todo-panel bundle", :bundle do
  let(:root) { File.expand_path("../../..", __dir__) }
  let(:dir) { File.join(root, "spec/fixtures/todo_panel_bundle") }
  let(:bundle) { load_bundle(dir) }

  it "answers its view with no values: an empty list and the Add form" do
    reply = bundle.command("/todo")

    expect(reply).to be_a(Samagotchi::Plugin::Reply)
    expect(reply.rows).to eq([])
    add = reply.actions.first
    expect(add).to include(label: "Add", command: "/todo", open: true, primary: true, private: true)
    expect(add[:ask].map { |field| field.slice(:name, :placeholder, :max) })
      .to eq([{ name: "text", placeholder: "Something to do", max: 120 }])
  end

  it "adds what the form sends by name, and what a terminal types as words" do
    bundle.command("/todo", values: { "text" => "milk" })
    reply = bundle.command("/todo buy bread")

    expect(reply.rows.map { |row| row[:title] }).to eq(["milk", "buy bread"])
    expect(reply.body).to eq("2 to do")
  end

  it "is a private command, as a view's must be, and its panel is the owner's" do
    expect(bundle.commands.lookup("/todo").private_command).to be(true)
    expect(bundle.panels(seen_by: :owner).map { |panel| [panel.name, panel.view] }).to eq([%w[todo /todo]])
    expect(bundle.panels(seen_by: :participant)).to eq([])
  end

  it "is the code and the panel docs/bundle-authoring-ui.md shows, and its manifest sha256 is current" do
    doc = File.read(File.join(root, "docs/bundle-authoring-ui.md"))
    section = doc[/^## A panel with a form\n(.*)\z/m, 1]
    expect(section[/^```ruby\n(.*?)^```$/m, 1]).to eq(File.read(File.join(dir, "plugin.rb")))

    manifest = YAML.safe_load_file(File.join(dir, "manifest.yml"))
    expect(YAML.safe_load(section[/^```yaml\n(.*?)^```$/m, 1])["panels"]).to eq(manifest["panels"])
    expect(manifest.dig("plugin", "sha256")).to eq("sha256:#{Digest::SHA256.file(File.join(dir, "plugin.rb")).hexdigest}")
  end
end
