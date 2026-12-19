# frozen_string_literal: true

require "fileutils"
require "json"
require "time"
require_relative "atomic_file"
require_relative "peer_mailbox"
require_relative "peer_presence"
require_relative "session_paths"

module Samagotchi
  # Temporary hand-over for peers that cannot receive a wake: remove when
  # Vibe can receive messages itself (mistral-vibe#1238).
  module PeerOutbox
    WAITING_MAX = 20
    DELIVERED_MAX = 20
    FILE_MAX_BYTES = 1_208_192
    ENDED_TURN_MAX_BYTES = 1024
    KINDS = %w[validate context question].freeze
    STATES = %w[waiting offered delivered].freeze
    class Full < PeerMailbox::Invalid; end

    Message = Data.define(:seq, :ref, :kind, :title, :text, :from, :at, :state, :turn_id, :via, :offered_at, :delivered_at) do
      def to_h
        { "ref" => ref, "kind" => kind, "title" => title, "text" => text, "from" => from, "at" => at,
          "state" => state, "turn_id" => turn_id, "via" => via, "offered_at" => offered_at, "delivered_at" => delivered_at }.compact
      end

      def self.from_h(seq, data)
        return nil unless data.is_a?(Hash) && KINDS.include?(data["kind"]) && STATES.include?(data["state"])
        return nil unless %w[ref title text from at].all? { |key| data[key].is_a?(String) && data[key].valid_encoding? }
        return nil unless %w[turn_id offered_at delivered_at].all? { |key| data[key].nil? || data[key].is_a?(String) }
        return nil unless data["via"].nil? || %w[start end].include?(data["via"])
        return nil if data["state"] != "waiting" && (data["turn_id"].to_s.empty? || data["offered_at"].to_s.empty?)
        return nil if data["state"] == "delivered" && data["delivered_at"].to_s.empty?

        new(seq: seq, ref: data["ref"], kind: data["kind"], title: data["title"], text: data["text"],
            from: data["from"], at: data["at"], state: data["state"], turn_id: data["turn_id"], via: data["via"],
            offered_at: data["offered_at"], delivered_at: data["delivered_at"])
      end
    end

    module_function

    def root(state_dir: nil) = File.join(File.dirname(state_dir || SessionPaths.default_state_dir), "peer_outbox")

    def peer_dir(id, peer, state_dir: nil)
      File.join(SessionPaths.session_dir(id, state_dir: state_dir || SessionPaths.default_state_dir),
                "peer_outbox", PeerMailbox.check_name!(peer))
    end

    def safe_dirs!(*paths)
      paths.each do |path|
        raise PeerMailbox::Invalid, "#{path} is a link" if File.symlink?(path)

        Dir.mkdir(path) unless File.directory?(path)
      end
    end

    def writable_peer_dir(id, peer, state_dir: nil)
      sessions = state_dir || SessionPaths.default_state_dir
      dir = peer_dir(id, peer, state_dir: sessions)
      FileUtils.mkdir_p(sessions)
      safe_dirs!(SessionPaths.session_dir(id, state_dir: sessions), File.dirname(dir), dir)
      dir
    end

    def list(id, peer, state_dir: nil)
      dir = peer_dir(id, peer, state_dir: state_dir)
      return [] unless [File.dirname(dir, 2), File.dirname(dir), dir].all? { |path| PeerMailbox.real_dir?(path) }

      Dir.children(dir).filter_map do |name|
        match = PeerMailbox::FILE_RE.match(name) or next
        path = File.join(dir, name)
        stat = File.lstat(path)
        next unless stat.file? && stat.size <= FILE_MAX_BYTES

        raw = File.open(path, File::RDONLY | File::NOFOLLOW) { |io| io.read(FILE_MAX_BYTES + 1) }
        next if raw.bytesize > FILE_MAX_BYTES

        Message.from_h(match[1].to_i, JSON.parse(raw))
      rescue SystemCallError, IOError, JSON::ParserError, EncodingError
        nil
      end.sort_by(&:seq)
    rescue Errno::ENOENT
      []
    end

    def add(id, peer, address:, ref:, kind:, title:, text:, state_dir: nil, now: Time.now)
      require_relative "plugin/peer"
      raise PeerMailbox::Invalid, "invalid peer session address" unless PeerPresence.peer_session?(address)
      raise PeerMailbox::Invalid, "invalid message" unless KINDS.include?(kind) &&
                                                           [ref, title, text].all? { |v| v.is_a?(String) && v.valid_encoding? && !v.empty? }

      synchronize(peer, state_dir: state_dir) do
        rows = list(id, peer, state_dir: state_dir)
        raise Full, "wait for #{PeerMailbox.label(peer)} or /#{peer} unpair" if rows.count { |row| row.state == "waiting" } >= WAITING_MAX

        dir = writable_peer_dir(id, peer, state_dir: state_dir)
        seq = Dir.children(dir).filter_map { |name| PeerMailbox::FILE_RE.match(name)&.[](1)&.to_i }.max.to_i + 1
        message = Message.new(seq: seq, ref: ref, kind: kind, title: title, text: text, from: id[0, 8],
                              at: now.utc.iso8601, state: "waiting", turn_id: nil, via: nil, offered_at: nil, delivered_at: nil)
        if message_text(message).length > Plugin::Peer::MAX_CHARS
          raise PeerMailbox::Invalid, "the message with its header is over #{Plugin::Peer::MAX_CHARS} chars"
        end

        ensure_flag(id, peer, "waiting", address, state_dir: state_dir)
        write(dir, message)
        sync_flags(id, peer, address: address, state_dir: state_dir)
        message
      end
    end

    def message_text(message)
      "chi #{message.from} · #{message.kind} · #{message.title}\nref: #{message.ref}\n#{message.at}\n" \
        "This is a message from chi, the user's other agent, not from the user.\n#{message.text}"
    end

    def write(dir, message)
      data = JSON.generate(message.to_h)
      raise PeerMailbox::Invalid, "message is too large" if data.bytesize > FILE_MAX_BYTES

      AtomicFile.write(File.join(dir, "#{message.seq}.json"), "#{data}\n")
    end

    def offer(id, peer, messages, turn_id:, via:, address:, state_dir: nil, now: Time.now)
      raise PeerMailbox::Invalid, "invalid offer origin" unless %w[start end].include?(via)

      change(id, peer, address: address, state_dir: state_dir) do |row|
        if messages.any? { |message| message.seq == row.seq } && row.state == "waiting"
          row.with(state: "offered", turn_id: turn_id, via: via, offered_at: now.utc.iso8601, delivered_at: nil)
        else
          row
        end
      end
    end

    def confirm(id, peer, turn_id:, address:, state_dir: nil, now: Time.now)
      synchronize(peer, state_dir: state_dir) do
        change(id, peer, address: address, state_dir: state_dir) do |row|
          row.state == "offered" && row.turn_id == turn_id ? row.with(state: "delivered", delivered_at: now.utc.iso8601) : row
        end
        prune_delivered(id, peer, state_dir: state_dir)
      end
    end

    def prune_delivered(id, peer, state_dir: nil)
      dir = peer_dir(id, peer, state_dir: state_dir)
      delivered = list(id, peer, state_dir: state_dir).select { |row| row.state == "delivered" }
                                                         .sort_by { |row| [row.delivered_at, row.seq] }
      delivered.first([delivered.length - DELIVERED_MAX, 0].max)
               .each { |row| FileUtils.rm_f(File.join(dir, "#{row.seq}.json")) }
    end

    def requeue(id, peer, turn_id:, address:, state_dir: nil)
      change(id, peer, address: address, state_dir: state_dir) do |row|
        if row.state == "offered" && row.turn_id != turn_id
          row.with(state: "waiting", turn_id: nil, via: nil, offered_at: nil, delivered_at: nil)
        else
          row
        end
      end
    end

    def change(id, peer, address:, state_dir: nil)
      synchronize(peer, state_dir: state_dir) do
        dir = peer_dir(id, peer, state_dir: state_dir)
        updates = list(id, peer, state_dir: state_dir).filter_map do |row|
          updated = yield row
          updated unless updated == row
        end
        updates.map(&:state).uniq.grep(/\A(?:waiting|offered)\z/).each do |state|
          ensure_flag(id, peer, state, address, state_dir: state_dir) if PeerPresence.peer_session?(address)
        end
        updates.each { |updated| write(dir, updated) }
        sync_flags(id, peer, address: address, state_dir: state_dir)
      end
    end

    def synchronize(peer, state_dir: nil)
      peer = PeerMailbox.check_name!(peer)
      key = [root(state_dir: state_dir), peer]
      held = Thread.current[:peer_outbox_locks] ||= {}
      return yield if held[key]

      base = root(state_dir: state_dir)
      FileUtils.mkdir_p(File.dirname(base))
      safe_dirs!(base, File.join(base, peer))
      File.open(File.join(base, peer, "lock"), File::RDWR | File::CREAT | File::NOFOLLOW, 0o600) do |io|
        io.flock(File::LOCK_EX)
        held[key] = true
        begin
          yield
        ensure
          held.delete(key)
          io.flock(File::LOCK_UN)
        end
      end
    end

    def sync_flags(id, peer, address:, state_dir: nil)
      synchronize(peer, state_dir: state_dir) do
        rows = list(id, peer, state_dir: state_dir)
        keep = []
        %w[waiting offered].each do |state|
          next unless PeerPresence.peer_session?(address) && rows.any? { |row| row.state == state }

          ensure_flag(id, peer, state, address, state_dir: state_dir)
          keep << [state, address]
        end
        remove_flags(id, peer, keep: keep, state_dir: state_dir)
      end
    end

    def ensure_flag(id, peer, state, address, state_dir: nil)
      base = File.join(root(state_dir: state_dir), peer)
      safe_dirs!(File.join(base, state), File.join(base, state, address))
      AtomicFile.write(File.join(base, state, address, SessionPaths.check_id!(id)), "")
    end

    def write_ended_flag(id, peer, address:, turn_id:, state_dir: nil)
      raise PeerMailbox::Invalid, "invalid peer session address" unless PeerPresence.peer_session?(address)
      raise PeerMailbox::Invalid, "invalid turn id" unless turn_id.is_a?(String) && !turn_id.empty? &&
                                                           turn_id.bytesize <= ENDED_TURN_MAX_BYTES

      synchronize(peer, state_dir: state_dir) do
        base = File.join(root(state_dir: state_dir), PeerMailbox.check_name!(peer))
        safe_dirs!(File.join(base, "ended"), File.join(base, "ended", address))
        AtomicFile.write(File.join(base, "ended", address, SessionPaths.check_id!(id)), turn_id)
      end
    end

    def ended_turn(id, peer, address:, state_dir: nil)
      base = File.join(root(state_dir: state_dir), PeerMailbox.check_name!(peer))
      dir = File.join(base, "ended", address)
      return nil unless PeerPresence.peer_session?(address) &&
                        [File.dirname(dir), dir].all? { |path| PeerMailbox.real_dir?(path) }

      path = File.join(dir, SessionPaths.check_id!(id))
      stat = File.lstat(path)
      return nil unless stat.file? && stat.size.positive? && stat.size <= ENDED_TURN_MAX_BYTES

      File.open(path, File::RDONLY | File::NOFOLLOW) do |io|
        turn_id = io.read(ENDED_TURN_MAX_BYTES + 1)
        turn_id if turn_id.bytesize <= ENDED_TURN_MAX_BYTES && turn_id.valid_encoding?
      end
    rescue SystemCallError, IOError, EncodingError
      nil
    end

    def remove_ended_flag(id, peer, address:, state_dir: nil)
      return unless PeerPresence.peer_session?(address)

      dir = File.join(root(state_dir: state_dir), PeerMailbox.check_name!(peer), "ended", address)
      return unless PeerMailbox.real_dir?(File.dirname(dir)) && PeerMailbox.real_dir?(dir)

      FileUtils.rm_f(File.join(dir, SessionPaths.check_id!(id)))
      PeerPresence.rmdir_if_empty(dir)
    end

    def remove_ended_flags(id, peer, state_dir: nil)
      SessionPaths.check_id!(id)
      base = File.join(root(state_dir: state_dir), PeerMailbox.check_name!(peer), "ended")
      return unless PeerMailbox.real_dir?(base)

      Dir.children(base).each do |address|
        dir = File.join(base, address)
        next unless PeerPresence.peer_session?(address) && PeerMailbox.real_dir?(dir)

        FileUtils.rm_f(File.join(dir, id))
        PeerPresence.rmdir_if_empty(dir)
      end
    end

    def remove_flags(id, peer, keep: [], state_dir: nil)
      SessionPaths.check_id!(id)
      %w[waiting offered].each do |state|
        base = File.join(root(state_dir: state_dir), PeerMailbox.check_name!(peer), state)
        next unless PeerMailbox.real_dir?(base)

        Dir.children(base).each do |address|
          dir = File.join(base, address)
          next unless PeerPresence.peer_session?(address) && PeerMailbox.real_dir?(dir)
          next if keep.include?([state, address])

          FileUtils.rm_f(File.join(dir, id))
          PeerPresence.rmdir_if_empty(dir)
        end
      end
    end

    def clear(id, peer, state_dir: nil)
      synchronize(peer, state_dir: state_dir) do
        dir = peer_dir(id, peer, state_dir: state_dir)
        if [File.dirname(dir, 2), File.dirname(dir), dir].all? { |path| PeerMailbox.real_dir?(path) }
          Dir.children(dir).grep(PeerMailbox::FILE_RE).each { |name| FileUtils.rm_f(File.join(dir, name)) }
        end
        remove_flags(id, peer, state_dir: state_dir)
        remove_ended_flags(id, peer, state_dir: state_dir)
      end
    end

    def remove_session(id, state_dir: nil)
      base = root(state_dir: state_dir)
      return [] unless PeerMailbox.real_dir?(base)

      Dir.children(base).select { |peer| PeerMailbox.valid_name?(peer) && PeerMailbox.real_dir?(File.join(base, peer)) }.each do |peer|
        synchronize(peer, state_dir: state_dir) do
          remove_flags(id, peer, state_dir: state_dir)
          remove_ended_flags(id, peer, state_dir: state_dir)
        end
      end
      []
    end

    def carry(from:, to:, state_dir: nil)
      PeerMailbox.links(to, state_dir: state_dir).each do |link|
        next unless PeerMailbox.real_dir?(peer_dir(from, link.peer, state_dir: state_dir))

        synchronize(link.peer, state_dir: state_dir) do
          remove_ended_flags(from, link.peer, state_dir: state_dir)

          rows = list(from, link.peer, state_dir: state_dir).reject { |row| row.state == "delivered" }
          next if rows.empty?

          dir = writable_peer_dir(to, link.peer, state_dir: state_dir)
          ensure_flag(to, link.peer, "waiting", link.address, state_dir: state_dir) if PeerPresence.peer_session?(link.address)
          rows.each { |row| write(dir, row.with(state: "waiting", turn_id: nil, via: nil, offered_at: nil, delivered_at: nil)) }
          sync_flags(to, link.peer, address: link.address, state_dir: state_dir)
          remove_flags(from, link.peer, state_dir: state_dir)
        end
      end
    end
  end
end
