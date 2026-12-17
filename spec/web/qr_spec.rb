# frozen_string_literal: true

require "spec_helper"
require "samagotchi/web/qr"

RSpec.describe Samagotchi::Web::QR do
  let(:link) { "http://192.168.1.55:4567/?token=#{"t" * 43}" }

  it "puts the code in a quiet zone of 2 white modules" do
    rows = described_class.matrix(link)
    size = RQRCodeCore::QRCode.new(link, level: :l).module_count

    expect(rows.size).to eq(size + 4)
    expect(rows.map(&:size).uniq).to eq([size + 4])
    [0, 1, -1, -2].each { |r| expect(rows[r]).to all(be false) }
    expect(rows.map { |r| r[0] || r[1] || r[-1] || r[-2] }).to all(be false)
    expect(rows[2][2]).to be true # the finder pattern's corner
  end

  it "draws two rows per line in half blocks, black on white" do
    plain = described_class.lines(link, color: false)
    rows = described_class.matrix(link)

    expect(plain.size).to eq((rows.size + 1) / 2)
    expect(plain.map { |l| l.size }.uniq).to eq([rows.first.size])
    expect(plain.join).to match(/\A[ ▀▄█]+\z/)
    expect(plain.first).to eq(" " * rows.first.size)
    expect(plain[1][2]).to eq("█") # rows 2 and 3: the finder's top edge
  end

  it "draws coloured cells whose background and lower half reproduce the modules" do
    rows = described_class.matrix(link)
    rows << Array.new(rows.first.size, false) if rows.size.odd?
    lines = described_class.lines(link)
    pairs = []
    decoded = lines.flat_map do |line|
      expect(line).to end_with("\e[0m")
      expect(line).not_to match(/[█▀]/)
      fg = bg = nil
      top = []
      bottom = []
      line.scan(/\e\[([\d;]+)m|(.)/).each do |codes, char|
        if codes
          codes.split(";").map(&:to_i).each do |code|
            case code
            when 30, 97
              expect(code).not_to eq(fg)
              fg = code
            when 40, 107
              expect(code).not_to eq(bg)
              bg = code
            when 0 then fg = bg = nil
            else raise "Unexpected colour code: #{code}"
            end
          end
        else
          expect(bg).to eq(40).or eq(107)
          expect(char).to eq(" ").or eq("▄")
          expect(fg).to eq(30).or eq(97) if char == "▄"
          pair = [bg == 40, char == " " ? bg == 40 : fg == 30]
          expect(char).to eq(pair.first == pair.last ? " " : "▄")
          pairs << pair
          top << pair.first
          bottom << pair.last
        end
      end
      expect(top.size).to eq(rows.first.size)
      [top, bottom]
    end

    expect(decoded).to eq(rows)
    expect(pairs.uniq).to contain_exactly([false, false], [false, true], [true, false], [true, true])
  end

  it "is a version-4 code (33 modules, 19 lines) for a LAN link" do
    expect(described_class.lines(link, color: false).size).to eq(19)
  end

  it "draws an SVG of the same modules, dark on white, one unit square each" do
    svg = described_class.svg(link)
    rows = described_class.matrix(link)

    expect(svg).to start_with(%(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 #{rows.size} #{rows.size}"))
    expect(svg).to include(%(<rect width="#{rows.size}" height="#{rows.size}" fill="#fff"/>), %(fill="#000"))
    expect(svg.scan(/M\d+ \d+h1v1h-1z/).size).to eq(rows.flatten.count(true))
    expect(svg).to include("M2 2h1v1h-1z")
  end
end
