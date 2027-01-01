# frozen_string_literal: true

require "json"
require "webrick"

# An in-process provider server for provider specs. It replays the recorded
# fixtures in spec/fixtures/providers/<api> (openai by default; or any body a
# spec gives it) over real HTTP and records every request, so specs exercise
# the real Net::HTTP, SSE, retry and cancel code.
#
#   server = FakeProviderServer.start
#   server.enqueue("/v1/chat/completions", sse: FakeProviderServer.fixture("text_stream.sse"))
#   ... server.base_url => "http://127.0.0.1:PORT/v1"
#   server.requests.last.json["messages"]
#   server.stop
#
# A chat completion needs no fixture: server.answer("ok") (every request) or
# server.enqueue_chat("", tools: [["c1", "read", { path: "a.txt" }]]).
#
# Responses are queued per path and served in order; a path with an empty
# queue answers its `default` (see #default) or 404. WebMock buffers a real
# response body before read_body yields, so wrap examples that use this
# server in `FakeProviderServer.without_webmock`.
class FakeProviderServer
  # One directory per api (openai, llamacpp, ...).
  FIXTURES_ROOT = File.expand_path("../fixtures/providers", __dir__)

  Request = Struct.new(:method, :path, :headers, :body, :query_string, keyword_init: true) do
    def json
      JSON.parse(body.to_s)
    end

    def header(name)
      headers[name.to_s.downcase]
    end

    # A chat request's messages as text (a parts list's text parts), the
    # system prompt first.
    def message_text
      json["messages"].flat_map { |message| message["content"].is_a?(Array) ? message["content"].map { |part| part["text"] } : message["content"] }
                      .compact.join("\n\n")
    end

    # The names of the tools a chat request declares.
    def tool_names = Array(json["tools"]).map { |tool| tool.dig("function", "name") }
  end

  CHAT_PATH = "/v1/chat/completions"

  # A queued response: an HTTP status, headers, and either a plain body or
  # SSE chunks written one at a time (with an optional delay between them).
  # `hold:` keeps the stream open after the chunks until #release (cancel
  # specs); `drop:` closes the socket mid-stream without finishing it.
  Response = Struct.new(:status, :headers, :body, :chunks, :delay, :hold, :drop, keyword_init: true)

  def self.fixture_dir(api = "openai") = File.join(FIXTURES_ROOT, api.to_s)

  def self.fixture(name, api: "openai")
    File.binread(File.join(fixture_dir(api), name))
  end

  # The status recorded next to a JSON fixture (e.g. error_400.status).
  def self.fixture_status(name, api: "openai")
    File.read(File.join(fixture_dir(api), "#{File.basename(name, ".*")}.status")).to_i
  end

  # Split an SSE body into its events ("data: …\n\n"), the unit a server
  # flushes, so a stream can be replayed event by event.
  def self.sse_events(body)
    body.split(/(?<=\n\n)/)
  end

  # A chat completion's SSE events: +text+ (and +reasoning+) in one delta,
  # +tools+ ([[id, name, arguments], ...], arguments a Hash) in the next, then
  # the finish reason, +usage+ and the end. +finish_reason+ nil: only the
  # deltas (a stream to hold open or drop).
  def self.chat_events(text = nil, reasoning: nil, tools: [], usage: nil, finish_reason: tools.empty? ? "stop" : "tool_calls")
    calls = tools.each_with_index.map do |(id, name, arguments), index|
      { index: index, id: id, type: "function", function: { name: name, arguments: JSON.generate(arguments) } }
    end
    said = { role: "assistant", content: text, reasoning_content: reasoning }.compact
    events = [{ choices: [{ index: 0, delta: said }] }]
    events << { choices: [{ index: 0, delta: { tool_calls: calls } }] } unless calls.empty?
    events << { choices: [{ index: 0, delta: {}, finish_reason: finish_reason }], usage: usage }.compact if finish_reason
    events.map { |event| sse_event(JSON.generate(event)) } + (finish_reason ? [sse_event("[DONE]")] : [])
  end

  def self.sse_event(data) = "data: #{data}\n\n"

  def self.start
    new.tap(&:start)
  end

  # Real sockets under WebMock: disable it for the block when it is loaded.
  def self.without_webmock
    return yield unless defined?(WebMock)

    WebMock.disable!
    begin
      yield
    ensure
      WebMock.enable!
    end
  end

  attr_reader :port

  def initialize
    @mutex = Mutex.new
    @queues = Hash.new { |hash, key| hash[key] = [] }
    @defaults = {}
    @responders = {}
    @requests = []
    @released = Queue.new
    @holding = 0
  end

  def start
    ready = Queue.new
    @server = WEBrick::HTTPServer.new(
      BindAddress: "127.0.0.1", Port: 0,
      Logger: WEBrick::Log.new(File::NULL), AccessLog: [],
      StartCallback: -> { ready << true }
    )
    @port = @server.config[:Port]
    @server.mount_proc("/") { |req, res| handle(req, res) }
    @thread = Thread.new { @server.start }
    # The ready queue is fed inside the server's thread once the accept loop is
    # armed: a caller gets a server that accepts, not one that is still starting.
    SpecWaiting.pop!(ready, "the fake provider server to start")
    self
  end

  # WEBrick notices a shutdown on its next 2s select tick; don't wait for it.
  def stop
    release
    @server&.shutdown
    @thread&.join(0.2) || @thread&.kill
  end

  def root_url = "http://127.0.0.1:#{@port}"
  def base_url = "#{root_url}/v1"

  def requests
    @mutex.synchronize { @requests.dup }
  end

  # The chat completions asked for, in order.
  def chat_requests = requests.select { |request| request.path == CHAT_PATH }

  # Every chat completion without a queued response answers +text+
  # (.chat_events' options, #default's too: hold:, drop:).
  def answer(text, hold: false, drop: false, **) = default(CHAT_PATH, sse: self.class.chat_events(text, **), hold: hold, drop: drop)

  # Queue one chat completion (#answer's options).
  def enqueue_chat(text = nil, hold: false, drop: false, **) = enqueue(CHAT_PATH, sse: self.class.chat_events(text, **), hold: hold, drop: drop)

  # Queue one response for +path+.
  # @param sse [String, Enumerable<String>, nil] an SSE body (split into
  #   events) or its events (an Enumerator's are made as they are sent: a
  #   stream that goes on until the example says); sent chunked with
  #   Content-Type text/event-stream
  # @param json [String, Hash, nil] a JSON body
  def enqueue(path, status: 200, sse: nil, json: nil, body: nil, headers: {}, delay: nil, hold: false, drop: false)
    @mutex.synchronize { @queues[path] << build(status, sse, json, body, headers, delay, hold, drop) }
    self
  end

  # The response +path+ answers when its queue is empty.
  def default(path, status: 200, sse: nil, json: nil, body: nil, headers: {}, delay: nil, hold: false, drop: false)
    @mutex.synchronize { @defaults[path] = build(status, sse, json, body, headers, delay, hold, drop) }
    self
  end

  # Every request to +path+ with an empty queue is answered by the block:
  # the request → #enqueue's options (a server that looks at what it gets).
  def respond(path, &block)
    @mutex.synchronize { @responders[path] = block }
    self
  end

  # How many streams are held now (sent their chunks, waiting for #release).
  def holding = @mutex.synchronize { @holding }

  # Let held streams finish.
  def release
    holding.times { @released << true }
  end

  private

  def build(status, sse, json, body, headers, delay, hold, drop)
    chunks = nil
    if sse
      chunks = sse.is_a?(String) ? self.class.sse_events(sse) : sse
      headers = { "Content-Type" => "text/event-stream" }.merge(headers)
    elsif json
      body = json.is_a?(String) ? json : JSON.generate(json)
      headers = { "Content-Type" => "application/json" }.merge(headers)
    end
    Response.new(status: status, headers: headers, body: body.to_s, chunks: chunks, delay: delay, hold: hold, drop: drop)
  end

  def handle(req, res)
    request = record(req)
    response, responder = @mutex.synchronize { [@queues[req.path].shift || @defaults[req.path], @responders[req.path]] }
    response ||= answered(responder.call(request)) if responder
    unless response
      res.status = 404
      res["Content-Type"] = "application/json"
      res.body = JSON.generate(error: { message: "no fake response for #{req.path}" })
      return
    end

    res.status = response.status
    response.headers.each { |key, value| res[key] = value }
    if response.chunks
      res.chunked = true
      res.body = proc { |out| stream(out, response) }
    else
      res.body = response.body
    end
  end

  def stream(out, response)
    response.chunks.each_with_index do |chunk, index|
      sleep(response.delay) if response.delay && index.positive? # sleep-ok: the stream's delay between chunks
      out.write(chunk)
    end
    raise IOError, "dropped by the fake server" if response.drop
    return unless response.hold

    @mutex.synchronize { @holding += 1 }
    @released.pop
  end

  def record(req)
    headers = req.header.transform_values { |values| values.join(", ") }
    request = Request.new(method: req.request_method, path: req.path, headers: headers, body: req.body.to_s,
                          query_string: req.query_string)
    @mutex.synchronize { @requests << request }
    request
  end

  def answered(options)
    build(*{ status: 200, sse: nil, json: nil, body: nil, headers: {}, delay: nil, hold: false, drop: false }.merge(options).values)
  end
end
