# frozen_string_literal: true

require_relative "../../script/affected_specs/changed_defs"

# The methods a change touches, by line, with Prism.
RSpec.describe AffectedSpecs::ChangedDefs do
  let(:source) do
    <<~RUBY
      class Outer
        def self.build(x)
          x
        end

        def wrap
          def inner
            1
          end
          2
        end

        def size = 3
      end
    RUBY
  end

  it "is available on this Ruby's Prism" do
    expect(described_class.available?).to be(true)
  end

  it "names the innermost def around each line, in source order, once" do
    expect(described_class.names(source, [13, 8, 10, 7, 3])).to eq(%w[build wrap inner size])
  end

  it "names `def self.x` by its name and an endless def by its line" do
    expect(described_class.names(source, [2])).to eq(%w[build])
    expect(described_class.names(source, [13])).to eq(%w[size])
  end

  it "names nothing for lines outside any def, or no lines" do
    expect(described_class.names(source, [1, 5, 14])).to eq([])
    expect(described_class.names(source, [])).to eq([])
  end

  it "still names the defs of a source with a syntax error" do
    expect(described_class.names("def ok\n  1\nend\n\ndef broken(\n  2\n", [2])).to eq(%w[ok])
  end

  describe ".split" do
    it "gives the innermost defs with their class, and whether a line is outside every def" do
      split = described_class.split(source, [8, 13])
      expect([split.names, split.outside, split.labels]).to eq([%w[inner size], false, { "inner" => "Outer#inner", "size" => "Outer#size" }])
      expect(described_class.split(source, [3, 14]).then { |s| [s.names, s.outside] }).to eq([%w[build], true])
      expect(described_class.split(source, []).outside).to be(false)
    end

    it "puts every line outside a def without Prism" do
      allow(described_class).to receive(:available?).and_return(false)

      expect(described_class.split(source, [3]).then { |s| [s.names, s.outside] }).to eq([[], true])
    end
  end

  describe ".code_lines" do
    # Line numbers:  1 comment, 2 class, 3 doc comment, 4 blank, 5 heredoc start, 6 text, 7 interpolation,
    # 8 blank in the heredoc, 9 a heredoc line starting with #, 10 heredoc end, 11 def with a trailing comment,
    # 12 end, 13-15 =begin block, 16 end.
    let(:text) do
      <<~'RUBY'
        # a comment
        class Foo
          # doc comment

          TEXT = <<~T
            first
            #{hint}

            # looks like a comment
          T
          def a(x) # trailing
          end
        =begin
        block comment
        =end
        end
      RUBY
    end

    it "counts heredoc lines (blank, interpolated, starting with #) as code, comment and blank lines not" do
      expect(described_class.code_lines(text).sort).to eq([2, 5, 6, 7, 8, 9, 10, 11, 12, 16])
    end
  end

  it "names nothing when Prism is below 1.0" do
    allow(described_class).to receive(:available?).and_return(false)

    expect(described_class.names(source, [3])).to eq([])
  end
end
