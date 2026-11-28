# frozen_string_literal: true

require "spec_helper"
require "samagotchi/pages"

RSpec.describe Samagotchi::Pages do
  it "keeps the page view's name check in sync with the server" do
    source = File.read(File.expand_path("../lib/samagotchi/web/public/page_view.js", __dir__))
    client_name = source.match(%r{const PAGE_NAME = /(.*?)/;}).captures.fetch(0)
    server_name = described_class::NAME.source.gsub("\\A", "^").gsub("\\z", "$")

    expect(client_name).to eq(server_name)
  end
end
