# frozen_string_literal: true

require "time"

require_relative "../config"
require_relative "../model_match"

module Samagotchi
  module SystemOne
    # One rule's record: what System 1 has judged for it and what the user
    # did about those asks. Built from `SystemOne::Log#entries` (judgments
    # joined with their last label), filtered to one rule — an ask two rules
    # raised counts for each of them (its `other_rules`). The gate before
    # System 1 answers for the user: enough clean allows at the threshold,
    # and no false allow among the rule's last 20 labelled asks
    # (docs/guardrails.md, "System 1"). A rule in
    # guardrails.system_one.repo_rules goes by repository: what the user allowed
    # in one says nothing about another, so its record is built per repo.
    #
    # It also goes by judge: what one model earned says nothing about another
    # (a quantisation is another model), so a judge is trusted for its own
    # clean allows only, and starts from none.
    #
    # An ask with no label, no probability, or a `none` label counts for
    # neither side: only a judgment the user actually answered teaches
    # anything. A call the user's own message asked for is answered by that
    # message: its line (`via: "message"`) counts as a clean allow by itself,
    # once per turn: a push that failed and ran again was one request.
    class Record
      # The labels that mean the user let the call through.
      ALLOW_LABELS = %w[allow_once allow_wide].freeze
      # A judgment at the threshold that the user did not allow: System 1
      # was wrong, and the rule's record is not clean.
      FALSE_ALLOW_LABELS = %w[deny should_have_asked].freeze
      # How many of the rule's answered asks the false-allow check looks at,
      # the last ones by when the user was asked (a replay writes old asks at
      # the file's end).
      WINDOW = 20

      # Whether +rule+'s record goes by repository
      # (guardrails.system_one.repo_rules, read like .rules).
      def self.per_repo?(rule)
        ModelMatch.parse(Config.get("guardrails.system_one.repo_rules")).include?(rule.to_s)
      end

      attr_reader :rule, :entries

      # @param entries [Array<Hash>] SystemOne::Log#entries, oldest first
      # @param rule [String] the rule the record is for
      # @param repo [String, nil] only this repository's asks (a judgment's
      #   repo: Guardrails::Targets#repo, its common git dir); nil: all of the
      #   rule's. A line with no repo is in no repository's record.
      # @param judge [AnsweredModel, nil] the model judging now; one with no
      #   id never qualifies. nil: every judge's asks, for a listing
      def initialize(entries, rule:, repo: nil, judge: nil)
        # In the call: the testing kit loads this file and counts its requires.
        require_relative "../answered_model"
        @rule = rule.to_s
        @judge = judge && [judge.id, judge.asked || judge.id]
        @entries = Array(entries).select { |entry| asks?(entry) && (repo.nil? || entry["repo"] == repo) }
      end

      # The judgment names the rule the ask was for; an ask two rules raised
      # carries the others in `other_rules`, so it counts in each of their
      # records too.
      def asks?(entry)
        entry["rule"].to_s == @rule || Array(entry["other_rules"]).any? { |other| other.to_s == @rule }
      end

      # @param threshold [Float] the probability an auto-allow needs
      # @param min_record [Integer] how many clean allows the rule needs
      # @return [Boolean] whether System 1 may answer this rule for the user
      def qualifies?(threshold:, min_record:)
        return false if @judge && @judge.first.nil?
        return false if clean(threshold: threshold) < min_record.to_i

        !false_allow?(threshold: threshold)
      end

      # Whether the record only lacks clean allows: a known judge and no false
      # allow, but fewer than +min_record+. Only then may the user's own
      # message stand in for it (GuardrailWiring#system_one_message_approval).
      def short?(threshold:, min_record:)
        return false if @judge && @judge.first.nil?

        clean(threshold: threshold) < min_record.to_i && !false_allow?(threshold: threshold)
      end

      # @return [Integer] the judge's asks at the threshold the user allowed,
      #   on the card or in their message (.by_message?)
      def clean(threshold:)
        own.count { |entry| high?(entry, threshold) && ALLOW_LABELS.include?(entry["answer"].to_s) } + by_message(threshold: threshold)
      end

      # @return [Integer] how many of the #clean ones the user's message
      #   allowed: one per session and turn (a line that names no turn is one)
      def by_message(threshold:)
        own.select { |entry| high?(entry, threshold) && by_message?(entry) }
           .uniq { |entry| entry["turn_id"].to_s.empty? ? entry.object_id : entry.values_at("session_id", "turn_id") }.size
      end

      # Whether a false allow holds the rule back: one of the last WINDOW
      # answered asks this judge may have judged (either of a line's names is
      # its own), or, where a line doesn't say who judged, of those and the
      # unknown ones together. A known other judge's says nothing here. Two
      # windows, so unknown allows can't push this judge's own out.
      def false_allow?(threshold:)
        windows = @judge ? [entries.select { |e| maybe_own?(e) }, entries.select { |e| maybe_own?(e) || unknown?(e) }] : [entries]
        windows.any? do |list|
          answered(list).last(WINDOW).any? { |entry| high?(entry, threshold) && FALSE_ALLOW_LABELS.include?(entry["answer"].to_s) }
        end
      end

      # @return [Integer] the rule's asks another judge, or an unknown one, had
      def others = entries.size - own.size

      # The counts a `/guardrails` listing shows: how many asks the rule has,
      # how many were answered, and how each was answered.
      # @return [Hash]
      def summary
        labeled_size = own.count { |entry| !entry["answer"].nil? }
        {
          rule: rule,
          asks: own.size,
          labelled: labeled_size,
          allow_once: count("allow_once"),
          allow_wide: count("allow_wide"),
          deny: count("deny"),
          should_have_asked: count("should_have_asked"),
          none: count("none"),
          no_label: own.size - labeled_size,
          no_p: own.count { |entry| entry["p"].nil? }
        }
      end

      private

      # The asks that count for the judge: both names of the line, the one that
      # answered and the one asked, are its own (a host may answer every model
      # under one name). Every ask without a judge.
      def own
        @own ||= @judge ? entries.select { |entry| names(entry) == @judge } : entries
      end

      def maybe_own?(entry) = names(entry).compact.intersect?(@judge)

      def unknown?(entry) = names(entry).compact.empty?

      # Who judged a line: [answered, asked]; a moving word (0.220.0 wrote
      # `served`) is no name.
      def names(entry)
        answered = entry["model"]
        [answered, entry["model_asked"] || answered].map { |name| name unless name.to_s.strip.empty? || AnsweredModel.moving?(name) }
      end

      # The asks that take a place in the window: a judgment the user answered
      # (not `none`), ordered by when they were asked. A line with no readable
      # time stays beside the one before it in the file.
      def answered(list)
        last = nil
        list.reject { |entry| entry["p"].nil? || ["", "none"].include?(entry["answer"].to_s) }
            .each_with_index.map { |entry, index| [(last = asked_at(entry) || last || 0.0), index, entry] }
            .sort_by { |at, index, _entry| [at, index] }.map(&:last)
      end

      def asked_at(entry)
        [entry["asked_at"], entry["at"]].each do |text|
          return Time.iso8601(text.to_s).to_f
        rescue ArgumentError
          next
        end
        nil
      end

      # A call the user's own message approved, with no label since (a
      # should_have_asked makes it a false allow; none, a stopped turn's).
      def by_message?(entry) = entry["decision"] == "auto" && entry["via"] == "message" && entry["answer"].nil?

      # Judged at or above +threshold+.
      def high?(entry, threshold) = !entry["p"].nil? && entry["p"].to_f >= threshold.to_f

      def count(label)
        own.count { |entry| entry["answer"].to_s == label }
      end
    end
  end
end
