# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"
require "time"
require_relative "atomic_file"
require_relative "log"
require_relative "context_note"
require_relative "interrupted_turn"
require_relative "last_turn"
require_relative "pending_question"
require_relative "llm_context_override"
require_relative "reasoning_history"
require_relative "thinking"
require_relative "toolkit"
require_relative "session_config"
require_relative "session_setup"
require_relative "prompt_note"
require_relative "prompt_part"
require_relative "working_set_pin"
require_relative "session_review"
require_relative "session_field"
require_relative "session_paths"
require_relative "version"

require_relative "project_scope"
require_relative "guardrails/parent_levels"

module Samagotchi
  # Loaded on first use (the first session built or read), not with this
  # file: keeps the bundle test kit's load budget
  # (spec/samagotchi/testing/sandbox_spec.rb).
  autoload :SessionMessages, File.expand_path("session_messages", __dir__)

  # Loaded on first use (a Verify fresh child): keeps the bundle test kit's
  # load budget (spec/samagotchi/testing/sandbox_spec.rb).
  autoload :VerifyFreshOrigin, File.expand_path("verify_fresh_origin", __dir__)

  # archive_store requires this file.
  autoload :ArchiveStore, File.expand_path("archive_store", __dir__)

  class Session
    # The paths and the id rule (SessionPaths): Session.session_dir,
    # .session_file, .default_state_dir, .valid_id?, .check_id!.
    extend SessionPaths

    METADATA_VERSION = 3

    STATUS_IDLE = "idle"
    STATUS_RUNNING = "running"
    STATUS_ERROR = "error"
    STATUS_STOPPED = "stopped"
    TOOLKIT_ORIGINS = %w[chosen default inherited suggested].freeze
    # Why anything but the terminal that started a `chi scratch` session is
    # refused it (chi --attach/--resume, chi send, chi web's wake, turn and
    # command routes): one wording for a live one and a leftover one.
    SCRATCH_REFUSED = "that's a chi scratch session: only the terminal that started it uses it " \
                      "(a leftover one is deleted at the next sweep: chi sessions clean)"

    # A stopped session's marker, <session dir>/stopped: a stop (chi
    # sessions stop, from another process) creates it instead of rewriting
    # the session file a worker may be saving at the same moment, and a
    # resume removes it. A file from before the marker says "stopped" in
    # its status field, which reads the same.
    STOPPED_FILE = "stopped"
    # A moved session's parent, <session dir>/parent.json ({parent_id, from,
    # at}): a continue moving a delegate to the chain's new link
    # (ChildMove) writes it instead of rewriting the session file its live
    # worker may save a stale copy of; both load paths apply it, like the
    # stop marker. Never removed: a later move overwrites it.
    PARENT_FILE = "parent.json"
    # The memory a delegate child starts with (Tools::Delegate::CHILD_MEMORIES).
    DELEGATE_MEMORY = "system/delegated"

    # What a command answers when there is no session to act on yet.
    NONE_YET = "no session yet"

    SORT_KEYS = %w[created_at updated_at].freeze
    SORT_ORDERS = %w[asc desc].freeze

    # A field a session file must have (KeyError without it).
    REQUIRED = SessionField::REQUIRED

    # How the plain rows read and write their values.
    BOOLEAN = ->(value) { !!value }
    NAMES = ->(names) { name_list(names) }
    LIST = ->(value) { Array(value) }
    ID = ->(value) { value&.to_s }
    # A text the user typed or pasted (a prompt, a title): the file gets it
    # as valid UTF-8 (nil stays nil), the session keeps what it was given.
    SCRUBBED = ->(value) { SessionField.scrub_utf8(value) }
    VERDICTS = lambda do |records|
      records&.map do |record|
        SessionField.scrub_utf8(record.to_h do |key, entry|
          [key.to_s, entry.is_a?(Hash) ? SessionField.stringify_keys(entry) : entry]
        end)
      end
    end
    TOOLKIT_ORIGIN = lambda do |value|
      origin = value.to_s
      TOOLKIT_ORIGINS.include?(origin) ? origin : "chosen"
    end
    TOOLKIT_ORIGIN_UNREAD = ->(value) { value if value.is_a?(String) && !TOOLKIT_ORIGINS.include?(value) }
    # The kept value while there is one: the written one is the cast
    # (never nil), so it can't come first as a level's does.
    KEPT_FIRST = ->(written, kept) { kept || written }
    PARENT_ANSWERS = lambda do |value|
      case (level = Guardrails::ParentPolicy.parse_level(value))
      when :unset then nil
      when :invalid then value.to_s.strip
      else level
      end
    end
    private_constant :BOOLEAN, :NAMES, :LIST, :ID, :SCRUBBED, :VERDICTS, :TOOLKIT_ORIGIN, :TOOLKIT_ORIGIN_UNREAD, :KEPT_FIRST,
                     :PARENT_ANSWERS

    # The fields of <id>.json, in the order #save writes them: key => its
    # SessionField (the value for a file without it, REQUIRED for the ones
    # it must have; how it is read and written). Session.new, .from_h and
    # #to_h all go by this table: a new field is one row (plus a
    # SessionSetup member when a fork and a continue carry it). Messages
    # change key type on the way (symbols in memory, strings on disk).
    #
    # A new field: a chi older than it (from the release after 0.130.0)
    # keeps the key as it was (#extra_fields) but doesn't honour it, and the
    # next newer chi reads it again. So it must be safe to come back
    # unchanged after an older chi ran turns on the session: static data, or
    # append-only data the older chi never appends to (review, verify_fresh,
    # first_turn_id, verdicts); a cursor into messages, which an older chi
    # would have moved, needs a check against what it points at. Only
    # top-level keys are kept: the value objects (SessionReview,
    # VerifyFreshOrigin, Toolkit, LastTurn, PendingQuestion, InterruptedTurn,
    # PromptNote, WorkingSetPin, LLMContextOverride) write their own members
    # only, so an older chi still drops a new sub-key of one of them; add a
    # top-level field when an older chi must keep it. A removed key would
    # stay an extra forever: leave it out of the extras in .from_h then (no
    # key was ever removed).
    FIELDS = [
      SessionField.plain("metadata_version", 1, fresh: METADATA_VERSION),
      # The chi version that last saved the loaded file (#to_h writes this
      # chi's VERSION); nil for a file from 0.130.0 or older.
      SessionField.plain("written_by", nil, write: ->(_) { VERSION }),
      SessionField.plain("id", REQUIRED),
      SessionField.plain("mode", REQUIRED),
      SessionField.plain("model_name", REQUIRED),
      # The name model_name was typed as when that differs from the resolved
      # ref stored in model_name (an alias: `small` for `gemma-small`), else
      # nil. The models: lookup takes it (HostRegistry#lookup_names).
      SessionField.plain("model_typed", nil),
      SessionField.plain("working_directory", REQUIRED),
      # The conversation (symbol keys in memory; how the file holds it is
      # SessionMessages'); a running turn's checkpoint is saved in its place
      # (#to_h).
      SessionField.plain("messages", [], fresh: REQUIRED, write: ->(messages) { SessionMessages.dump(messages) }),
      SessionField.plain("created_at", REQUIRED),
      SessionField.plain("updated_at", REQUIRED),
      SessionField.plain("status", STATUS_IDLE),
      SessionField.plain("last_prompt", "", write: SCRUBBED),
      SessionField.plain("first_preview", "", write: SCRUBBED),
      # The name the user gave the session (/title, TitleCommand), else nil:
      # every list, card and tab shows it in place of #first_preview (see
      # #display_title). A continue's new link inherits it.
      SessionField.plain("title", nil, write: SCRUBBED),
      SessionField.plain("test_run", false, cast: BOOLEAN, write: BOOLEAN),
      # The question this session waits on (PendingQuestion), saved as
      # session.json's "pending_question"; nil with none. A Hash (a saved
      # record, string or symbol keys) is read with PendingQuestion.from_file.
      SessionField.value("pending_question", :from_file, scrub: true) { PendingQuestion },
      SessionField.plain("used_memory_names", [], cast: NAMES, write: LIST),
      # The project the session was started in (ProjectScope.root_for its
      # folder), stored because worktrees are deleted after a merge and a
      # deleted folder no longer leads to its repository. nil outside a repo,
      # and in files written before the field existed (see #project_root).
      SessionField.plain("project_root", nil),
      # The project's id (ProjectId: a marked project's `id:`), saved beside
      # project_root at creation, else nil: its memories and project context
      # sources are keyed by it (MemoryPaths.key_for), so a session resumed
      # after its folder moved finds them under the id, not its dead path.
      SessionField.plain("project_id", nil, optional: true),
      # Memories the session was started with (--memory) and memories hidden
      # from it (--mute): the worker rebuilds the same prompt on a respawn.
      # Names as given; the engine normalizes them.
      SessionField.plain("preloaded_memory_names", [], cast: NAMES, write: LIST),
      SessionField.plain("muted_memory_names", [], cast: NAMES, write: LIST),
      # The model notes the session's system prompt carried at its last build
      # (Array<PromptNote>: name, scope, chars, digest; ModelNotes), set by the
      # Engine at each build (a start, a resume's or a woken worker's first
      # turn, /model) and saved, so what a session ran with can be read later.
      SessionField.list("prompt_notes") { PromptNote },
      # The sizes of the parts that prompt was made of (Array<PromptPart>:
      # kind, label, chars, tokens, ref), recorded with prompt_notes; the web's
      # head view lists them. An older file has none: [].
      SessionField.list("prompt_parts") { PromptPart },
      # The session that delegated this one (the `delegate` tool) or that a
      # plugin forked it from (ctx.sessions.fork), else nil.
      # Set before the spawn and kept on respawns, like preloaded_memory_names.
      SessionField.plain("parent_id", nil, cast: ID),
      # A `chi scratch` session: deleted when its terminal leaves (its worker
      # deletes it too once its last client is gone), and by the next sweep
      # (or `chi sessions clean`) when both died first.
      SessionField.plain("scratch", false, cast: BOOLEAN),
      # How the last turn ended (LastTurn), for a parent's wait (ReplyWait)
      # and the web's notifications (the hub sends it in the summary); nil
      # before the first turn.
      SessionField.value("last_turn", :from_file) { LastTurn },
      # Verdict cards recorded by completed Verify turns, in append order.
      # A missing field stays missing until the first verdict is recorded
      # (#verdicts reads it as []). Cast on every set too.
      SessionField.plain("verdicts", nil, cast: ->(values) { values.nil? ? nil : Array(values) }, write: VERDICTS,
                                          optional: true),
      # Started by the `delegate` tool (a fork has a parent_id too, but isn't
      # one): see #delegate?.
      SessionField.plain("delegate", false, cast: BOOLEAN),
      # The session's own llm_context values (LLMContextOverride: strategy,
      # apply rule, budget), before the model's; nil when it has none (an
      # empty one is none). Saved, so a --resume and a respawned worker keep
      # them; a plugin's fork copies them, a delegate child starts without.
      # A file's parts it can't read are kept (LLMContextOverride.unread).
      SessionField.level("llm_context", merge_unread: true) { LLMContextOverride },
      # The session this one continues (SessionContinue.run): the
      # previous link of a chain, "the next run of the same routine", else
      # nil. Not a parent: archiving one link leaves the next alone. The chain
      # itself is derived (SessionChain), never stored.
      SessionField.plain("continues", nil, cast: ID),
      # The session's own thinking level (:off, :low, :medium, :high), before
      # the process default and the model's (Thinking.resolve); nil when it
      # has none. Saved, so a --resume, a respawned worker and a continue keep
      # it; a plugin's fork copies it, a delegate child starts without.
      SessionField.level("thinking", unset: Thinking::DEFAULT.to_s) { Thinking },
      # The session's own reasoning_history level (:drop, :turn, :all), before
      # SAMAGOTCHI_REASONING_HISTORY and the model's (ReasoningHistory.resolve);
      # nil when it has none. Saved and carried like thinking.
      SessionField.level("reasoning_history", unset: ReasoningHistory::UNSET) { ReasoningHistory },
      # The files chi --append-system-prompt put into the session's system
      # prompt (absolute paths; config.yml's append_system_prompt: entries
      # aren't stored): kept on respawns, copied by a fork and a continue
      # (SessionSetup). Cast on every set too.
      SessionField.plain("appended_prompt_files", [], cast: ->(paths) { Array(paths).map(&:to_s).reject(&:empty?).uniq },
                                                      write: LIST),
      # The session's toolkit (Toolkit: the tools its prompts declare), as
      # given when it was created; nil for a session from before toolkits,
      # which is on Toolkit::FULL (Toolkit.of). Saved and never resolved
      # again from config, so a respawned worker declares the same tools; a
      # continue and a fork copy it (SessionSetup.of), a delegate child gets
      # the one its delegate call named, else toolkit.child
      # (SessionManager.spawn_session). A Hash or a String reads too.
      SessionField.value("toolkit", :from_file) { Toolkit },
      # Why this session is on its toolkit (TOOLKIT_ORIGINS; anything else
      # reads as chosen). Files from before the field read as chosen, so an
      # old default session is never newly suggested. Cast on every set too.
      # An unknown String (a newer chi's origin) is written back as it was
      # (the Unread rule), until the session sets its own: the kept value
      # wins over the cast chosen.
      SessionField.plain("toolkit_origin", "chosen", cast: TOOLKIT_ORIGIN, unread: TOOLKIT_ORIGIN_UNREAD,
                                                     keep: KEPT_FIRST),
      # The two parts of #settings (Session.new's settings:, .from_h composes
      # them): its bundles part, then its core part.
      SessionField.file_only("bundle_settings", {}, from: :settings, write: ->(settings) { settings.bundles }),
      SessionField.file_only("config_settings", {}, from: :settings, write: ->(settings) { settings.core }),
      # The mark of a turn a worker checkpointed and never finished
      # (InterruptedTurn), as loaded; the next worker settles it and sets it
      # to nil. While a turn runs, #turn_checkpoint's marker is saved instead.
      SessionField.value("interrupted_turn", :from_file) { InterruptedTurn },
      # The session's own guardrails.parent_answers (hard|standard|soft), nil
      # for none (config.yml's). It may only tighten config.yml's
      # (Guardrails::ParentPolicy.effective); only the user loosens it
      # (/parent-answers in a UI). Given at creation (chi --parent-answers,
      # chi send --new --parent-answers); a respawn, a continue and a fork keep
      # it (SessionSetup.of), a delegate child takes its parent's. Read as
      # Guardrails::ParentPolicy.parse_level on every set: a level, or nil for
      # none ("", "default"); a value that isn't a level is kept as written,
      # stripped (read as hard: ParentPolicy.session_level).
      SessionField.plain("parent_answers", nil, cast: PARENT_ANSWERS),
      # The working set's items the user pinned (/working-set pin;
      # WorkingSetPin), [] with none: the model's forget_outputs refuses
      # their outputs. A respawn, a continue and a fork keep them
      # (SessionSetup.of); a delegate child starts without.
      SessionField.list("working_set_pins") { WorkingSetPin },
      # A review session's subjects and source (SessionReview), nil for any
      # other session.
      SessionField.value("review", :of, optional: true) { SessionReview },
      # The id the prompt a session is created with gets (SessionManager
      # .spawn_session), so its first turn is a turn with an id like one sent
      # later: the worker's first turn takes it as its origin, its reply file
      # and last_turn carry it, and a wait for it (`chi send --new --wait`,
      # chi web's create) can name it (`--wait --turn T ID`). nil for a
      # session created idle, and for one saved before the field existed.
      SessionField.plain("first_turn_id", nil, optional: true),
      # Who sent that prompt (a ClientId): any sender that is no human's
      # (a delegating parent's delegate:<parent8>, a schedule's chain link
      # system:schedule:<id>, an agent's agent:<name>) and an interactive
      # one (a web tab's web:…, a TUI's tui:…): the first turn's origin, so
      # the command intake treats it as theirs (CommandIntake) and
      # last_turn names them. nil for chi send --new, a continue, an idle
      # session and a file saved before interactive ids were kept. Set
      # once, by spawn_session; a continue and a fork don't carry it.
      SessionField.plain("first_turn_client_id", nil, optional: true),
      # The agent that drives this session (agent:<name>, a ClientId): the
      # one that created it (spawn_session, a prompt or none), or the one
      # the owner named (chi send --new --driver, /driver). Its messages are
      # as chi send's were (no header, never counted: Visitor); any other
      # agent's are a visitor's. A continue keeps it
      # (SessionContinue.spawn_continuation); a fork and a delegate child
      # have none. nil: no agent drives it.
      SessionField.plain("driver", nil, optional: true),
      # A Verify fresh child's requester, rules and claim (VerifyFreshOrigin),
      # nil for any other session. Set once, at spawn (VerifyFresh.start).
      # Autoloaded on the first one (the bundle test kit's load budget).
      SessionField.value("verify_fresh", :of, optional: true) { VerifyFreshOrigin }
    ].to_h { |field| [field.key, field] }.freeze

    # FIELDS a session file has only when set: a session without them saves
    # as it did before they existed.
    OPTIONAL_FIELDS = FIELDS.values.select(&:optional).map(&:key).freeze

    # Session.new's keywords: every FIELDS row's attr.
    ATTRS = FIELDS.values.filter_map(&:attr).freeze

    # The plain fields' readers and writers (each one's meaning is at its
    # FIELDS row): a writer takes the value as given (Session.new and
    # .from_h cast it), except the ones defined below.
    attr_accessor :id, :metadata_version, :mode, :model_name, :model_typed, :working_directory, :messages,
                  :created_at, :updated_at, :status, :last_prompt, :first_preview, :title, :test_run,
                  :used_memory_names, :preloaded_memory_names, :muted_memory_names, :parent_id, :scratch,
                  :continues, :first_turn_id, :first_turn_client_id, :driver, :project_id
    attr_writer :project_root, :delegate
    attr_reader :appended_prompt_files, :written_by

    def appended_prompt_files=(value)
      @appended_prompt_files = load_field("appended_prompt_files", value)
    end

    # The value objects' readers and writers: a writer reads its value as
    # its FIELDS row does (a file's Hash, the object itself; nil is none).
    attr_reader :prompt_notes, :prompt_parts, :pending_question, :last_turn, :interrupted_turn, :toolkit, :review, :verify_fresh,
                :working_set_pins

    def prompt_notes=(value)
      @prompt_notes = load_field("prompt_notes", value)
    end

    def prompt_parts=(value)
      @prompt_parts = load_field("prompt_parts", value)
    end

    def pending_question=(value)
      @pending_question = load_field("pending_question", value)
    end

    def last_turn=(value)
      @last_turn = load_field("last_turn", value)
    end

    def interrupted_turn=(value)
      @interrupted_turn = load_field("interrupted_turn", value)
    end

    def toolkit=(value)
      @toolkit = load_field("toolkit", value)
    end

    def review=(value)
      @review = load_field("review", value)
    end

    def verify_fresh=(value)
      @verify_fresh = load_field("verify_fresh", value)
    end

    def working_set_pins=(value)
      @working_set_pins = load_field("working_set_pins", value)
    end

    # Verdict cards recorded by completed Verify turns ([] before the
    # first; the file has none then).
    def verdicts = @verdicts || []

    def verdicts=(value)
      @verdicts = load_field("verdicts", value)
    end

    # The session's own levels' and setup's readers and writers: a writer
    # reads its value as its FIELDS row does; thinking, reasoning_history
    # and llm_context keep what of it they couldn't read (SessionField.level).
    attr_reader :llm_context, :thinking, :reasoning_history, :toolkit_origin, :parent_answers

    def llm_context=(value)
      @llm_context = load_field("llm_context", value)
    end

    def thinking=(value)
      @thinking = load_field("thinking", value)
    end

    def reasoning_history=(value)
      @reasoning_history = load_field("reasoning_history", value)
    end

    def toolkit_origin=(value)
      @toolkit_origin = load_field("toolkit_origin", value)
    end

    # The user chose the toolkit (/toolkit, the toolkit binding's use): the
    # origin is chosen. Whether that changes what the file holds, so the
    # caller saves only then: a kept unknown origin (the Unread rule) reads
    # as chosen but is written as it was, so it counts as a change.
    # @return [Boolean]
    def choose_toolkit_origin!
      field = FIELDS.fetch("toolkit_origin")
      was = field.dump(@toolkit_origin, @unread["toolkit_origin"])
      self.toolkit_origin = "chosen"
      was != field.dump(@toolkit_origin, @unread["toolkit_origin"])
    end

    def parent_answers=(value)
      @parent_answers = load_field("parent_answers", value)
    end

    # The running turn's checkpoint (TurnCheckpoint): {messages:, marker:}
    # (marker an InterruptedTurn). While +status+ is running, every save
    # writes these messages and the marker instead of #messages and
    # #interrupted_turn, so a save in the middle of the turn (a question
    # asked, the checkpoint's own) keeps the turn so far on disk; #messages
    # itself is never touched. The turn's end sets status idle before it
    # saves, so that save writes the real messages, without a marker. Not
    # saved; the worker clears it after each turn.
    attr_accessor :turn_checkpoint
    # The session's own settings (chi --set), a SessionConfig::Settings:
    # empty for none and for a session from before them. Its core part
    # ({key => value}: recap.enabled) is the file's config_settings, its
    # bundles part ({bundle => {key => value}}) the file's bundle_settings.
    # Given when it was created; a respawn, a continue and a fork keep them
    # (SessionSetup.of), a delegate child doesn't. Plugin::Context#settings
    # lays the bundles part over config.yml's; the core part goes first in
    # Config.get(key, session:) (RecapSetup).
    attr_reader :settings

    # @param value [SessionConfig::Settings, nil]
    def settings=(value)
      @settings = SessionConfig::Settings.of(value)
    end

    # The session whose participants.json names this session's
    # participants: a Verify fresh child's parent (its requester's grant is
    # the parent's), else the session itself.
    def participants_source_id = @verify_fresh && @parent_id ? @parent_id : @id

    # How many tool outputs its history holds: its tool messages
    # (tool_response, a chat loop's tool; a native step's one message holds
    # every call's output and counts once).
    def tool_output_count = @messages.count { |msg| TOOL_ROLES.include?((msg[:role] || msg["role"]).to_s) }

    TOOL_ROLES = %w[tool_response tool].freeze

    # The hook that stopped the last turn (stop_turn, or a cut with no retry
    # left), e.g. "loop-guard"; nil when it ended otherwise.
    def stopped_by
      @last_turn&.stopped_by&.to_s
    end
    # Archived (ArchiveStore): hidden from the lists. Set by .list (with
    # include_archived); not saved in session.json.
    attr_accessor :archived

    # How many image refs a fork's seed lost (SessionManager.spawn_session
    # sets it); not saved.
    attr_accessor :seed_images_dropped

    # The warning for a model id its host's saved list doesn't have
    # (ModelProfile.model_warning; SessionManager.spawn_session sets it);
    # not saved.
    attr_accessor :model_warning

    # The status the session file held when loaded, before the stop marker's
    # overlay (Session.load and .summary_from_file set it; nil for a session
    # built in memory); not saved.
    attr_accessor :loaded_status

    # The delegates a continue moved to this new link (ChildMove;
    # SessionContinue.run sets it); not saved.
    attr_accessor :moved_children

    # The attached context a continue took to this new link
    # (ContextSources::Moved; SessionContinue sets it); not saved.
    attr_accessor :moved_context

    # The text web `continue →` prefills in this new link
    # (SessionChain.opener_for; SessionContinue.run sets it); not
    # saved.
    attr_accessor :opener

    # The top-level keys of the session file this chi doesn't know (a newer
    # chi's fields), frozen, string keys: #to_h writes them back after the
    # FIELDS as they were. Never read by this chi.
    attr_reader :extra_fields

    # Every FIELDS row's attr is a keyword (a missing required one or an
    # unknown one raises ArgumentError, as Ruby's keywords do), given as is
    # (cast by its row, as the writers cast); +settings+ is the
    # settings pair's one value, +extra_fields+ the file's unknown keys.
    def initialize(extra_fields: {}, settings: nil, **attrs)
      check_attrs!(attrs)
      # What the level fields couldn't read, by key (SessionField.level).
      @unread = {}
      FIELDS.each_value do |field|
        instance_variable_set(field.ivar, load_field(field.key, attrs.fetch(field.attr) { field.fresh_value })) if field.attr
      end
      self.settings = settings
      @extra_fields = extra_fields.to_h { |key, value| [key.to_s, value] }.freeze
      @turn_checkpoint = nil
      @archived = false
      # #save's lock: one snapshot-and-write at a time (see #save).
      @save_lock = Mutex.new
      # Read from its file (.load, .summary_from_file) or saved once: its
      # file is there to rewrite, and one gone was deleted (#save doesn't
      # bring it back).
      @persisted = false
      # How #save writes the messages, and what it wrote last (.from_file
      # gives it the file's).
      @messages_store = SessionMessages::Store.new
    end

    # Whether a chi newer than this one saved the loaded file: its
    # written_by is a later version, or it has keys this chi doesn't know
    # (a hand-edited or future file). The worker logs it (newer_writer).
    def newer_writer?
      return true unless @extra_fields.empty?

      # correct?(nil) is true (a 0 version): a file without the field is no newer.
      return false unless @written_by.is_a?(String) && Gem::Version.correct?(@written_by)

      Gem::Version.new(@written_by) > Gem::Version.new(VERSION)
    end

    # A `delegate` child: its turns report to its parent (ChildReports). A
    # child saved before the field is known by the memory every delegate
    # starts with; a fork is neither.
    def delegate?
      return true if @delegate
      return false unless @parent_id

      @preloaded_memory_names.include?(DELEGATE_MEMORY)
    end

    # The turn state (idle/running/…) the lists show: the saved status,
    # except a "running" with no live +owner+ (an OwnerLock::Owner, or nil):
    # the worker that saved it died mid-turn, so nothing runs. The one rule
    # behind chi web's rows and pages (Web::SessionSummary.displayed_status,
    # which prefers a live worker's snapshot) and `chi sessions list`
    # (SessionManager.session_summaries and the plain table).
    # @param owner [OwnerLock::Owner, nil] the session's owner now
    # @return [String]
    def displayed_status(owner:)
      return status unless status == STATUS_RUNNING

      owner ? status : STATUS_IDLE
    end

    # The question this session waits on, as the lists show it: {id:, kind:}
    # with kind "question" (the model's), "approval", "hook" or "continue"
    # (the step-limit question, asked between turns), +relayed_to+ and
    # +created_at+ (iso8601: chi web's push catch-up) when set; nil with
    # none. Only while a worker runs it (+live+): a question saved by a
    # worker that died waits for no one (the next worker drops it). The
    # web's summaries and `chi sessions list` both ask this.
    # @param live [Boolean] a worker owns the session now
    # @return [Hash, nil]
    def waiting_question(live:)
      pending = pending_question
      return nil unless live && pending&.id

      kind = pending.kind.to_s
      relayed = pending.relayed_to
      relayed_to = relayed.is_a?(Hash) ? (relayed[:parent_short] || relayed["parent_short"]) : nil
      { id: pending.id, kind: %w[approval hook continue].include?(kind) ? kind : "question", relayed_to: relayed_to,
        created_at: pending.created_at }.compact
    end

    # A question saved by a process that no longer runs this session (the
    # one that loads it now owns it): nobody waits on its answer, so it is
    # dropped. Unsaved; the caller saves.
    # @return [String, nil] the dropped question's id, nil with none
    def drop_dead_question
      pending = pending_question
      return nil unless pending

      @pending_question = nil
      pending.id.to_s
    end

    # The stored project root, else (a file from before the field) the
    # project of the working directory now: nil when that is in no repo or
    # gone. +cache+ is ProjectScope.root_for's, shared across one listing.
    def project_root(cache: nil)
      return @project_root if @project_root

      ProjectScope.root_for(@working_directory, cache: cache)
    end

    # A list of memory names: strings, stripped, no blanks, no repeats.
    def self.name_list(names)
      Array(names).map { |n| n.to_s.strip }.reject(&:empty?).uniq
    end

    # Build a new, unsaved session.
    # @param messages [Array<Hash>] a conversation to start from (a fork's
    #   seed); [] by default
    # @param setup [SessionSetup, nil] the session's own settings (none by
    #   default): each member is the field of the same name (a member that
    #   isn't one is an ArgumentError), a toolkit_origin of none is chosen
    # @param now [Time] its created_at and updated_at (a spec's clock)
    # @raise [Toolkit::Refused] its toolkit (setup's, else the configured
    #   one SessionManager.spawn_session gives it) builds on a config kit
    #   with an invalid groups: (Toolkit.check_new!)
    def self.new_session(mode:, model_name:, working_directory:, test_run: nil, parent_id: nil, messages: [],
                         scratch: false, model_typed: nil, delegate: false, setup: nil, continues: nil,
                         review: nil, now: Time.now)
      own = setup.to_h
      own = own.merge(toolkit_origin: own[:toolkit_origin] || "chosen")
      project = ProjectScope.project_for(working_directory)
      Toolkit.check_new!(own[:toolkit] || Toolkit.configured(delegate: delegate))
      now = now.iso8601(3)
      resolved_test = if test_run.nil?
                        test_session_env?
                      else
                        !!test_run
                      end
      new(
        id: SecureRandom.uuid,
        mode: mode.to_s,
        model_name: model_name.to_s,
        model_typed: model_typed,
        working_directory: working_directory.to_s,
        messages: Array(messages).map(&:dup),
        created_at: now,
        updated_at: now,
        status: STATUS_IDLE,
        first_preview: "",
        test_run: resolved_test,
        project_root: project&.root,
        project_id: project&.id,
        parent_id: parent_id,
        scratch: scratch,
        delegate: delegate,
        continues: continues,
        review: review,
        **own
      )
    end

    def self.test_session_env?(env: ENV)
      env["SAMAGOTCHI_ENV"].to_s == "test" || env["RACK_ENV"].to_s == "test" || !env["CI"].to_s.strip.empty?
    end

    # Load a persisted session by its UUID.
    # Whether +session_id+ has a saved session.
    def self.exist?(session_id, state_dir: default_state_dir)
      valid_id?(session_id) && File.exist?(session_path(session_id, state_dir: state_dir))
    end

    # +messages+ false leaves the conversation out (#messages is [], and
    # #save raises LoadedWithoutMessages): for a caller that reads only the
    # rest of the session.
    # @raise [NotFound] no such session (an id that isn't one too)
    def self.load(session_id, state_dir: default_state_dir, messages: true)
      raise NotFound, session_id unless valid_id?(session_id)

      path = session_path(session_id, state_dir: state_dir)
      raise NotFound, session_id unless File.exist?(path)

      session = SessionMessages.parse(path) { |data| from_file(data, path: path, messages: messages) }
      session.persisted!
      session.loaded_status = session.status
      session.status = STATUS_STOPPED if stopped_marker?(session.id, state_dir: state_dir)
      session.parent_id = parent_override(session.id, state_dir: state_dir) || session.parent_id
      session
    rescue JSON::ParserError => e
      raise ArgumentError, "Session file corrupted (#{session_id}): #{e.message}"
    rescue Errno::ENOENT
      raise NotFound, session_id
    end

    # The session file at +path+, parsed (+data+), as a Session: the one
    # place a file becomes one (SessionMessages::Store.from_file reads the
    # messages). +messages+ false leaves them out unread: #save then raises.
    # @raise [KeyError] for a missing REQUIRED field
    def self.from_file(data, path:, messages: true)
      store = SessionMessages::Store.from_file(data, path: path, messages: messages)
      from_h(data, messages: false).tap { |session| session.messages_store = store }
    end

    # A session from a session file's mapping, its messages inline (a #to_h
    # round trip; a file is read with .from_file). +messages+ false leaves
    # the conversation out.
    # @raise [KeyError] for a missing REQUIRED field
    def self.from_h(data, messages: true)
      attrs = FIELDS.to_h do |key, field|
        [key.to_sym, field.required? ? data.fetch(key) : data.fetch(key, field.default)]
      end
      attrs[:settings] = SessionConfig::Settings.new(core: attrs.delete(:config_settings), bundles: attrs.delete(:bundle_settings))
      attrs[:messages] = messages ? SessionMessages.restore(attrs[:messages]) : []
      attrs[:extra_fields] = data.reject { |key, _| FIELDS.key?(key) || key == SessionMessages::LOG_KEY }
      new(**attrs)
    end

    # A prefix that names more than one session: +ids+ are the sessions it
    # names (sorted), the message lists them with their first previews.
    class AmbiguousId < ArgumentError
      attr_reader :ids

      def initialize(message = nil, ids: [])
        @ids = ids
        super(message)
      end
    end

    # #save of a session .load read without its messages.
    class LoadedWithoutMessages < StandardError
      def initialize(id)
        super("session #{id} was loaded without its messages (Session.load(messages: false)): saving it would drop them")
      end
    end

    # What every surface says when an id (or a prefix) names no session:
    # this class owns the words, callers add their context around
    # #message. +given+ is what was asked for, as given.
    class NotFound < ArgumentError
      attr_reader :given

      def initialize(given)
        @given = given.to_s
        super("no session #{@given[0, 80]}")
      end
    end

    # The full id of an existing session that +given+ (an id or a unique
    # prefix) names: the one lookup the commands, SessionAccess::Local, chi
    # web's routes and the tools share.
    # @raise [NotFound] none (an id that isn't one too)
    # @raise [AmbiguousId] a prefix of several
    def self.resolve!(given, state_dir: default_state_dir)
      raise NotFound, given unless valid_id?(given.to_s)

      id = resolve_id(given, state_dir: state_dir)
      raise NotFound, given unless exist?(id, state_dir: state_dir)

      id
    end

    # A session id or a unique prefix of one (like git's): the full id. An
    # unknown one comes back as is (resolve! raises NotFound for it); one that
    # names several sessions raises AmbiguousId, which lists them.
    def self.resolve_id(id_or_prefix, state_dir: default_state_dir)
      id = id_or_prefix.to_s
      return id unless valid_id?(id) && !File.exist?(session_path(id, state_dir: state_dir))

      matches = Dir.glob(File.join(state_dir, "#{id}*#{SessionPaths::FILE_EXT}"))
                    .map { |path| File.basename(path, SessionPaths::FILE_EXT) }.sort
      return matches.fetch(0, id) if matches.size <= 1

      lines = matches.map do |match|
        preview = JSON.parse(File.read(session_path(match, state_dir: state_dir)).force_encoding(Encoding::UTF_8))["first_preview"].to_s
        "  #{match}  #{preview}".rstrip
      rescue JSON::ParserError, SystemCallError
        "  #{match}"
      end
      raise AmbiguousId.new("session id #{id} matches #{matches.size} sessions:\n#{lines.join("\n")}", ids: matches)
    end

    # A created_at/updated_at as .list, the hub's snapshot and Links' rows sort it (unparsed: the epoch).
    def self.sort_time(value)
      Time.iso8601(value.to_s)
    rescue ArgumentError
      Time.at(0)
    end

    # Return all saved sessions sorted by updated_at desc by default (newest first).
    # Supports sort: created_at|updated_at and order: asc|desc.
    # +project_root+ keeps only that project's sessions (Session#project_root),
    # before offset/limit so pages count within the project.
    # Archived sessions (ArchiveStore) are left out unless +include_archived+;
    # everything built on .list follows (the lists, the summaries, the
    # retention prune, which then neither deletes nor counts them).
    # +changed_since+ (a Time) skips a file whose mtime is not newer before
    # it is parsed (an incremental reader's listing: SessionStats.summaries).
    def self.list(state_dir: default_state_dir, sort: "updated_at", order: "desc", limit: nil, offset: 0,
                  project_root: nil, include_archived: false, changed_since: nil)
      return [] unless Dir.exist?(state_dir)

      sort_key = SORT_KEYS.include?(sort.to_s) ? sort.to_s : "updated_at"
      sort_order = SORT_ORDERS.include?(order.to_s) ? order.to_s : "desc"

      paths = Dir.glob(File.join(state_dir, "*#{SessionPaths::FILE_EXT}"))
      paths = paths.select { |path| changed_after?(path, changed_since) } if changed_since
      archived = Hash.new { |known, id| known[id] = ArchiveStore.archived?(session_dir(id, state_dir: state_dir)) }
      # An archived session's file is left unread, known by its name (its id);
      # a file whose name isn't an id is read, and judged by the id inside.
      paths = paths.reject { |path| valid_id?(id = File.basename(path, SessionPaths::FILE_EXT)) && archived[id] } unless include_archived
      sessions = paths.filter_map { |path| summary_from_file(path) }
      sessions.each { |s| s.archived = archived[s.id] }
      sessions.reject!(&:archived) unless include_archived
      if project_root
        roots = {}
        sessions.select! { |s| s.project_root(cache: roots) == project_root }
      end

      sorted = sessions.sort_by { |s| sort_time(sort_key == "created_at" ? s.created_at : s.updated_at) }
      sorted.reverse! if sort_order == "desc"
      # Apply offset/limit if given
      off = offset.to_i
      sorted = sorted.drop(off) if off.positive?
      if limit && limit.to_i.positive?
        sorted = sorted.first(limit.to_i)
      end
      sorted
    end

    # Whether +path+ was written after +time+ (a file gone since the glob: no).
    def self.changed_after?(path, time)
      File.mtime(path) > time
    rescue SystemCallError
      false
    end
    private_class_method :changed_after?

    # One session file as .list reads it: the session without its messages
    # (the list is lightweight; #save raises LoadedWithoutMessages). The
    # session hub reads files the same way, so both agree on which files
    # count.
    # @return [Session, nil] nil for a file that is corrupt (its messages
    #   file too: Generation#check), missing a required field, or gone
    def self.summary_from_file(path)
      # An id that isn't one (hand-edited, or not ours) would be a path.
      session = SessionMessages.parse(path) { |data| from_file(data, path: path, messages: false) if valid_id?(data["id"]) }
      return nil unless session

      session.persisted!
      session.loaded_status = session.status
      session.status = STATUS_STOPPED if stopped_marker?(session.id, state_dir: File.dirname(path))
      session.parent_id = parent_override(session.id, state_dir: File.dirname(path)) || session.parent_id
      session
    rescue JSON::ParserError, KeyError, SystemCallError
      nil
    end

    # This session was read from its file (#save then refuses to recreate
    # a deleted one).
    def persisted! = (@persisted = true)

    # Its messages as .from_file read them (SessionMessages::Store).
    def messages_store=(store)
      @messages = store.messages
      @messages_store = store
    end

    # Persist the session atomically. Updates +updated_at+ in place.
    #
    # One save at a time per Session: a worker saves its session from the
    # loop/turn thread (TurnCheckpoint, Engine's turn end, WorkerInbound),
    # from Bridge threads (QuestionDesk, commands run mid-turn) and from a
    # signal's thread. AtomicFile keeps each write whole, but two
    # unserialized saves could rename an older snapshot over a newer one (a
    # lost update); under the lock the last rename is the latest snapshot.
    # Never call it from a trap handler (Mutex#lock raises ThreadError
    # there; WorkerSignals saves on a thread of its own) or from inside a
    # save (the lock isn't re-entrant).
    #
    # A session read from its file, or saved once, whose file is gone was
    # deleted (SessionManager.delete_session, the retention sweep): the save
    # is skipped (and logged, SessionMessages::Store#write) rather than
    # bring it back. Only a new session's first save creates the file.
    # @param now [Time, nil] the updated_at to stamp (a spec's clock); nil,
    #   the time the lock is taken
    # @raise [LoadedWithoutMessages] read without its messages
    #   (.load(messages: false), .summary_from_file)
    def save(state_dir: self.class.default_state_dir, now: nil)
      raise LoadedWithoutMessages, @id if @messages_store.left_out?

      @save_lock.synchronize do
        @updated_at = (now || Time.now).iso8601(3)
        # Persist with current metadata version so new flag is written
        @metadata_version = METADATA_VERSION
        FileUtils.mkdir_p(state_dir)

        path = self.class.session_file(@id, state_dir: state_dir)

        # Auto-compute first_preview if not yet cached and messages contain a user entry.
        compute_first_preview!

        @persisted = true if @messages_store.write(path, to_h, sid: @id, persisted: @persisted)
      end
      self
    end

    # The session as #save writes it: FIELDS, in their order, then the keys
    # this chi doesn't know (#extra_fields, in the file's order; a FIELDS key
    # wins); a running turn's checkpoint (#turn_checkpoint) in place of its
    # messages.
    def to_h
      checkpoint = checkpointed
      FIELDS.each_value.with_object({}) do |field, file|
        value = case field.key
                when "messages" then field.dump(checkpoint ? checkpoint[:messages] : @messages)
                when "interrupted_turn" then field.dump(checkpoint ? checkpoint[:marker] : @interrupted_turn)
                else field.dump(instance_variable_get(field.ivar), @unread[field.key])
                end
        file[field.key] = value unless value.nil? && field.optional
      end.merge(@extra_fields.reject { |key, _| FIELDS.key?(key) })
    end

    # +value+ as +key+'s FIELDS row reads it (its writer's value); what of
    # it a level field couldn't read is kept for #to_h.
    def load_field(key, value)
      field = FIELDS.fetch(key)
      @unread[key] = field.unread.call(value) if field.unread
      field.cast_value(value)
    end
    private :load_field

    # @raise [ArgumentError] a keyword Session.new doesn't take, or a
    #   required one missing (Ruby's own wording)
    def check_attrs!(attrs)
      unknown = attrs.keys - ATTRS
      raise ArgumentError, "unknown keyword#{"s" if unknown.size > 1}: #{unknown.map(&:inspect).join(", ")}" unless unknown.empty?

      missing = FIELDS.values.select(&:fresh_required?).map(&:attr) - attrs.keys
      raise ArgumentError, "missing keyword#{"s" if missing.size > 1}: #{missing.map(&:inspect).join(", ")}" unless missing.empty?
    end
    private :check_attrs!

    # The running turn's checkpoint, while the turn runs (#turn_checkpoint).
    def checkpointed
      checkpoint = @turn_checkpoint
      checkpoint if checkpoint && @status == STATUS_RUNNING
    end
    private :checkpointed

    # Mark a session as errored.
    def self.mark_error(session_id, reason:, state_dir: default_state_dir)
      session = load(session_id, state_dir: state_dir)
      session.status = STATUS_ERROR
      session.last_prompt = reason.to_s
      session.save(state_dir: state_dir)
    end

    # Mark a session as stopped (STOPPED_FILE); its session file stays as
    # it is.
    # @param now [Time] the marker's at (a spec's, the corpus's clock)
    # @raise [NotFound] when there is no such session
    def self.mark_stopped(session_id, state_dir: default_state_dir, now: Time.now)
      raise NotFound, session_id unless exist?(session_id, state_dir: state_dir)

      dir = session_dir(session_id, state_dir: state_dir)
      FileUtils.mkdir_p(dir)
      # Its own at, on the clock the starting marker's at is written with
      # (StartingMarker; resume_session compares them): a file's mtime may be
      # coarse or skewed. Older chi readers ask only whether it exists.
      AtomicFile.write(File.join(dir, STOPPED_FILE), JSON.generate({ "at" => now.iso8601(6) }))
    end

    # When the stop marker was written: its own at, or (an older chi's empty
    # file) its mtime; nil without one.
    # @return [Time, nil]
    def self.stopped_at(session_id, state_dir: default_state_dir)
      path = File.join(session_dir(session_id, state_dir: state_dir), STOPPED_FILE)
      own = begin
        Time.iso8601(JSON.parse(File.read(path).force_encoding(Encoding::UTF_8))["at"].to_s)
      rescue JSON::ParserError, ArgumentError, TypeError, NoMethodError
        nil
      end
      own || File.mtime(path)
    rescue SystemCallError
      nil
    end

    # Remove the stop marker (a resume, before its worker starts).
    def self.clear_stopped(session_id, state_dir: default_state_dir)
      FileUtils.rm_f(File.join(session_dir(session_id, state_dir: state_dir), STOPPED_FILE))
    end

    def self.stopped_marker?(session_id, state_dir: default_state_dir)
      File.exist?(File.join(session_dir(session_id, state_dir: state_dir), STOPPED_FILE))
    end

    # Give +session_id+ a new parent (PARENT_FILE), +from+ the one it had.
    def self.reparent(session_id, to:, from:, state_dir: default_state_dir)
      dir = session_dir(session_id, state_dir: state_dir)
      FileUtils.mkdir_p(dir)
      AtomicFile.write(File.join(dir, PARENT_FILE),
                       JSON.generate({ "parent_id" => check_id!(to), "from" => from, "at" => Time.now.iso8601(3) }))
    end

    # The parent PARENT_FILE gives the session, nil without one (or with
    # one that doesn't hold an id).
    # @return [String, nil]
    def self.parent_override(session_id, state_dir: default_state_dir)
      file = File.join(session_dir(session_id, state_dir: state_dir), PARENT_FILE)
      # The lists read every session: most have none, so no exception each.
      return nil unless File.exist?(file)

      data = JSON.parse(File.read(file).force_encoding(Encoding::UTF_8))
      id = data.is_a?(Hash) && data["parent_id"]
      valid_id?(id) ? id : nil
    rescue JSON::ParserError, SystemCallError
      nil
    end

    # What names the session: its #title when it has one, else its
    # #first_preview.
    def display_title
      title.to_s.strip.empty? ? first_preview.to_s : title
    end

    # Derive and cache the first user-message preview in the session record.
    # Returns true if the cached value was set or updated.
    # A session with only context notes so far previews by its first note
    # ("note: …"), until a message is typed.
    def compute_first_preview!
      from_note = note_preview
      return false if @first_preview && !@first_preview.empty? && @first_preview != from_note

      first_user = @messages.find { |m| m[:role].to_s == "user" || m["role"].to_s == "user" }
      preview = first_user ? self.class.preview_of(first_user[:content] || first_user["content"]) : from_note.to_s
      return false if preview.empty? || preview == @first_preview

      @first_preview = preview
      true
    end

    # The web's annotation labels (annotations.js sourceLabel), each on its
    # own line above a quote.
    QUOTE_LABEL_RE = /\AFrom (?:your thinking|your earlier step|the .{1,80} call|my earlier message):\z/

    # A prompt as a one-line preview: whitespace collapsed, cut at 80 chars.
    # A quoted or annotated message previews by what was typed under the
    # quote; a quote alone by its words, without the "> " markers or label.
    # Bytes that aren't UTF-8 preview as ?, as the file saves them.
    def self.preview_of(text)
      norm = preview_words(SessionField.scrub_utf8(text.to_s)).gsub(/\s+/, " ").strip
      norm.length > 80 ? "#{norm[0, 80]}…" : norm
    end

    def self.preview_words(text)
      lines = text.lines.map(&:strip)
      quoted = lines.select { |line| line.start_with?(">") }
      return text if quoted.empty?

      own = lines.reject { |line| line.start_with?(">") || QUOTE_LABEL_RE.match?(line) }.join("\n")
      return own unless own.strip.empty?

      quoted.map { |line| line.sub(/\A(?:>[ \t]?)+/, "") }.join("\n")
    end
    private_class_method :preview_words

    private

    # @return [String, nil] the first context note as a preview (not an
    # attached context source's: that is chi's, not something sent here)
    def note_preview
      note = @messages.find { |m| ContextNote.note?(m) && ContextNote.fetch(m, :context_source).nil? }
      return nil unless note

      text = self.class.preview_of(ContextNote.text_of(note))
      text.empty? ? nil : self.class.preview_of("note: #{text}")
    end

    class << self
      private

      def session_path(session_id, state_dir:)
        session_file(session_id, state_dir: state_dir)
      end
    end
  end
end
