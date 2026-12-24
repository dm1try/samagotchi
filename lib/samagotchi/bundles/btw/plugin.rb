# frozen_string_literal: true

# The btw bundle (docs/bundles.md, The btw bundle): /btw <question> asks the
# session's model a side question about the conversation. The answer shows
# as a card in every UI and goes nowhere else: the conversation, the saved
# session and the model's next turn never see it. The card's "Keep as
# session" (/btw keep <id>) turns it into a child session that starts from
# the conversation, the question and the answer.
#
# chi web's "Ask aside" button on an answer (the manifest's
# message_actions:) sends /btw about <turn id>, a newline, the question: the
# conversation is then read only up to that answer.
#
# Settings (config.yml, bundles: btw:): max_tokens (the answer's limit,
# default 1024) and timeout (seconds, default 120).
require "securerandom"

class Plugin
  SYSTEM = "Answer the user's question about the conversation below, briefly. The user asks it on the side: " \
           "don't continue the conversation's task, and don't say what you would do next."
  # How many answers /btw keep can still fork: the last ones, for the
  # worker's life.
  KEPT = 10
  TITLE_CHARS = 72
  EARLIER = "(About the conversation before the running turn.)"
  # The button's form: a full id and a newline, so a typed "/btw about
  # caching, why?" stays the question it is.
  ABOUT = /\Aabout (\h{8}-\h{4}-\h{4}-\h{4}-\h{12})\n(.+)\z/m
  ABOUT_PROMPT = "The question is about the last answer above."
  # A saved answer's thoughts, inline in a raw one, end with one of these.
  THOUGHTS = %r{\A.*(?:</think>|<channel\|>)}m

  def initialize(settings = {})
    @max_tokens = positive(settings["max_tokens"])
    @timeout = positive(settings["timeout"]) || 120
    @answers = {}
    @mutex = Mutex.new
  end

  def register(chi)
    chi.command "/btw", "ask a side question about this conversation; /btw keep <id> makes an answer a session",
                anytime: true do |args, ctx|
      if (keep = args[/\Akeep\s+(\S+)\z/, 1])
        keep(keep, ctx)
      elsif args.empty?
        "usage: /btw <question> — a side answer about this conversation, as a card; nothing is saved"
      elsif (about = args.match(ABOUT))
        ask(about[2].strip, ctx, turn: about[1])
      else
        ask(args, ctx)
      end
    end
  end

  private

  # A card at once, then the same card with the answer. With +turn+ (the
  # button) the question is about that turn's answer: the card names it, and
  # has the whole question when its title cuts it, since no message shows it.
  def ask(question, ctx, turn: nil)
    id = SecureRandom.hex(4)
    card_id = "btw-#{id}"
    title = "btw: #{cut(question)}"
    messages = turn ? ctx.messages(through: turn) : ctx.messages
    head = turn ? "#{whole(question)}About: “#{first_line(messages)}”\n\n" : ""
    about = ctx.messages_partial? && !turn ? "\n\n#{EARLIER}" : ""
    ctx.card(id: card_id, title: title, body: "#{head}thinking…#{about}")
    answer = begin
      ctx.ask_model(messages: messages, prompt: turn ? "#{ABOUT_PROMPT}\n\n#{question}" : question, system: SYSTEM, timeout: @timeout, max_tokens: @max_tokens)
    rescue Samagotchi::Plugin::ModelError => e
      ctx.card(id: card_id, title: title, body: "#{head}No answer: #{e.message}", level: :warn)
      return nil
    end
    answer = "(the model gave no answer)" if answer.strip.empty?
    body = "#{head}#{answer}#{about}"
    remember(id, messages: turn ? nil : messages, turn: turn, question: question, answer: answer, card_id: card_id, title: title, body: body)
    ctx.card(id: card_id, title: title, body: body,
             actions: [{ label: "Keep as session", command: "/btw keep #{id}" }])
    nil
  end

  # A child session from the conversation the answer was about, plus the
  # question and the answer. A button's reads the conversation again, so
  # what the user hid since stays out.
  def keep(id, ctx)
    entry = @mutex.synchronize { @answers[id] }
    return "btw keep #{id}: expired (answers are kept for the last #{KEPT} questions, while this session's worker runs)" unless entry
    return "btw keep #{id}: already kept as session #{entry[:child]}" if entry[:child]

    messages = entry[:turn] ? ctx.messages(through: entry[:turn]) : entry[:messages]
    seed = messages + [{ role: "user", content: entry[:question] }, { role: "model", content: entry[:answer] }]
    child = ctx.sessions.fork(messages: seed, title: "btw: #{entry[:question]}")
    @mutex.synchronize { entry[:child] = child }
    # The answer's card loses its action: it is kept.
    ctx.card(id: entry[:card_id], title: entry[:title], body: entry[:body])
    ctx.card(title: "kept as #{child[0, 8]}",
             body: "A session with this conversation, the question and the answer: `chi --attach #{child}`, " \
                   "or pick it in the web (↳ under this session).")
    nil
  rescue Samagotchi::Plugin::Sessions::Error => e
    "btw keep #{id}: #{e.message}"
  end

  def remember(id, **entry)
    @mutex.synchronize do
      @answers[id] = entry
      @answers.delete(@answers.keys.first) while @answers.size > KEPT
    end
  end

  # The question in full, when the title shows only its start.
  def whole(question) = cut(question) == question ? "" : "#{question}\n\n"

  # The start of the last answer in +messages+, its Markdown marks out.
  def first_line(messages)
    answer = messages.reverse.find { |m| %w[model assistant].include?(m[:role].to_s) && !m[:content].to_s.sub(THOUGHTS, "").strip.empty? }
    text = answer ? answer[:content].to_s.sub(THOUGHTS, "") : ""
    cut(text.strip.lines.first.to_s.sub(/\A[#>*\-\s]+/, "").gsub(/\*\*|`/, ""))
  end

  def cut(text)
    line = text.gsub(/\s+/, " ").strip
    line.length > TITLE_CHARS ? "#{line[0, TITLE_CHARS - 1]}…" : line
  end

  def positive(value)
    number = Integer(value.to_s, exception: false)
    number&.positive? ? number : nil
  end
end
