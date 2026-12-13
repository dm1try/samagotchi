# frozen_string_literal: true

module Samagotchi
  class Toolkit
    module ChangeWords
      module_function

      def explained(before, after)
        added = names(after) - names(before)
        removed = names(before) - names(after)
        parts = []
        hard = after.removed - before.removed
        left = removed - hard
        soft = after.reachable - before.reachable - removed
        parts << "declares #{added.join(", ")}" unless added.empty?
        parts << "leaves out #{left.join(", ")}" unless left.empty?
        parts << "removes #{hard.join(", ")} (call_tool can't reach #{hard.size == 1 ? "it" : "them"})" unless hard.empty?
        parts << "lets call_tool reach #{soft.join(", ")}" unless soft.empty?
        text = after.resolved.prompt
        parts << (text ? "sends its kit's prompt text" : "drops the kit's prompt text") if text != before.resolved.prompt
        parts.concat(group_changes(before.resolved.groups, after.resolved.groups))
        parts << "declares the same tools under its own name" if parts.empty?
        "Switching to #{after.toolkit.label} #{parts.join("; ")}."
      end

      def resolved(before, after)
        return "changes toolkit (which this session is on)" unless before && after
        return "changes toolkit #{before.name}, which this session is on: #{fallback_words(before)}" if after.fallback

        added = after.added - before.added
        removed = before.added - after.added
        parts = []
        parts << "declares #{added.join(", ")}" unless added.empty?
        parts << "leaves out #{removed.join(", ")}" unless removed.empty?
        if after.prompt != before.prompt
          parts << (if after.prompt
                      "its prompt text (#{characters(before.prompt&.length || 0)} → #{characters(after.prompt.length)} characters)"
                    else
                      "drops its kit's prompt text"
                    end)
        end
        parts << "reaches all groups" if before.groups != :all && after.groups == :all
        parts << "changes groups" if before.groups != after.groups && before.groups == :all && after.groups != :all
        return "changes toolkit #{after.name}, which this session is on" if parts.empty?

        "changes toolkit #{after.name}, which this session is on: #{parts.join("; ")}"
      end

      def names(explained) = explained.declared.map(&:name)

      def group_changes(before, after)
        return [] if before == after
        return ["reaches all groups"] if after == :all
        return ["limits groups to #{after.empty? ? "none" : after.join(", ")}"] if before == :all

        added = after - before
        removed = before - after
        changes = []
        changes << "reaches groups #{added.join(", ")}" unless added.empty?
        changes << "leaves out groups #{removed.join(", ")}" unless removed.empty?
        changes
      end

      def fallback_words(before)
        "from the next turn this session declares every tool (full) until a version declares #{before.name} again"
      end

      def characters(count) = count.to_s.reverse.scan(/\d{1,3}/).join(",").reverse
    end
  end
end
