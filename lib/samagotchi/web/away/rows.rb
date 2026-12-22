# frozen_string_literal: true

require "time"
require_relative "../../client_id"
require_relative "../../session"
require_relative "../../session_chain"
require_relative "../push/attention"
require_relative "../push/notifier"

module Samagotchi
  module Web
    class Away
      # Which sessions the owner's list shows, and as what. Pure: it reads
      # SessionHub#entries' pairs (a summary, its Session) and the times
      # passed in. A row is [id, group]; a session has one, in the first
      # group that fits:
      #
      #   need      it waits for the owner now (Push::Attention.waits?), the
      #             longest first, a card (it has no time) last; all of them
      #   middle    the session the owner last touched
      #   finished  its last turn ended since the owner left: completed,
      #             failed, or stopped by a hook; newest first, LIMIT of them
      #   running   a turn runs in it
      #
      # A delegate is only ever in need (its result is its parent's); a
      # session a schedule or an agent started only in need, in finished when
      # it failed, or in middle.
      module Rows
        LIMIT = 50
        # The groups that keep a list alive: the other two are extra lines.
        COUNTED = %w[need finished].freeze
        NAME_MAX = 120

        # @!attribute rows [Array<Array(String, String)>] id and group
        # @!attribute more [Integer] the finished ones over LIMIT
        Built = Data.define(:rows, :more)

        # The hub's sessions by id, and who continues whom.
        class Index
          def initialize(pairs)
            @pairs = pairs.to_h { |summary, session| [summary[:id], [summary, session]] }
            links = pairs.map do |summary, _|
              SessionChain::Links::Row.new(id: summary[:id], continues: summary[:continues], archived: summary[:archived],
                                           created_at: summary[:created_at])
            end
            # Given rows and no schedules' heads: no file is read.
            @links = SessionChain::Links.new(state_dir: nil, sessions: links, anchor_heads: {})
          end

          # The id a row of +id+ means now: itself while a list shows it (one
          # unarchived after its continue), else the newest link of its chain;
          # nil when that is gone or not one a list shows either.
          def head(id)
            return id if id && Rows.shown?(summary(id))

            newest = id && @links.latest(id)
            newest if newest && Rows.shown?(summary(newest))
          end

          def summary(id) = @pairs[id]&.first
          def session(id) = @pairs[id]&.last
          def shown = @pairs.each_value.map(&:first).select { |summary| Rows.shown?(summary) }
        end

        module_function

        # @param index [Index]
        # @param since [Time] when the owner left
        # @param last [String, nil] the session they last touched
        # @param kept [Array<String>] finished rows of the list before,
        #   never opened: finished here too, whenever they ended
        # @param alone [Boolean] +last+ is worth a list by itself (they were
        #   away long, or left text unsent)
        # @return [Built, nil] nil when nothing calls for a list
        def build(index, since:, last:, kept: [], alone: false)
          need, rest = index.shown.partition { |summary| Push::Attention.waits?(summary) }
          last = index.head(last)
          middle, rest = rest.partition { |summary| summary[:id] == last && !summary[:delegate] }
          kept = kept.filter_map { |id| index.head(id) }
          finished, rest = rest.partition { |summary| kept.include?(summary[:id]) || finished?(index, summary, since) }
          alone ||= middle.any? { |summary| ended_since?(summary, since) }
          return nil if need.empty? && finished.empty? && !(alone && middle.any?)

          finished.sort_by! { |summary| -(ended_at(summary)&.to_f || 0) }
          running = rest.select { |summary| running?(summary) && own?(index, summary) }
          groups = { "need" => need.sort_by { |summary| asked_at(summary)&.to_f || Float::INFINITY }, "middle" => middle,
                     "finished" => finished.first(LIMIT), "running" => running }
          Built.new(rows: groups.flat_map { |group, list| list.map { |summary| [summary[:id], group] } },
                    more: [finished.size - LIMIT, 0].max)
        end

        # Whether a row of +group+ stays on the list, by itself: one that
        # needs the owner goes once it no longer waits.
        def still?(group, summary) = group != "need" || Push::Attention.waits?(summary)

        def counted?(group) = COUNTED.include?(group)

        # A row as the page gets it (docs/internals/web-push.md, While you
        # were away, has the fields).
        # @return [Hash] symbol keys
        def show(index, id, group, now:)
          summary = index.summary(id)
          parent = index.summary(index.head(summary[:parent_id])) if summary[:delegate]
          folder = summary[:project_root] || summary[:working_directory]
          stands = standing(summary, group, now)
          { id: id, group: group, name: name(summary), parent: parent && name(parent), project: folder && File.basename(folder),
            dir: summary[:project_root], url: Push::Notifier.session_url(summary, from: "away", at: ("answer" if group == "finished" && stands[:state] == "finished")),
            **stands }
        end

        # {state:, kind:, text:, age_s:}: a finished row says how its turn
        # ended even while the next one runs; any other, where it stands.
        def standing(summary, group, now)
          line = summary[:now] || {}
          text = ->(phase) { line[:text] if line[:phase] == phase }
          if Push::Attention.waits?(summary) && group != "finished"
            kind = Push::Attention.open_question(summary)&.dig(:kind) || "card"
            { state: "waiting", kind: kind, text: text.call("waiting"), age_s: age(asked_at(summary), now) }
          elsif running?(summary) && group != "finished"
            { state: "running", kind: nil, text: text.call("running"), age_s: age(time(line[:at]), now) }
          else
            state, words = ending(summary[:last_turn] || {}, text.call("done"))
            { state: state, kind: nil, text: words, age_s: age(ended_at(summary), now) }
          end
        end

        def ending(turn, answer)
          case turn["outcome"]
          when "completed" then ["finished", answer]
          when "failed" then ["failed", turn["error_kind"]&.tr("_", " ")]
          when "canceled" then ["stopped", turn["stopped_by"]]
          when nil then ["idle", nil]
          else ["stopped", nil]
          end
        end

        def shown?(summary) = !!summary && !summary[:archived] && !summary[:test_run] && !summary[:damaged]

        def running?(summary) = summary[:status] == Session::STATUS_RUNNING

        def finished?(index, summary, since)
          return false unless ended_since?(summary, since)

          summary[:last_turn]["outcome"] == "failed" ? !summary[:delegate] : own?(index, summary)
        end

        def ended_since?(summary, since)
          turn = summary[:last_turn] || {}
          ended = ended_at(summary)
          return false unless ended && ended > since

          %w[completed failed].include?(turn["outcome"]) || (turn["outcome"] == "canceled" && !turn["stopped_by"].nil?)
        end

        # The owner's own: not a delegate, nor started by an agent or a schedule.
        def own?(index, summary)
          session = index.session(summary[:id])
          !summary[:delegate] && session.driver.to_s.empty? && !ClientId.schedule?(session.first_turn_client_id)
        end

        def name(summary) = Push::Attention.clip(Push::Attention.session_name(summary), NAME_MAX)

        def asked_at(summary) = time(Push::Attention.open_question(summary)&.dig(:created_at))
        def ended_at(summary) = time(summary.dig(:last_turn, "ended_at"))

        def time(text)
          text.is_a?(String) ? Time.iso8601(text) : nil
        rescue ArgumentError
          nil
        end

        def age(time, now) = time && [(now - time).round, 0].max

        private_class_method :standing, :ending, :running?, :finished?, :ended_since?, :own?, :name, :asked_at, :ended_at, :time, :age
      end
    end
  end
end
