# frozen_string_literal: true

require "socket"
require "json"
require "samagotchi/bridge"
require "samagotchi/testing/waiting"

# A toy audience for the seam specs (spec/bridge/audience_seam_spec.rb,
# docs/internals/audiences.md): no product code. Its projector keeps every
# event it is given (symbol keys); its fold is the event list, grouped by
# turn, a settled turn's items in place of what streamed; its #turn_items
# is each message's role and content, unredacted (the core gate's to
# redact).
module ToyAudience
  # The owner's secret literal the specs inject (Registration#secrets): no
  # Redact pattern matches it, so only the gate's secrets list can catch it.
  SECRET = "owner-literal-7Qx9"
  # What the toy lets into its log: a fixed list, so an owner event type
  # added later is dropped (the gate's default).
  OUTPUTS = %w[turn_started turn_completed turn_canceled turn_failed generation_chunk tool_call_started answer_display
               toy_note].freeze

  class Projector
    attr_reader :seen

    # @param on_event [#call, nil] called with each input first (a spec's
    #   raise or hold)
    def initialize(on_event: nil)
      @on_event = on_event
      @seen = []
    end

    def event(event)
      @on_event&.call(event)
      @seen << event
      [event.transform_keys(&:to_sym)]
    end

    def turn_items(messages)
      messages.map { |m| { role: (m[:role] || m["role"]).to_s, content: (m[:content] || m["content"]).to_s } }
    end
  end

  class Fold
    ENDS = %w[turn_completed turn_canceled turn_failed].freeze

    attr_reader :applied

    def initialize
      @turns = {}
      @current = nil
      @loose = []
      @applied = 0
    end

    def apply(event)
      @applied += 1
      type = event[:type].to_s
      return if type == "turn_settled"

      @current = event[:turn_id] if type == "turn_started"
      (@current ? entry(@current)[:streamed] : @loose) << event.except(:event_seq)
      @current = nil if ENDS.include?(type)
    end

    def settle(turn_id, items)
      entry(turn_id)[:settled] = items
    end

    def turn(turn_id)
      found = @turns[turn_id]
      found && (found[:settled] || found[:streamed])
    end

    def items = @turns.keys.flat_map { |id| turn(id) } + @loose

    def state = { status: @current ? "running" : "idle", turns: @turns.size }

    private

    def entry(turn_id) = (@turns[turn_id] ||= { streamed: [], settled: nil })
  end

  module_function

  # @return [Samagotchi::Bridge::Audiences::Registration]
  def registration(name: "toy", viewers: -> { ["v1"] }, active: ->(_viewer) { true }, projector: -> { Projector.new },
                   holds_worker: true, interest: :all, outputs: OUTPUTS, secrets: -> { [SECRET] }, per_viewer: true,
                   persist: false)
    Samagotchi::Bridge::Audiences::Registration.new(
      name: name, version: 1, per_viewer: per_viewer, role: :toy, interest: interest, outputs: outputs, viewers: viewers,
      active: active, viewer_valid: ->(viewer) { viewer.match?(/\Av\d+\z/) }, projector: ->(_viewer) { projector.call },
      fold: -> { Fold.new }, secrets: secrets, persist: persist, holds_worker: holds_worker
    )
  end

  # A raw HTTP client of one audience route, over its own socket: the
  # stream's frames as they arrive (and their bytes), or a JSON answer.
  class Client
    include Samagotchi::Testing::Waiting

    Frame = Data.define(:id, :event, :data)

    attr_reader :status, :frames, :raw

    def initialize(port, secret)
      @port = port
      @secret = secret
      @frames = []
      @raw = +""
      @mutex = Mutex.new
      @closed = false
    end

    # @return [Array(Integer, Hash)] the status and the JSON body
    def get(path, headers: {})
      socket = request(path, headers)
      status_line = socket.gets
      length = 0
      while (line = socket.gets) && line != "\r\n"
        name, value = line.split(":", 2)
        length = value.to_i if name.downcase == "content-length"
      end
      body = length.positive? ? socket.read(length) : ""
      [status_line.split(" ")[1].to_i, body.empty? ? {} : JSON.parse(body)]
    ensure
      socket&.close
    end

    # Opens the stream and reads it on a thread. A refusal's JSON ends up
    # in #refusal.
    def stream(path, headers: {})
      @socket = request(path, headers)
      status_line = @socket.gets
      @status = status_line.to_s.split(" ")[1].to_i
      @reader = Thread.new { read_loop }
      self
    end

    def refusal
      wait_closed
      body = @raw[/\r\n\r\n(.*)\z/m, 1]
      body && !body.empty? ? JSON.parse(body) : nil
    end

    def wait_frames(count, timeout: 3)
      wait_for("#{count} frames", timeout: timeout, seen: -> { @frames.map(&:event) }) do
        @mutex.synchronize { @frames.size >= count }
      end
      @mutex.synchronize { @frames.dup }
    end

    def wait_closed(timeout: 3)
      wait_for("the stream to close", timeout: timeout) { closed? }
    end

    def closed? = @mutex.synchronize { @closed }

    def stop
      @socket&.close
      @reader&.join(0.5) # wait-ok: best effort, the reader is killed below if still alive
      @reader&.kill
    rescue IOError
      nil
    end

    private

    def request(path, headers)
      socket = TCPSocket.new("127.0.0.1", @port)
      extra = headers.map { |name, value| "#{name}: #{value}\r\n" }.join
      socket.write("GET #{path} HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Chi-Bridge: #{@secret}\r\n#{extra}Connection: close\r\n\r\n")
      socket
    end

    def read_loop
      frame = {}
      while (line = @socket.gets)
        @mutex.synchronize { @raw << line }
        line = line.chomp
        if line.empty?
          push(frame) if frame[:data]
          frame = {}
        elsif line.start_with?("id: ") then frame[:id] = line[4..]
        elsif line.start_with?("event: ") then frame[:event] = line[7..]
        elsif line.start_with?("data: ") then frame[:data] = JSON.parse(line[6..])
        end
      end
    rescue IOError, SystemCallError, JSON::ParserError
      nil
    ensure
      @mutex.synchronize { @closed = true }
    end

    def push(frame)
      @mutex.synchronize { @frames << Frame.new(id: frame[:id], event: frame[:event], data: frame[:data]) }
    end
  end
end
