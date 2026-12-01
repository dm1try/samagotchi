# frozen_string_literal: true

require_relative "client_id"

module Samagotchi
  # Who wrote a saved message, and what kind of line it is: the reads Steer's
  # wire code (headers, the forged-frame quoting) and every reader of a
  # history (a recap, the page's turns, the knowledge index) share. Pure
  # reads of one message hash, symbol or string keys alike; it writes
  # nothing and adds no bytes to the wire (Steer does).
  #
  # .of answers with one symbol: :owner (the session's owner typed it),
  # :participant (an invited participant), :chi (a line chi wrote in the
  # user's place: a note, a reminder, a `!cmd` line, KernelLoop's recovery),
  # :sender (another agent, a parent, chi send, a client chi doesn't know),
  # :plugin (a plugin's steer or send), :model or :tool; nil for a non-Hash.
  # Bundles read it through ctx.speaker; the message's keys stay chi's own.
  #
  # A message someone other than the session's owner wrote (a participant:
  # author "p:<id>", Web::Principal#author) carries author: and
  # author_name: (the name when it was written); its opening message also
  # carries participant_mode: (the rules when it was delivered). The
  # owner's messages carry none of these keys.
  module Speaker
    KIND = "steer"
    INPUT_KIND = "input"
    # KernelLoop's line asking a Qwen model to finish the tool call it left
    # open: a user line inside the running turn, the model's alone. No turn
    # opens with it (#turn_prompt?), and the page draws nothing for it, as it
    # showed nothing live. Its kind adds no header (Steer.header): its bytes go
    # out as before it had one.
    RECOVERY_KIND = "recovery"

    DELEGATE_REPORT = "delegate_report"
    # The source of a line from a client that is not a human's
    # (ClientId.human?) and not one chi names: automatic:<client id>.
    AUTOMATIC_SOURCE_PREFIX = "automatic:"

    # A participant's line's saved source (participant:<id>): never the user's,
    # and never one that cuts (Steer::CUT_SOURCES). Its header is the review
    # one, by its author.
    PARTICIPANT_SOURCE = "participant"
    # The owner's author, when one is written out; absent means the same.
    OWNER_AUTHOR = "owner"
    # A participant's author: this prefix, then its id (Grants'
    # grant id), "p:<id>" (#author_for, #participant_id).
    PARTICIPANT_PREFIX = "p:"
    # A participant's message's keys, which every message copy keeps.
    AUTHOR_KEYS = %i[author author_name participant_mode].freeze

    # The sources of a steer a person sent (a continue card's text, from the
    # user or a parent agent's chi answer), not a plugin's prod.
    PERSON_SOURCES = %w[user parent_agent].freeze

    # A steer's sources that are the owner's (Steer.header reads "" as the user).
    OWNER_STEER_SOURCES = ["", "user"].freeze
    # A steer's or an input's sources that are another sender's: a parent agent
    # and chi send by name, an agent, another session and an unknown client by
    # prefix.
    SENDER_SOURCES = %w[parent_agent chi_send].freeze
    SENDER_PREFIXES = [ClientId::AGENT_PREFIX, ClientId::SESSION_PREFIX, AUTOMATIC_SOURCE_PREFIX].freeze
    # A plugin's sends (ClientId's plugin row): an input's or an opener's source.
    PLUGIN_SEND = "plugin_send"

    module_function

    # Who wrote +message+ (the module comment's symbols); nil for a non-Hash.
    # A user message is a participant's by its author (any kind), or by a
    # participant source; else by its kind and source. A shell line and
    # /continue no's reason line are chi's only when they have no kind.
    # @return [Symbol, nil]
    def of(message)
      return nil unless message.is_a?(Hash)

      case field(message, :role).to_s
      when "user" then user_speaker(message)
      when "model", "assistant" then :model
      when "tool_response", "tool" then :tool
      else :chi
      end
    end

    def user_speaker(message)
      source = field(message, :source).to_s
      return :participant if participant_author?(field(message, :author))
      return :participant if source == PARTICIPANT_SOURCE || source.start_with?(ClientId::PARTICIPANT_PREFIX)

      case field(message, :kind).to_s
      when "" then chi_line?(message) ? :chi : sent_by(source)
      when INPUT_KIND then sent_by(source)
      when KIND then steered_by(source)
      else :chi
      end
    end

    # An input's or opener's speaker by its +source+: none is the owner's.
    def sent_by(source)
      return :owner if source.empty?
      return :plugin if source == PLUGIN_SEND

      :sender
    end

    # A steer's speaker by its +source+: an unknown one is a plugin's (its
    # bundle or hook label), as Steer.header reads it.
    def steered_by(source)
      return :owner if OWNER_STEER_SOURCES.include?(source)
      return :sender if SENDER_SOURCES.include?(source) || SENDER_PREFIXES.any? { |prefix| source.start_with?(prefix) }

      :plugin
    end

    # A kind-less user line chi wrote: a `!cmd` line, or /continue no's
    # reason line (an opening_id, no turn_id: TurnFlow#abort_continue!).
    def chi_line?(message)
      shell_line?(message) || (field(message, :opening_id).is_a?(String) && field(message, :turn_id).nil?)
    end

    # Whether +author+ (an origin's or a message's) is someone other than
    # the owner. Any author but none or "owner" is: an author only narrows.
    def participant_author?(author)
      !author.nil? && !author.to_s.empty? && author.to_s != OWNER_AUTHOR
    end

    # A user message a participant wrote.
    def participant_message?(message)
      message.is_a?(Hash) && (message[:role] || message["role"]).to_s == "user" &&
        participant_author?(message[:author] || message["author"])
    end

    # Who wrote the turn +messages+[+index+] belongs to: a user message's
    # own author; an assistant, tool or system message's is its turn's, the
    # nearest turn-opening message before it (#turn_prompt?). nil for the
    # owner (and before any turn).
    def author_at(messages, index)
      list = Array(messages)
      message = list[index]
      return nil unless message.is_a?(Hash)

      own = message[:author] || message["author"]
      return sender_author(own) if (message[:role] || message["role"]).to_s == "user"

      opener = list[0...index].rindex { |m| turn_prompt?(m) }
      opener ? sender_author(list[opener][:author] || list[opener]["author"]) : nil
    end

    # +author+ when it is a participant's, else nil (the owner).
    def sender_author(author) = participant_author?(author) ? author.to_s : nil

    # The author a participant's turns and messages carry: "p:<id>".
    def author_for(participant_id) = "#{PARTICIPANT_PREFIX}#{participant_id}"

    # The participant id in +author+ ("p:<id>" → "<id>"); a string without
    # the prefix as it is ("" for nil).
    def participant_id(author) = author.to_s.delete_prefix(PARTICIPANT_PREFIX)

    def steer?(message)
      (message[:kind] || message["kind"]).to_s == KIND
    end

    # A steer a person sent: what a recap and a side question keep.
    def person?(message)
      steer?(message) && PERSON_SOURCES.include?((message[:source] || message["source"]).to_s)
    end

    # A user message that is a prompt or the user's steering, not a steer:
    # what "the last prompt" and "user turns" count.
    def prompt?(message)
      message.is_a?(Hash) && (message[:role] || message["role"]).to_s == "user" && !steer?(message)
    end

    # KernelLoop's recovery line (RECOVERY_KIND).
    def recovery?(message)
      message.is_a?(Hash) && (message[:kind] || message["kind"]).to_s == RECOVERY_KIND
    end

    # The user's lines merged into a running turn (Steer::Merge#messages).
    def input?(message)
      message.is_a?(Hash) && (message[:kind] || message["kind"]).to_s == INPUT_KIND
    end

    # A prompt that started a turn: not a steer, not input merged into a
    # running turn, except the input a turn with no prompt starts with (a
    # wake turn's delegate report, marked turn_start); also the context note
    # a context wake turn starts with (role system, marked turn_start). What
    # the turns a page shows count.
    def turn_prompt?(message)
      return false unless message.is_a?(Hash)

      start = (message[:turn_start] || message["turn_start"]) == true
      return start if (message[:role] || message["role"]).to_s == "system"

      prompt?(message) && !recovery?(message) && (!input?(message) || start)
    end

    # A stored `!shell` line: "!(cmd)\n<output>", no turn id. A user message,
    # so #turn_prompt? takes it; no turn ran.
    def shell_line?(message)
      return false unless message.is_a?(Hash)

      content = message[:content] || message["content"]
      (message[:turn_id] || message["turn_id"]).nil? && content.is_a?(String) && content.start_with?("!(")
    end

    # A turn's opening as the page draws it (TURN_PROMPT, bubbles.js): a prompt
    # or a wake turn's note or report, not a `!shell` line. What the recap, the
    # cards' count and "a later turn" go by. #turn_prompt? stays what bounds a
    # turn's slice, where a `!shell` line ends one.
    def turn_opening?(message)
      turn_prompt?(message) && !shell_line?(message)
    end

    # An opening's stamp: its turn_id (a prompt's, a wake note's), else its
    # own opening_id (/continue no's reason line); nil for neither (a line
    # an older chi wrote). Where a card (Bridge::CardPlaces) and the recap
    # (RecapPlace) sit.
    # @return [String, nil]
    def opening_stamp(message)
      id = message[:turn_id] || message["turn_id"] || message[:opening_id] || message["opening_id"]
      id.is_a?(String) && !id.empty? ? id : nil
    end

    # The senders whose openings chi web draws as an agent's item (closed,
    # like a delegate report): an agent's chi send and another session's
    # question.
    AGENT_SENDER_PREFIXES = [ClientId::AGENT_PREFIX, ClientId::SESSION_PREFIX].freeze

    # Whether an agent wrote a turn's opening, by its saved +source+ (a
    # visitor's, Steer::OPENER_HEADERS) or its +client_id+ (the driver's,
    # saved with no source). Beside .of, which reads the driver's opening as
    # :owner (its readers keep the driver's turns as the owner's).
    def agent_sender?(source:, client_id:)
      [source, client_id].any? { |id| AGENT_SENDER_PREFIXES.any? { |prefix| id.to_s.start_with?(prefix) } }
    end

    # A turn's opening (#turn_opening?, never a line merged into a running
    # turn) an agent wrote (#agent_sender?).
    def agent_opening?(message)
      turn_opening?(message) && !input?(message) &&
        agent_sender?(source: field(message, :source), client_id: field(message, :client_id))
    end

    # +message+'s +key+, a symbol or a string key.
    def field(message, key) = message[key] || message[key.to_s]

    private_class_method :user_speaker, :sent_by, :steered_by, :chi_line?, :field
  end
end
