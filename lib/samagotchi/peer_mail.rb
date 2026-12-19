# frozen_string_literal: true

require "io/wait"
require "json"
require_relative "peer_announce"
require_relative "peer_outbox"
require_relative "plugin/peer"
require_relative "session"

module Samagotchi
  # Vibe's hook hand-over; remove when Vibe can receive messages itself
  # (mistral-vibe#1238). The presence files are pointers, never authority.
  class PeerMail
    EVENTS = %w[pre_agent pre_llm post_agent].freeze
    RESPONSE_TAIL_CHARS = 4 * 1024

    def initialize(peer, stdin:, access:, state_dir:)
      @peer = peer
      @stdin = stdin
      @access = access
      @state_dir = state_dir
    end

    def run
      return nil unless PeerMailbox.valid_name?(@peer)

      input = read_input
      event = input["hook_event_name"]
      address = input["session_id"]
      turn = input["turn_id"]
      return nil unless EVENTS.include?(event) && PeerPresence.peer_session?(address)
      return nil unless turn.is_a?(String) && !turn.empty? && turn.length <= 256

      PeerOutbox.synchronize(@peer, state_dir: @state_dir) do
        ids = heads(address)
        clean_flags(address, ids, turn)
        case event
        when "pre_agent" then pre_agent(ids, address, turn, input["prompt"])
        when "pre_llm" then confirm(ids, address, turn)
        when "post_agent" then post_agent(ids, address, turn, input["response_text"])
        end
      end
    end

    private

    def read_input
      return {} if @stdin.nil? || (@stdin.respond_to?(:tty?) && @stdin.tty?)

      raw = if @stdin.is_a?(IO)
              read_io
            else
              @stdin.read(PeerAnnounce::STDIN_MAX_BYTES)
            end
      parsed = JSON.parse(raw.to_s)
      parsed.is_a?(Hash) ? parsed : {}
    rescue JSON::ParserError, EncodingError, IOError, SystemCallError
      {}
    end

    def read_io
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + PeerAnnounce::STDIN_SECONDS
      buffer = +""
      while buffer.bytesize < PeerAnnounce::STDIN_MAX_BYTES
        left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        break unless left.positive? && @stdin.wait_readable(left)

        chunk = @stdin.read_nonblock(PeerAnnounce::STDIN_MAX_BYTES - buffer.bytesize, exception: false)
        break if chunk.nil?
        next if chunk == :wait_readable

        buffer << chunk
      end
      buffer
    end

    def heads(address)
      PeerPresence.paired_sessions(@peer, address, state_dir: @state_dir).filter_map do |id|
        next unless Session.exist?(id, state_dir: @state_dir)

        head = @access.head(id).id
        link = PeerMailbox.link(head, @peer, state_dir: @state_dir)
        head if link&.address == address
      end.uniq.sort
    end

    def clean_flags(address, ids, turn)
      %w[waiting offered].each do |state|
        dir = File.join(PeerOutbox.root(state_dir: @state_dir), @peer, state, address)
        next unless PeerMailbox.real_dir?(File.dirname(dir)) && PeerMailbox.real_dir?(dir)

        Dir.children(dir).each do |id|
          next unless SessionPaths.valid_id?(id)
          next if ids.include?(id) && PeerOutbox.list(id, @peer, state_dir: @state_dir).any? { |row| row.state == state }

          FileUtils.rm_f(File.join(dir, id))
        end
        PeerPresence.rmdir_if_empty(dir)
      end

      dir = File.join(PeerOutbox.root(state_dir: @state_dir), @peer, "ended", address)
      return unless PeerMailbox.real_dir?(File.dirname(dir)) && PeerMailbox.real_dir?(dir)

      Dir.children(dir).each do |id|
        next unless SessionPaths.valid_id?(id)
        next if ids.include?(id) && PeerOutbox.ended_turn(id, @peer, address: address, state_dir: @state_dir) == turn

        PeerOutbox.remove_ended_flag(id, @peer, address: address, state_dir: @state_dir)
      end
      PeerPresence.rmdir_if_empty(dir)
    end

    def rows(ids)
      ids.flat_map { |id| PeerOutbox.list(id, @peer, state_dir: @state_dir).map { |message| [id, message] } }
         .sort_by { |id, message| [message.at, id, message.seq] }
    end

    def pre_agent(ids, address, turn, prompt)
      ids.each { |id| PeerOutbox.requeue(id, @peer, turn_id: turn, address: address, state_dir: @state_dir) }
      pair = "chi-peer: this Vibe session's id is #{address}" if prompt.is_a?(String) && prompt.match?(/pair with chi/i)
      selected, text = select_messages(rows(ids).select { |_, row| row.state == "waiting" }, suffix: pair)
      return nil if text.empty?

      offer(selected, address, turn, "start")
      result = { "hook_specific_output" => { "additional_context" => text } }
      result["system_message"] = selected.empty? ? "chi: this session's id, for pairing" : line(selected)
      result
    end

    def confirm(ids, address, turn)
      ids.each { |id| PeerOutbox.confirm(id, @peer, turn_id: turn, address: address, state_dir: @state_dir) }
      nil
    end

    def post_agent(ids, address, turn, response)
      confirm(ids, address, turn)
      all = rows(ids)
      ended_ids = ids.select { |id| PeerOutbox.ended_turn(id, @peer, address: address, state_dir: @state_dir) == turn }
      unless ended_ids.empty?
        ended_ids.each { |id| PeerOutbox.remove_ended_flag(id, @peer, address: address, state_dir: @state_dir) }
        sent = all.select do |_, row|
          row.turn_id == turn && row.via == "end" && %w[offered delivered].include?(row.state)
        end
        return { "system_message" => line(sent, prefix: "sent to Vibe at its turn end · ") } unless sent.empty?
      end
      return nil if all.any? { |_, row| row.turn_id == turn && row.via == "end" && %w[offered delivered].include?(row.state) }
      return nil unless response.is_a?(String)

      response = response[-RESPONSE_TAIL_CHARS, RESPONSE_TAIL_CHARS] || response
      prefix = "Your last answer, which the user saw:\n#{response}\n\n" \
               "Your answer above stands; this is a new message from chi."
      eligible = all.select { |_, row| row.state == "waiting" && %w[validate question].include?(row.kind) }
      selected, text = select_messages(eligible, prefix: prefix)
      return nil if selected.empty?

      offer(selected, address, turn, "end")
      { "decision" => "deny", "reason" => text, "system_message" => line(selected) }
    end

    def select_messages(candidates, prefix: nil, suffix: nil)
      selected = []
      parts = []
      candidates.each do |item|
        text = PeerOutbox.message_text(item.last)
        candidate = [prefix, *parts, text, suffix].compact.join("\n\n")
        break if candidate.length > Plugin::Peer::MAX_CHARS

        selected << item
        parts << text
      end
      [selected, [prefix, *parts, suffix].compact.join("\n\n")]
    end

    def offer(selected, address, turn, via)
      selected.group_by(&:first).each do |id, items|
        PeerOutbox.offer(id, @peer, items.map(&:last), turn_id: turn, via: via, address: address, state_dir: @state_dir)
        PeerOutbox.write_ended_flag(id, @peer, address: address, turn_id: turn, state_dir: @state_dir) if via == "end"
      end
    end

    def line(selected, prefix: "")
      message = selected.first.last
      more = selected.length - 1
      "chi #{message.from}: #{prefix}#{message.kind} · #{message.title}#{" and #{more} more" if more.positive?}"
    end
  end
end
