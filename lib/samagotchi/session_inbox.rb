# frozen_string_literal: true

require "fileutils"
require "json"
require "time"
require "securerandom"
require "digest"
require_relative "atomic_file"
require_relative "context_note"
require_relative "delivery"
require_relative "log"
require_relative "session"
require_relative "steer"
require_relative "turn_origin"

module Samagotchi
  # Loaded on first use (any turn's input, a Verify or a Revise turn's
  # anchor): keeps the bundle test kit's load budget
  # (spec/samagotchi/testing/sandbox_spec.rb).
  autoload :TurnAnchors, File.expand_path("turn_anchors", __dir__)
  autoload :VerifyAnchor, File.expand_path("verify_anchor", __dir__)
  # The one delivery path (session_inbox_delivery.rb), loaded on first use:
  # the bundle test kit's load budget stays as it was.
  autoload :InboxDelivery, File.expand_path("session_inbox_delivery", __dir__)
  autoload :KnownInput, File.expand_path("known_input", __dir__)

  # A session directory's file inbox and outbox (see SessionManager for the
  # layout): input/ holds one JSON file per queued turn, notes/ the context
  # notes a worker adds between turns, output/ one text file per reply,
  # children/ the rings of delegate children that have news (ChildReports).
  # Writers are any process (the web, chi send, chi note, send_note); the
  # worker claims input and notes by renaming them to *.processing.
  module SessionInbox
    INPUT_DIR  = "input"
    # Context notes live apart from input/, so nothing that reads input/
    # (the mid-turn drain, the idle-exit hold, the Waker) ever sees one.
    NOTES_DIR  = "notes"
    NOTE_MAX_BYTES = 16 * 1024
    OUTPUT_DIR = "output"
    # A delegate child's doorbell: "look at me", not the report itself.
    CHILDREN_DIR = "children"
    # Input-file format this worker reads (JSON with the sender's ids and
    # images: refs), advertised in the Bridge sidecar so a chi from before
    # it (one that wrote plain .txt to a worker not advertising 2, or held
    # images back below 3) writes what this one reads.
    INPUT_FORMAT = 3

    # A note (or a `chi send` message) that can't go in: empty, or over
    # NOTE_MAX_BYTES.
    class NoteRejected < ArgumentError; end

    # Queue a turn's input file: JSON with the prompt and the sender's ids.
    # +delivery+ is only written when it is "queue": a step-boundary
    # message is the default an older worker assumes, and a cut is done by
    # the sender (the Bridge) at once, not by the file.
    # @param client_id [String, nil] the sending UI
    # @param enqueued_id [String, nil] the id its ACK / :turn_enqueued carry
    # @param delivery [String, nil] the wire value: "next_step" (default),
    #   "cut" or "queue"
    # @param images [Array<Hash>] image refs ({file:, name:}) in the
    #   session's images/
    # @param author [String, nil] who wrote the message when it isn't the
    #   session's owner (Web::Principal#author); nil, the owner's, is never
    #   written, so an owner's file is as it always was
    # @param anchors [TurnAnchors, Hash, nil] a Verify turn's claim, a Revise
    #   turn's draft (TurnAnchors#to_file's keys; none: none written)
    # @param retried [Boolean] its worker crashed on it already (.put_back)
    # @param now [Time] the time the file is named by (a spec's clock)
    # @return [String, false] the input file's path, or false
    def self.write_input(session_dir, prompt:, client_id: nil, enqueued_id: nil, no_interrupt: false, images: [],
                         delivery: nil, author: nil, anchors: nil, retried: false, now: Time.now)
      images = Array(images)
      input_dir = File.join(session_dir, INPUT_DIR)
      FileUtils.mkdir_p(input_dir)

      path = File.join(input_dir, "#{now.strftime("%Y%m%d%H%M%S%9N")}.json")
      record = { "prompt" => prompt.to_s, "client_id" => client_id, "enqueued_id" => enqueued_id,
                 "no_interrupt" => (no_interrupt ? true : nil),
                 "delivery" => (Delivery.queue?(delivery) ? Delivery::QUEUE : nil),
                 "images" => (images.empty? ? nil : images.map { |image| image.transform_keys(&:to_s) }),
                 "author" => author, RETRIED => (retried ? true : nil) }.compact
      record.merge!(TurnAnchors.from(anchors).to_file) if anchors
      AtomicFile.write(path, JSON.generate(record))
      path
    rescue StandardError
      false
    end

    # Take back a file a delivery wrote (an input, a note) once it read
    # the session as being deleted (WakePolicy's :deleting, or gone) after
    # its write: the delete took the lock between its check and its write.
    # @return [Boolean] true when nobody has it: removed now, or gone with
    #   the session (its folder, if the write made it again, is removed when
    #   empty); false when a worker claimed it meanwhile (renamed to
    #   .processing: the delete gave up and the file is delivered after all)
    def self.withdraw(path, session_id, state_dir:)
      removed = begin
        File.delete(path)
        true
      rescue Errno::ENOENT
        false
      end
      return removed if Session.exist?(session_id, state_dir: state_dir)

      remove_left_folder(File.dirname(path), session_id, state_dir)
      true
    end

    # A gone session's folder that a late write made again (mkdir_p),
    # inbox folder first, both only while empty.
    def self.remove_left_folder(inbox_dir, session_id, state_dir)
      [inbox_dir, Session.session_dir(session_id, state_dir: state_dir)].each { |dir| Dir.rmdir(dir) }
    rescue SystemCallError
      nil
    end
    private_class_method :remove_left_folder

    # Queue a context note for a session: background text its worker adds
    # to the conversation between turns. It never starts a turn.
    # @param source [String] where it came from ("cli", "slack", "session")
    # @param from_session [String, nil] the sending session, for a peer's note
    # @param objectives [Hash, nil] an objectives note's payload
    #   (Objectives::List#to_payload)
    # @param carried [Hash, nil] a continue's note's data (ContextNote::KEYS)
    # @param now [Time] the time the file is named and stamped by (a spec's clock)
    # @return [String] the note file's path
    # @raise [NoteRejected] for an empty note or one over 16 KiB (never cut)
    # @raise [Session::NotFound] for a session that is gone: no file and no
    #   folder (deleted since the writer resolved it), which a note would
    #   otherwise bring back as a stray folder (as Session#save skips one)
    def self.write_note(session_id, text:, source: "cli", from_session: nil, from_cwd: nil, state_dir: nil,
                        objectives: nil, carried: nil, now: Time.now)
      body = checked_text(text)
      sd = state_dir || Session.default_state_dir
      session_dir = Session.session_dir(session_id, state_dir: sd)
      raise Session::NotFound, session_id unless Dir.exist?(session_dir) || Session.exist?(session_id, state_dir: sd)

      notes_dir = File.join(session_dir, NOTES_DIR)
      FileUtils.mkdir_p(notes_dir)

      # The random part keeps two writers in one nanosecond apart; the
      # timestamp keeps the names in arrival order.
      name = "#{now.strftime("%Y%m%d%H%M%S%9N")}-#{SecureRandom.hex(3)}.json"
      path = File.join(notes_dir, name)
      record = { "text" => body, "source" => source.to_s, "from_session" => from_session,
                 "from_cwd" => from_cwd, "created_at" => now.iso8601, "objectives" => objectives, "carried" => carried }.compact
      AtomicFile.write(path, JSON.generate(record))
      path
    end

    # The same empty and 16 KiB checks for a note and a sent message.
    # @param noun [String] what the errors call the text
    # @return [String] the stripped text
    # @raise [NoteRejected]
    def self.checked_text(text, noun: "note")
      body = text.to_s.strip
      raise NoteRejected, "the #{noun} is empty" if body.empty?
      if body.bytesize > NOTE_MAX_BYTES
        raise NoteRejected, "the #{noun} is #{body.bytesize} bytes; the limit is 16 KiB (#{NOTE_MAX_BYTES} bytes)"
      end

      body
    end

    # Queued notes, oldest first, plus any a crashed worker claimed and left
    # (the absorber skips a note id the conversation already holds).
    def self.find_new_note_files(session_dir)
      notes_dir = File.join(session_dir, NOTES_DIR)
      return [] unless Dir.exist?(notes_dir)

      Dir.glob(File.join(notes_dir, "*.{json,json.processing}")).sort_by { |p| File.basename(p) }
    end

    # @return [String, nil] the claimed path, or nil when another claimed it
    def self.claim_note_file(note_file)
      return note_file if note_file.end_with?(".processing")

      claim_input_file(note_file)
    end

    # @return [Hash, nil] {note_id:, text:, source:, from_session:, from_cwd:,
    #   created_at:}, with a continue's carried:, with an objectives note's objectives: and its header:
    #   (ContextNote.message takes them), or nil for a file that holds no
    #   usable note
    def self.read_note(note_file)
      data = JSON.parse(File.read(note_file).force_encoding(Encoding::UTF_8))
      text = data["text"].to_s.strip
      return nil if text.empty?

      note = { note_id: File.basename(note_file).sub(/\.json(\.processing)?\z/, ""), text: text,
               source: data["source"].to_s.empty? ? "cli" : data["source"].to_s,
               from_session: data["from_session"], from_cwd: data["from_cwd"], created_at: data["created_at"] }
      note[:carried] = data["carried"] if data["carried"].is_a?(Hash)
      return note unless data["objectives"].is_a?(Hash)

      note.merge(objectives: data["objectives"], header: ContextNote::OBJECTIVES_HEADER)
    rescue JSON::ParserError, SystemCallError, NoMethodError, TypeError
      nil
    end

    # Ring a parent: a file naming the child and why. The caller makes sure
    # the parent's session exists (no orphan dir for a deleted one).
    # @param why [String] "turn_end", "question" or "crash"
    # @return [String] the ring file's path
    def self.write_ring(session_dir, child_id:, why:)
      dir = File.join(session_dir, CHILDREN_DIR)
      FileUtils.mkdir_p(dir)
      path = File.join(dir, "#{Time.now.strftime("%Y%m%d%H%M%S%9N")}-#{child_id.to_s[0, 8]}.json")
      AtomicFile.write(path, JSON.generate({ "child_id" => child_id, "why" => why, "at" => Time.now.iso8601(3) }))
      path
    end

    # The rings waiting, oldest first.
    def self.find_ring_files(session_dir)
      dir = File.join(session_dir, CHILDREN_DIR)
      return [] unless Dir.exist?(dir)

      Dir.glob(File.join(dir, "*.json")).sort_by { |p| File.basename(p) }
    end

    # @return [Hash, nil] {child_id:, why:, at:}, nil for a file that holds none
    def self.read_ring(ring_file)
      data = JSON.parse(File.read(ring_file).force_encoding(Encoding::UTF_8))
      return nil unless data.is_a?(Hash) && !data["child_id"].to_s.empty?

      { child_id: data["child_id"].to_s, why: data["why"].to_s, at: data["at"] }
    rescue JSON::ParserError, SystemCallError
      nil
    end

    # A turn's reply: output/<timestamp>.txt, or
    # output/<timestamp>-<enqueued_id>.txt for a turn that ran an input
    # with an id, so a wait for that input's turn (ReplyWait's turn:) finds
    # its own reply. The names still sort by time ("-" sorts before ".",
    # so an id'd name and a bare one of the same timestamp keep order);
    # every reader globs *.txt.
    # @param enqueued_id [String, nil] the turn's input id (LastTurn#enqueued_id)
    # @param now [Time] the time the file is named by (a spec's clock)
    def self.write_output(session_dir, response, enqueued_id: nil, now: Time.now)
      output_dir = File.join(session_dir, OUTPUT_DIR)
      FileUtils.mkdir_p(output_dir)
      timestamp = now.strftime("%Y%m%d%H%M%S%9N")
      AtomicFile.write(File.join(output_dir, "#{output_name(timestamp, enqueued_id)}.txt"), response.to_s)
    end

    # An id that is safe in a file name (a Bridge's or deliver_turn's
    # uuid); anything else leaves the name bare.
    ENQUEUED_ID_NAME = /\A[A-Za-z0-9_-]{1,64}\z/
    ENQUEUED_ID_UUID = /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/i

    def self.new_enqueued_id = SecureRandom.uuid

    # The enqueued id a client's own key names (an ask's request_id): the
    # same key always gives the same id, shaped as a UUID v5 (SHA-256's
    # first 128 bits, the version and variant bits set), so a Bridge keeps
    # it (ENQUEUED_ID_UUID) and dedupes a retry.
    # @param key [String]
    # @return [String]
    def self.enqueued_id_for(key)
      bytes = Digest::SHA256.digest(key.to_s).bytes.first(16)
      bytes[6] = (bytes[6] & 0x0f) | 0x50
      bytes[8] = (bytes[8] & 0x3f) | 0x80
      hex = bytes.pack("C*").unpack1("H*")
      "#{hex[0, 8]}-#{hex[8, 4]}-#{hex[12, 4]}-#{hex[16, 4]}-#{hex[20, 12]}"
    end

    def self.valid_enqueued_id?(id) = id.is_a?(String) && ENQUEUED_ID_UUID.match?(id)

    def self.output_name(timestamp, enqueued_id)
      id = enqueued_id.to_s
      ENQUEUED_ID_NAME.match?(id) ? "#{timestamp}-#{id}" : timestamp
    end
    private_class_method :output_name

    # @return [String, nil] the reply filename of the turn that ran the
    #   input +enqueued_id+, or nil while it has none
    def self.reply_for(session_dir, enqueued_id)
      dir = File.join(session_dir, OUTPUT_DIR)
      id = enqueued_id.to_s
      return nil if id.empty? || !Dir.exist?(dir)

      suffix = "-#{id}.txt"
      Dir.children(dir).select { |f| f.end_with?(suffix) }.max
    end

    # Whether a new session's first prompt, which has no input file, still
    # waits to run. spawn_session hands it over in last_prompt, but
    # last_prompt also records every later turn's prompt (and mark_error's
    # reason), so only a session with no conversation yet has one pending; a
    # resumed session must not replay its last turn. A context note may have
    # come before the first prompt ran.
    # @param session [Session]
    def self.initial_prompt_pending?(session)
      session.messages.all? { |m| ContextNote.note?(m) } && !session.last_prompt.to_s.strip.empty?
    end

    # Evidence that a prior worker took this input: a saved or interrupted
    # turn, its reply, a mid-turn merge record or KnownInput's own. A
    # restarted worker's in-memory id ledger cannot cover these deliveries.
    # Not a command that was dropped before it ran.
    def self.input_taken?(session_dir, session, enqueued_id)
      id = enqueued_id.to_s
      return false if id.empty?
      return true if session && [session.last_turn&.enqueued_id, session.interrupted_turn&.enqueued_id].include?(id)
      return true if reply_for(session_dir, id)

      require_relative "turn_checkpoint"
      settled = TurnCheckpoint.settled_turn(session_dir, id)
      return !KnownInput.dropped_command?(settled) if settled

      !merged_into(session_dir, id).nil? || !KnownInput.record(session_dir, id).nil?
    end

    # The output files' text, oldest first; with +since_time+ only files
    # modified after it.
    def self.read_outputs(session_dir, since_time: nil)
      output_path = File.join(session_dir, OUTPUT_DIR)
      return [] unless Dir.exist?(output_path)

      Dir.glob(File.join(output_path, "*.txt")).sort.filter_map do |f|
        File.read(f).force_encoding(Encoding::UTF_8) if since_time.nil? || File.mtime(f) > since_time
      end
    end

    def self.find_new_input_files(session_dir)
      input_dir = File.join(session_dir, INPUT_DIR)
      return [] unless Dir.exist?(input_dir)

      Dir.glob(File.join(input_dir, "*.json"))
    end

    # A claimed input file as read: its +prompt+, +origin+ (a TurnOrigin
    # from the file's client_id, enqueued_id and author; nil when it names
    # no sender), whether its turn runs with the raised iteration limit
    # (+no_interrupt+, --no-interrupt), its +images+ ({file:, name:} refs),
    # and its +delivery+ ("queue" or nil; a file without the key is one an
    # older chi wrote, so nil), and its +anchors+ (TurnAnchors, nil when it
    # names none: TurnAnchors loads on first use, not with UNREADABLE_INPUT).
    Input = Data.define(:prompt, :origin, :no_interrupt, :images, :delivery, :anchors) do
      def initialize(prompt:, origin: nil, no_interrupt: false, images: [], delivery: nil, anchors: nil)
        anchors &&= TurnAnchors.from(anchors)
        super(prompt:, origin: TurnOrigin.of(origin), no_interrupt:, images:, delivery:, anchors: anchors && anchors.empty? ? nil : anchors)
      end
    end
    # A file that doesn't parse, or isn't a JSON object: no prompt.
    UNREADABLE_INPUT = Input.new(prompt: nil)

    # @return [Input] a claimed input file's contents; UNREADABLE_INPUT for
    #   one that isn't a JSON object
    def self.read_input(claimed_file)
      data = JSON.parse(File.read(claimed_file).force_encoding(Encoding::UTF_8))
      return UNREADABLE_INPUT unless data.is_a?(Hash)

      # author: only a file that names one (an owner's names none).
      origin = TurnOrigin.from(data.slice("client_id", "enqueued_id", "author"))
      images = Array(data["images"]).select { |image| image.is_a?(Hash) }.map { |image| image.transform_keys(&:to_sym) }
      Input.new(prompt: data["prompt"].to_s, origin: origin, no_interrupt: data["no_interrupt"] == true,
                images: images, delivery: Delivery.queue?(data["delivery"]) ? Delivery::QUEUE : nil, anchors: data)
    rescue JSON::ParserError
      UNREADABLE_INPUT
    end

    # The messages that wait in input/ (unclaimed), oldest first, each as a
    # Bridge snapshot's `queued` entry with no empty keys. It only reads:
    # nothing is claimed, renamed or deleted. Left out: a file that went
    # meanwhile, one that doesn't parse, one with no id or no prompt.
    # @return [Array<Hash>] {enqueued_id:, client_id:, prompt:, images:,
    #   author:, delivery:}
    def self.waiting_inputs(session_dir)
      find_new_input_files(session_dir).sort.filter_map do |file|
        input = read_input(file)
        origin = input.origin
        next if origin.enqueued_id.to_s.empty? || input.prompt.to_s.strip.empty?

        { enqueued_id: origin.enqueued_id, client_id: origin.client_id, prompt: input.prompt,
          images: (input.images unless input.images.empty?), author: origin.author, delivery: input.delivery }.compact
      rescue SystemCallError
        next
      end
    end

    # Whether a mid-turn drain leaves this unclaimed input file for a turn
    # of its own instead of merging it at a step boundary: a queued message
    # (`delivery: queue`), an image message (steering merges text only), or
    # one whose author isn't the running turn's: a participant's goes into
    # their own running turn only, never another author's, and nobody's
    # goes into a participant's but theirs (D6; the Bridge queues it, and
    # this is the worker's own layer). +running_author+: the running turn's
    # participant author (TurnOrigin#participant_author), nil for the
    # owner's.
    # The drain skips such a file without stopping at it, so a later text
    # line still merges; the drain's file filter reads this one predicate,
    # so what a boundary leaves changes in one place.
    def self.waits_for_turn_end?(input_file, running_author: nil)
      data = JSON.parse(File.read(input_file).force_encoding(Encoding::UTF_8))
      data.is_a?(Hash) && turn_end_data?(data, running_author: running_author)
    rescue JSON::ParserError, SystemCallError
      false
    end

    # Whether an unclaimed input file may be a participant's (it names a
    # participant author): what the worker holds while the owner's Continue
    # offer stands (Worker#run_input_files). An unreadable file counts:
    # holding it costs nothing (it runs no turn), running it unread could.
    def self.participant_input?(input_file)
      data = JSON.parse(File.read(input_file).force_encoding(Encoding::UTF_8))
      !data.is_a?(Hash) || Speaker.participant_author?(data["author"])
    rescue JSON::ParserError, SystemCallError
      true
    end

    # A parsed input file's #waits_for_turn_end?. A Verify or a Revise turn
    # waits too: merged into a running turn as a steer, its anchor would be
    # lost. Without +running_author+ (the owner's turn, or none named) a
    # participant's file waits, as before.
    def self.turn_end_data?(data, running_author: nil)
      return true if Array(data["images"]).any? || Delivery.queue?(data["delivery"]) || TurnAnchors.named_in?(data)
      # Another session's question (ask_session) is a turn of its own, and so
      # are the owner's words a session passed on (forward): merged, they
      # would read as a line typed here.
      return true if ClientId.session?(data["client_id"]) || ClientId.forward?(data["client_id"])

      author = Speaker.sender_author(data["author"])
      running_author ? author != running_author : Speaker.participant_author?(data["author"])
    end

    # Whether a message waits that a running turn's next boundary merges and
    # that a person (or chi send, or a delegating parent) sent: an unclaimed
    # input file not held for the turn's end (#turn_end_data?), with a
    # prompt, from a sender that may cut (Steer.cuts?). A running task_wait
    # ends on it (Worker#input_waiting?). It only peeks: nothing is claimed;
    # a file the drain or a dequeue claims meanwhile (ENOENT) or one that
    # doesn't parse is skipped.
    # In a participant's turn (+running_author+) only their own message
    # counts. With +person+ only a person's does (ClientId.human?), not an
    # agent's or a delegating parent's.
    def self.steer_waiting?(session_dir, running_author: nil, person: false)
      find_new_input_files(session_dir).any? do |file|
        data = JSON.parse(File.read(file).force_encoding(Encoding::UTF_8))
        data.is_a?(Hash) && !turn_end_data?(data, running_author: running_author) && !data["prompt"].to_s.strip.empty? &&
          (running_author || Steer.cuts?(Steer.source_for_client(data["client_id"]))) &&
          (!person || ClientId.human?(data["client_id"]))
      rescue JSON::ParserError, SystemCallError
        false
      end
    end

    # How the unclaimed input file carrying +enqueued_id+ waits: :turn_end
    # (a queue or an image message: it runs as a turn of its own, never
    # merged, #waits_for_turn_end?), :merges (a running turn's drain may
    # take it as a steer), or nil when none waits.
    # @return [Symbol, nil]
    def self.waiting_input(session_dir, enqueued_id)
      data = waiting_input_data(session_dir, enqueued_id) or return nil
      turn_end_data?(data) ? :turn_end : :merges
    end

    # The unclaimed input file carrying +enqueued_id+, as parsed; nil when
    # none waits.
    # @return [Hash, nil]
    def self.waiting_input_data(session_dir, enqueued_id)
      id = enqueued_id.to_s
      return nil if id.empty?

      find_new_input_files(session_dir).each do |file|
        data = JSON.parse(File.read(file).force_encoding(Encoding::UTF_8))
        return data if data.is_a?(Hash) && data["enqueued_id"] == id
      rescue JSON::ParserError, SystemCallError
        next
      end
      nil
    end

    def self.claim_input_file(input_file)
      processing_path = "#{input_file}.processing"
      File.rename(input_file, processing_path)
      processing_path
    rescue Errno::ENOENT, Errno::EACCES
      nil
    end

    # An input file's key: its worker crashed before the message's work began,
    # so the next try is its last.
    RETRIED = "retried"

    # Puts a claimed input file back to wait for the session's next start, once:
    # under its name, so it keeps its place, and with its mtime, when it was
    # sent (LeftInputs::RUN_MAX_AGE). As a queued message: it was to run a turn
    # of its own, and a wait can name that (ReplyWait.known_turn?). One that
    # can't be marked (a full disk) goes back as it is: it isn't lost for that.
    # @return [Boolean] false for one put back before: nothing is done
    # @raise [SystemCallError] it can't be read or renamed, and stays claimed
    def self.put_back(claimed_file)
      data = JSON.parse(File.read(claimed_file).force_encoding(Encoding::UTF_8))
      return false if data[RETRIED]

      begin
        sent_at = File.mtime(claimed_file)
        AtomicFile.write(claimed_file, JSON.generate(data.merge("delivery" => Delivery::QUEUE, RETRIED => true)))
        File.utime(sent_at, sent_at, claimed_file)
      rescue SystemCallError => e
        Log.warn(:worker, "input_not_marked", error: e.class.name, msg: e.message)
      end
      File.rename(claimed_file, claimed_file.delete_suffix(".processing"))
      true
    end

    # Where a removed queued input leaves its tombstone: input/removed/<id>,
    # an empty file outside the *.json glob, so a wait for that input's
    # turn (ReplyWait's turn:) learns it will never run (#removed?).
    REMOVED_DIR = "removed"
    # The worker's sidecar feature for POST turn/dequeue (Bridge::FEATURES).
    UNQUEUE_FEATURE = "unqueue"

    # Take back the unclaimed input file carrying +enqueued_id+ before a
    # turn takes it (the Bridge's POST turn/dequeue, under the event log):
    # only one that waits for the turn's end (a queue or an image message,
    # #waits_for_turn_end?); a next-step file may be merged at any boundary.
    # Its tombstone is written first, then the file claimed as the drain
    # does (the rename is the race's one winner) and deleted; a claim a
    # turn won takes the tombstone back. Tombstone first: a ReplyWait look
    # that finds the file claimed and no tombstone knows a turn took it
    # (never a removal half done, which it would read as a merge).
    # @return [Array(Symbol, Input)] [:removed, the input it held],
    #   [:not_queued, nil] for a next-step file, [:claimed, nil] when a
    #   turn took it (its *.json.processing is there), [:none, nil] for
    #   none
    def self.take_queued_input(session_dir, enqueued_id)
      id = enqueued_id.to_s
      return [:none, nil] if id.empty?

      find_new_input_files(session_dir).sort.each do |file|
        data = JSON.parse(File.read(file).force_encoding(Encoding::UTF_8))
        next unless data.is_a?(Hash) && data["enqueued_id"] == id
        return [:not_queued, nil] unless Array(data["images"]).any? || Delivery.queue?(data["delivery"])

        mark_removed(session_dir, id)
        unless (claimed = claim_input_file(file))
          unmark_removed(session_dir, id)
          return [:claimed, nil]
        end
        # The claimed file goes whatever the read does: a claimed file left
        # with the tombstone would read as a removal still under way
        # (ReplyWait) until the wait's timeout. One that can't be read was
        # still taken back (no prompt to give). A process killed between
        # the claim and this delete leaves both: that wait then times out,
        # never a wrong answer (a stale *.json.processing is never run).
        input = begin
          read_input(claimed)
        rescue SystemCallError
          UNREADABLE_INPUT
        ensure
          FileUtils.rm_f(claimed)
        end
        return [:removed, input]
      rescue JSON::ParserError, SystemCallError
        next
      end
      claimed_input?(session_dir, id) ? [:claimed, nil] : [:none, nil]
    end

    # The claimed input files (*.json.processing: a turn's, now or left by
    # a crash, or a removal's before it deletes it).
    # @return [Array<String>] their paths
    def self.claimed_input_files(session_dir) = Dir.glob(File.join(session_dir, INPUT_DIR, "*.json.processing"))

    # Whether a claimed input file carries +id+.
    def self.claimed_input?(session_dir, id)
      claimed_input_files(session_dir).any? do |file|
        data = JSON.parse(File.read(file).force_encoding(Encoding::UTF_8))
        data.is_a?(Hash) && data["enqueued_id"] == id
      rescue JSON::ParserError, SystemCallError
        false
      end
    end

    def self.mark_removed(session_dir, id)
      return unless ENQUEUED_ID_NAME.match?(id)

      dir = File.join(session_dir, INPUT_DIR, REMOVED_DIR)
      FileUtils.mkdir_p(dir)
      AtomicFile.write(File.join(dir, id), "")
    rescue SystemCallError => e
      Log.warn(:bridge, "removed_tombstone_write_failed", error: e.class.name, msg: e.message)
    end
    private_class_method :mark_removed

    def self.unmark_removed(session_dir, id)
      FileUtils.rm_f(File.join(session_dir, INPUT_DIR, REMOVED_DIR, id)) if ENQUEUED_ID_NAME.match?(id)
    end
    private_class_method :unmark_removed

    # How old a per-input tombstone (input/removed/, TurnCheckpoint's
    # input/settled/, a merge record in input/merged/) gets before a worker's start prunes it (#prune_old).
    # A wait reads one at its next poll (ReplyWait::POLL_INTERVAL) and a
    # later `chi send --wait --turn` reads a settled one at its start, so
    # only a wait whose process slept (a closed laptop) or one started long
    # after needs it to stay. A removed one gone under a live wait would
    # read as a merge (the wrong reply), so the age is generous: a week,
    # half the session retention (14 days), for one small file per
    # file-delivered command or dequeue.
    TOMBSTONE_MAX_AGE = 7 * 24 * 3600

    # Deletes the files in input/<+subdir+> last written more than
    # +max_age+ seconds ago; one that can't be read or deleted stays.
    # @return [Integer] how many went
    def self.prune_old(session_dir, subdir, max_age: TOMBSTONE_MAX_AGE)
      cutoff = Time.now - max_age
      Dir.glob(File.join(session_dir, INPUT_DIR, subdir, "*")).count do |file|
        next false unless File.mtime(file) < cutoff

        File.delete(file)
        true
      rescue SystemCallError
        false
      end
    end

    # The removed tombstones past +max_age+ (#prune_old).
    def self.prune_removed(session_dir, max_age: TOMBSTONE_MAX_AGE) = prune_old(session_dir, REMOVED_DIR, max_age: max_age)

    # Where a running turn's drain records an input it merged as a steer:
    # input/merged/<enqueued_id> = {"into": the turn's enqueued_id, "at"}.
    # Its own directory: a file in input/settled/ reads as worker_stopped to
    # a chi before it, and no *.json glob sees a subdirectory.
    MERGED_DIR = "merged"

    # Records that the input +id+ went into the turn +into+ (both
    # enqueued_ids) as a steer, once the session file has its text and before
    # the drain deletes its claimed file (Worker#pending_input_drain): a wait for it (ReplyWait's turn:) then
    # waits for that turn (Poll#follow_merge). Nothing for an id that
    # can't name a file, nor for a turn with none; a failed write only
    # logs (a wait for that input then never follows it to that turn).
    def self.mark_merged(session_dir, id, into:, now: Time.now)
      return unless ENQUEUED_ID_NAME.match?(id.to_s) && ENQUEUED_ID_NAME.match?(into.to_s)

      dir = File.join(session_dir, INPUT_DIR, MERGED_DIR)
      FileUtils.mkdir_p(dir)
      AtomicFile.write(File.join(dir, id), JSON.generate("into" => into, "at" => now.iso8601(3)))
    rescue SystemCallError, IOError => e
      Log.warn(:worker, "merge_record_write_failed", error: e.class.name, msg: e.message, enqueued_id: id)
    end

    # A merge record (#mark_merged): the enqueued_id of the turn an input
    # went into, and when (a Time, nil when unreadable).
    Merge = Data.define(:into, :at)

    # @return [Merge, nil] the turn the input +id+ was merged into
    #   (#mark_merged), nil without a readable record
    def self.merged_into(session_dir, id)
      return nil unless ENQUEUED_ID_NAME.match?(id.to_s)

      raw = JSON.parse(File.read(File.join(session_dir, INPUT_DIR, MERGED_DIR, id.to_s)).force_encoding(Encoding::UTF_8))
      into = raw["into"]
      return nil unless ENQUEUED_ID_NAME.match?(into.to_s)

      at = begin
        Time.iso8601(raw["at"].to_s)
      rescue ArgumentError
        nil
      end
      Merge.new(into: into, at: at)
    rescue JSON::ParserError, SystemCallError, TypeError, NoMethodError
      nil
    end

    # The merge records past +max_age+ (#prune_old).
    def self.prune_merged(session_dir, max_age: TOMBSTONE_MAX_AGE) = prune_old(session_dir, MERGED_DIR, max_age: max_age)

    # @return [Boolean] whether the queued input +enqueued_id+ was removed
    #   before it ran (#take_queued_input's tombstone), or is being removed:
    #   the tombstone goes first, so while its claimed file is still there
    #   (#claimed_input?) the removal may yet lose to a turn's claim
    def self.removed?(session_dir, enqueued_id)
      id = enqueued_id.to_s
      ENQUEUED_ID_NAME.match?(id) && File.exist?(File.join(session_dir, INPUT_DIR, REMOVED_DIR, id))
    end
  end
end
