# frozen_string_literal: true

require_relative "analytics_file"
require_relative "client_id"

module Samagotchi
  # One finished turn's display messages as the worker builds them for the
  # participant audience (the participants bundle's, docs/internals/audiences.md):
  # the visible messages (#visible) through MessageDisplay#messages_for_display
  # with parts: true, markdown: false (the owner's show's display), built
  # from that turn's own saved messages, and the ids of its
  # turns no person sent (the turn records marked automatic, the live ones,
  # a delegate child's first turn). Runs on an audience instance's thread only. Its web
  # parts are required on first use (the worker loads them only with a
  # participant audience attached).
  module ParticipantTurns
    MODEL_ROLES = %w[model assistant].freeze

    # A bare holder of MessageDisplay: with markdown: false it reads no ivar.
    class Holder
      def self.instance
        @instance ||= begin
          require_relative "web/message_display"
          require_relative "web/non_owner_reads"
          new.extend(Web::MessageDisplay)
        end
      end
    end

    module_function

    # @param messages [Array<Hash>] saved messages (one turn's, or more)
    # @param cwd [String, nil] the session's folder (tool rows' paths)
    # @return [Array<Hash>] display messages ([] when the display fails)
    def display(messages, cwd:)
      holder = Holder.instance
      holder.send(:messages_for_display, visible(messages), parts: true, cwd: cwd, markdown: false)
    end

    # The saved messages with each model message's content as a participant
    # may read it (Web::NonOwnerReads.visible_raw: no cut-off thought or tool
    # call left as text).
    def visible(messages)
      Array(messages).map do |message|
        next message unless message.is_a?(Hash) && MODEL_ROLES.include?((message[:role] || message["role"]).to_s)

        key = message.key?(:content) ? :content : "content"
        content = message[key]
        content.is_a?(String) ? message.merge(key => Web::NonOwnerReads.visible_raw(content)) : message
      end
    end

    # The ids of the turns no person sent: the prompts in +messages+ whose
    # saved client is no person's (the Engine saves the origin's client_id
    # on the prompt: SessionMetrics#automatic_origin?'s rule, so a turn's
    # own messages tell it), the turn records marked automatic (a turn
    # saved before its prompt kept its client), the live ones (+live+: a
    # turn_started the audience saw say so, or the running turn at its
    # attach) and a delegate child's first turn (+first_turn_id+: the
    # session's first prompt's turn id, nil for a session that is no
    # delegate child). Unlike chi web's, nothing here depends on where the
    # messages start: a turn's own messages give the same ids as the whole
    # conversation's.
    # @param records [Array<Hash>] analytics turn records (string keys)
    # @return [Set<String>]
    def automatic_ids(records, live: [], first_turn_id: nil, messages: [])
      ids = Array(records).filter_map { |record| record["id"].to_s if record.is_a?(Hash) && record["automatic"] }
      ids.concat(automatic_prompts(messages))
      ids.concat(Array(live).map(&:to_s))
      ids << first_turn_id.to_s if first_turn_id
      Set.new(ids)
    end

    # The turn ids of the prompts in +messages+ a client that is no
    # person's sent.
    def automatic_prompts(messages)
      Array(messages).filter_map do |message|
        next unless message.is_a?(Hash) && (message[:role] || message["role"]).to_s == "user"

        turn_id = message[:turn_id] || message["turn_id"]
        client_id = message[:client_id] || message["client_id"]
        turn_id.to_s if turn_id && client_id && !ClientId.human?(client_id.to_s)
      end
    end

    # The saved turn records of the session in +session_dir+ ([] for none).
    def records(session_dir)
      Array(AnalyticsFile.read(session_dir.to_s)&.fetch("turn_records", nil))
    end

    # The session's first prompt's turn id (a delegate child's task).
    def first_turn_id(messages)
      first = Array(messages).find do |message|
        message.is_a?(Hash) && (message[:role] || message["role"]).to_s == "user" && (message[:turn_id] || message["turn_id"])
      end
      first && (first[:turn_id] || first["turn_id"]).to_s
    end
  end
end
