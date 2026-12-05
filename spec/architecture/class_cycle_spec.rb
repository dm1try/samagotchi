# frozen_string_literal: true

require "spec_helper"
require_relative "../../script/partial_use/units"

# The class reference graph of lib/samagotchi (the shipped bundles apart),
# read with the Prism scan script/load-check uses and never loaded: an edge
# from each reference's lexical scope (the class or module the reference is
# written in) to the constant it resolves to (PartialUse::Units#resolve). An
# autoload line is no reference. The largest strongly connected component is
# the knot: classes that reach each other both ways. docs/architecture.md
# (Facts and operations) says why it should shrink, not grow.
RSpec.describe "the class reference graph" do
  # Measured 2026-12-05 after InboxDelivery left SessionInbox and the owner
  # read moved to OwnerLock.for_session (38 on main 938e60df3 before them),
  # 18 then; 19 since 2026-12-05 (13566fd73): P's batch protection read added
  # Schedules::ProtectionPart (its batch_links builds a SessionChain::Links).
  # Lower it when the knot shrinks. (A method, not a constant: a constant
  # here would be top-level, beside every other spec's.)
  def pin = 19

  def class_graph(units)
    graph = Hash.new { |hash, key| hash[key] = [] }
    units.units.each_value do |unit|
      unit.refs.each do |ref|
        next if ref.scope.empty?

        from = ref.scope.join("::")
        to = units.resolve(ref.parts, ref.scope)
        # The bare Samagotchi namespace is everyone's parent: an edge through
        # it would join every class to every other.
        next if to.nil? || to == from || [from, to].include?("Samagotchi")

        graph[from] << to
      end
    end
    graph.transform_values(&:uniq)
  end

  # Tarjan's strongly connected components, iterative (the graph has ~4,700
  # nodes: a recursive walk would go deep). Only components of two or more.
  def components(graph)
    index = {}
    low = {}
    on_stack = {}
    stack = []
    found = []
    counter = 0
    visit = lambda do |node|
      index[node] = low[node] = counter
      counter += 1
      stack << node
      on_stack[node] = true
    end
    (graph.keys | graph.values.flatten).each do |start|
      next if index.key?(start)

      visit.call(start)
      work = [[start, 0]]
      until work.empty?
        node, position = work.last
        successors = graph.fetch(node, [])
        if position < successors.size
          work.last[1] += 1
          succ = successors[position]
          if !index.key?(succ)
            visit.call(succ)
            work << [succ, 0]
          elsif on_stack[succ]
            low[node] = [low[node], index[succ]].min
          end
          next
        end

        work.pop
        low[work.last[0]] = [low[work.last[0]], low[node]].min unless work.empty?
        next unless low[node] == index[node]

        component = []
        loop do
          member = stack.pop
          on_stack[member] = false
          component << member
          break if member == node
        end
        found << component if component.size > 1
      end
    end
    found
  end

  it "finds a two-way pair and leaves a one-way chain apart" do
    graph = { "A" => %w[B], "B" => %w[C A], "C" => %w[D], "D" => [] }

    expect(components(graph).map(&:sort)).to eq([%w[A B]])
  end

  it "keeps the largest class cycle at or below its pin" do
    largest = components(class_graph(PartialUse::Units.new)).max_by(&:size) || []

    expect(largest.size).to be <= pin, <<~MSG
      The largest class cycle has #{largest.size} classes (pin #{pin}): a new two-way reference joined the cycle.
      See docs/architecture.md (Facts and operations); lower the pin when it shrinks.
      #{largest.sort.join("\n")}
    MSG
  end
end
