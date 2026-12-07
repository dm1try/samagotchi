# frozen_string_literal: true

module AffectedSpecs
  # The suite's leftover-thread logs (spec/support/thread_leftovers.rb: one
  # tmp/thread_leftovers<N>.log per rspec process, a line per example that
  # left threads running) as one `timing:` hint after a --run. Report only
  # (docs/testing.md, "Waiting and time", rule 3). #clear goes first: a
  # plain rspec run clears only its own file, and a parallel run's other
  # files would be an older run's.
  class ThreadLeftovers
    GLOB = "tmp/thread_leftovers*.log"
    SHOWN = 3

    def initialize(root)
      @root = root
    end

    def clear = files.each { |file| File.delete(file) }

    # @return [String, nil] nil when no example left a thread
    def hint
      rows = files.flat_map { |file| File.readlines(file, chomp: true) }.filter_map { |line| parse(line) }
      return nil if rows.empty?

      groups = Hash.new(0)
      rows.each { |_, counts| counts.each { |group, count| groups[group] += count } }
      top = groups.sort_by { |group, count| [-count, group] }.first(SHOWN).map { |group, count| "#{group} x#{count}" }
      examples = rows.map(&:first).first(SHOWN)
      more = rows.size > SHOWN ? ", …" : ""
      "timing: #{rows.size} example#{"s" unless rows.size == 1} left threads running (#{GLOB}): #{top.join(", ")}; " \
        "#{examples.join(", ")}#{more}; a spec stops and waits for what it starts " \
        '(docs/testing.md, "Waiting and time", rule 3)'
    end

    private

    def files = Dir.glob(File.join(@root, GLOB))

    # "<location>\t<group> xN, …" → [location, { group => N }]
    def parse(line)
      location, groups = line.split("\t", 2)
      return nil if groups.to_s.empty?

      counts = groups.split(", ").to_h do |entry|
        group, count = entry.rpartition(" x").values_at(0, 2)
        [group, Integer(count, exception: false) || 1]
      end
      [location, counts]
    end
  end
end
