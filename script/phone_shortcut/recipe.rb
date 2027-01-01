# frozen_string_literal: true

require_relative "builder"

module PhoneShortcut
  # The steps of docs/thin-clients.md, "iOS Shortcut recipe": change them together
  # (spec/script/phone_shortcut_spec.rb compares the two).
  module Recipe
    RETRY = %w[worker_timeout server_stopping].freeze
    WAITS = 10

    module_function

    # @param new_toolkit [String, nil] the toolkit New's session gets (nil: chi's default)
    # @param typed [Boolean] for a test at a desk: typed messages, and each spoken text also shown
    # @return [Hash] the file's property list
    def build(name, new_toolkit: nil, typed: false)
      b = Builder.new(name)
      say = ->(ref) { [b.speak(ref), (b.show(ref) if typed)] }
      message, key, answer = %w[message key answer].map { b.variable(_1) }
      from = ->(field) { b.key_of(answer, field) }

      given = b.asked_text("Address", placeholder: "https://chi.example.com", default: "https://",
                                      question: "Your chi web address, as you open it on the phone, without a path (https://…)")
      pasted = b.asked_text("Token", placeholder: "PASTE-THE-TOKEN-HERE", question: "Your chi web access token (the part of the link after token=)")
      b.comment("Change the address or the token in the two Text actions above. Everything below uses them.")
      chi = b.remove(given, '[\s/]+$', name: "chi address")
      token = b.remove(pasted, '\s+', name: "chi token")
      headers = { "Content-Type" => "application/json", "Authorization" => ["Bearer ", token] }

      hear = lambda do
        b.set("message", typed ? b.ask_for("Your message to chi") : b.dictate)
        # Only the digits: a phone set to a 12-hour clock may add " PM", and chi refuses a key with a space.
        b.set("key", b.remove(b.format_date(b.now, "yyyyMMddHHmmssSSS"), '\D+'))
      end
      # The worker hung or chi was stopping: the same request once more. The same key means it never runs twice.
      ask = lambda do |*url, more: {}|
        json = { "prompt" => message, "reply_for" => "voice", "request_id" => key, **more }
        request = -> { b.set("answer", b.post([chi, *url], headers: headers, json: json)) }
        request.call
        b.if_is(from["error"], *RETRY, &request)
      end

      b.menu({
        "Last" => lambda {
          hear.call
          ask.call("/api/sessions/last/ask")
        },
        "New" => lambda {
          hear.call
          ask.call("/api/sessions", more: { "toolkit" => new_toolkit }.compact)
        },
        "Pick" => lambda {
          session = pick(b, chi, headers)
          hear.call
          ask.call("/api/sessions/", session, "/ask")
        }
      })

      b.comment("Refused, also the second time: say why and stop.")
      b.if_any_value(from["error"]) do
        say.call(from["detail"])
        b.stop
      end

      b.comment("Where the message went (\"Sent to shop.\"), then the wait for the answer.")
      b.if_is(from["status"], "timeout") do
        b.if_any_value(from["text"]) { say.call(from["text"]) }
      end
      b.times(WAITS) do
        b.if_is(from["status"], "timeout") do
          b.set("answer", b.post([chi, "/api/sessions/", from["session_id"], "/wait"], headers: headers, json: { "token" => from["token"] }))
        end
      end

      b.comment("A wait that failed has no text, only a detail: say that instead of nothing.")
      b.if_any_value(from["text"], otherwise: -> { say.call(b.text("chi gave no answer. ", from["detail"])) }) { say.call(from["text"]) }
      b.to_h
    end

    # One of the recent sessions: its short id.
    def pick(b, chi, headers)
      recent = b.get([chi, "/api/sessions/summaries?limit=30&tests=0&delegates=0"], headers: headers)
      rows = b.each(recent) { b.text(b.key_of(b.repeat_item, "desc"), " • ", b.key_of(b.repeat_item, "short_id")) }
      # The id is the last part, also when a description holds a "•"; \s takes out what the split leaves.
      b.remove(b.last_item(b.split(b.choose(rows), "•")), '\s+')
    end
  end
end
