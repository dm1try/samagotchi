# frozen_string_literal: true

require "json"
require "time"
require_relative "answered_model"
require_relative "session"
require_relative "session_paths"
require_relative "session_messages"
require_relative "analytics_file"
require_relative "bridge/card_store"
require_relative "client_id"
require_relative "guardrails/approval"
require_relative "system_one/approval_choice"
require_relative "hook_label"
require_relative "session_window"
require_relative "model_ref"
require_relative "message_time"
require_relative "speaker"
require_relative "paths"

module Samagotchi
  # How one project's sessions (or every project's) went over the last days,
  # as counts: the reader behind a page's `runtime.sessions`
  # (Pages::Runtime#sessions, docs/pages.md).
  # It reads the files other parts write, read-only and without a lock: the
  # session file (Session.list's summaries, and each message's kind, source,
  # author and time, never its text), analytics.json (SessionMetrics' turn
  # and tool records) and cards.json (Bridge::CardStore's entries, by its
  # constants). Every field is optional, as AnalyticsFile says every reader
  # must treat it: a missing one counts as 0, or is nil where TurnCounts
  # says so. A file that doesn't read adds 1 to +unreadable+ and the rest
  # counts on.
  #
  # Its values hold counts, ids, times, model names, chi versions, setting
  # words (thinking, llm_context, toolkit), the project's name and tilded
  # path, failure_kind words and the keys of the name-keyed Hashes:
  # no message text, tool output, command, title or failure message
  # (spec/session_stats_spec.rb's allow-list). TurnExcerpts, FollowUps,
  # GuardBlocks and SavedTurns read text.
  #
  # The window: the turns that started in the last +days+ days (capped by
  # session.retention_days, SessionWindow), and what belongs to them (tool
  # records and cards by turn id, messages by their own time, a question
  # without a turn id by when it was asked); an entry with neither is left
  # out. At most MAX_SESSIONS sessions (lowered by session.max_count),
  # counted after the project filter.
  module SessionStats
    DAYS = 14
    # The most days a reader may ask for (above that it is a mistake).
    MAX_DAYS = 366
    MAX_SESSIONS = 2000
    DAY_SECONDS = 86_400
    # chi's own bare-word notice hooks (ModelSwitchMark::HOOK, ThinkingNotices,
    # NativeLoopNotice and the worker's restart line):
    # not a plugin's, never counted as one.
    CHI_OWN_HOOKS = %w[model thinking config].freeze

    # A failed turn's kind: by its error_kind (the code SessionMetrics keeps
    # beside the line, KIND_FAILURES) when that names one kind for sure,
    # else from its failure line (summary, else message, else error class)
    # by the first rule that matches (a record from before the code, and
    # the coarse codes: bad_request, provider, connection, chi_error…);
    # "none" when it has no line at all. Only the word is kept, never the line.
    FAILURE_KINDS = %w[host_model_not_found host_rejected host_error timeout host_unreachable context_overflow
                       empty_answer other none].freeze
    FAILURE_RULES = [
      ["host_model_not_found", /HTTP 404.*not found/i],
      ["host_rejected", /HTTP 4\d\d/],
      ["host_error", /HTTP 5\d\d/],
      ["timeout", /timed? ?out|timeout|first token/i],
      ["host_unreachable", /connection refused|ECONNREFUSED|could not connect/i],
      ["context_overflow", /context|too long|exceed/i],
      ["empty_answer", /empty/i]
    ].freeze
    # The error kinds (LLM::ProviderError#kind) that are one FAILURE_KINDS
    # word whatever the line says.
    KIND_FAILURES = { "first_token_timeout" => "timeout", "stream_stalled" => "timeout",
                      "server" => "host_error" }.freeze

    # Who stopped a canceled turn: you (the user's Stop or Ctrl-C, a
    # participant's cancel included), a hook, the worker going mid-turn
    # (SessionMetrics#running_turn_record's worker_stopped: interrupted,
    # never a cancel), or anything else.
    CANCELS = %w[you hook interrupted other].freeze
    YOU_REASONS = %w[user ctrl_c].freeze
    INTERRUPTED = "worker_stopped"

    # An approval asked under no rule id.
    NO_RULE = "(no rule)"
    # The counts each rule's approvals get (SessionCounts#approvals_by_rule).
    APPROVAL_COUNTS = %w[asked once wide denied unanswered by_parent].freeze

    # A project: the root's basename, the root as shown (~ for the home),
    # and how many of its sessions are in the window.
    Project = Data.define(:name, :path, :session_count)

    # One turn that started in the window. +status+ as saved ("completed",
    # "failed", "canceled"), +cancel+ one of CANCELS (nil when it ran to its
    # end), +cancel_bundle+ the hook's bundle ("hook" when the record names
    # none), +automatic+ an origin no person's, +model+ the model (its ref
    # without the host when the record has no model: a failed turn's),
    # +cost+ reported plus estimated, the tool counts from the turn's tool
    # records, +failure_kind+ one of FAILURE_KINDS (nil unless failed).
    #
    # RECORD_NUMBERS and RECORD_WORDS are the record's own fields under its
    # own names, nil when it has none (an older chi's record): never a
    # default. +tool_ms+ is the turn's calls' durations summed, +waited_ms+
    # the time they stood on an approval (#waited_ms).
    RECORD_NUMBERS = %i[duration_ms gen_ms generations retries prompt_tokens_sum cached_tokens_sum reprefill_tokens_sum
                        completion_tokens reasoning_tokens decode_ms decode_tokens].freeze
    RECORD_WORDS = %i[chi_version thinking llm_context toolkit].freeze
    TurnCounts = Data.define(:id, :started_at, :status, :cancel, :cancel_bundle, :automatic, :model, :cost,
                             :tool_calls, :tool_errors, :tool_calls_by_tool, :tool_errors_by_tool, :failure_kind,
                             :context_used_tokens, *RECORD_NUMBERS, :tool_ms, :waited_ms, *RECORD_WORDS)

    # One session: its windowed turns (TurnCounts) and what else it counts
    # in the window. +approvals_by_rule+ is rule => {"asked", "once", "wide",
    # "denied", "unanswered", "by_parent"}; +cards_at_cap+ / +notices_at_cap+
    # say its cards.json holds as many cards (or notices) as it keeps, so
    # those counts are lower bounds; +side_cost+ the side requests' cost, a
    # session total (not windowed); +schedule_id+ the schedule whose chain
    # link it is (system:schedule:<id>), else nil; +parent_id+ the session a
    # delegate works for (or a fork came from), +continues+ the chain link
    # before it, +project+ its project's name: nil for none.
    SessionCounts = Data.define(:id, :created_at, :updated_at, :model_name, :delegate, :chain_link, :turns,
                                :tool_calls_by_tool, :tool_errors_by_tool, :blocked, :auto_allowed, :mid_turn_lines,
                                :steers_by_source, :approvals_by_rule, :cards_at_cap, :hook_notices_by_bundle,
                                :notices_at_cap, :context_window, :side_cost, :schedule_id, :parent_id, :continues,
                                :project)

    # What runtime.sessions returns. +project+ nil when no session in the
    # window has one, and for project: :all; +picked_by+ "folder" (the
    # folder asked for named it), "newest" (the newest session a person
    # started) or "all"; +projects+ the other projects seen (every one for
    # :all), most sessions first; +sessions+ newest updated first; +days+
    # the days really read, +since+ their start (ISO 8601 UTC);
    # +sessions_capped+ when more matched than were read; +unreadable+ the
    # files that didn't read.
    Listing = Data.define(:project, :picked_by, :projects, :sessions, :days, :since, :sessions_capped, :unreadable)

    # The listing step (SessionStats.window): the project's kept summaries
    # (Session.list's, newest updated first), the full root they share (nil
    # for :all) and each one's own (+roots+, id => root or nil).
    # Core API, not a page value: other readers of "this project's sessions
    # in the window" start here.
    Window = Data.define(:project_root, :project, :picked_by, :projects, :summaries, :roots, :days, :since, :capped,
                         :unreadable)

    module_function

    # @param project [String, :all, nil] a folder: its project (a worktree's
    #   repository, a `chi project init` folder) is read; :all, every
    #   project's sessions and the ones in none; nil, or a folder in no
    #   project, reads the newest session a person started's project
    # @param days [Integer] 1..MAX_DAYS, lowered by session.retention_days
    # @param now [Time]
    # @return [Window]
    # @raise [ArgumentError] any other +days+
    def window(project: nil, days: DAYS, now: Time.now)
      unless days.is_a?(Integer) && days.between?(1, MAX_DAYS)
        raise ArgumentError, "days: takes a whole number from 1 to #{MAX_DAYS}, not #{days.inspect}"
      end

      days = SessionWindow.days(days, max: MAX_DAYS)
      since = now - (days * DAY_SECONDS)
      max = SessionWindow.max_sessions(max: MAX_SESSIONS)
      state_dir = Session.default_state_dir
      files = Dir.glob(File.join(state_dir, "*#{SessionPaths::FILE_EXT}")).size
      listed = listing(state_dir: state_dir)
      cache = {}
      kept = keep(listed, :all, cache).select { |s| (at = time(s.updated_at)) && at >= since }
      roots = kept.to_h { |s| [s.id, s.project_root(cache: cache)] }
      root, picked_by, project_id = project == :all ? [nil, "all", nil] : pick_root(project, kept, roots, cache)
      mine = project == :all ? kept : keep(kept, root, cache, project_id: project_id)
      mine_ids = mine.to_h { |s| [s.id, true] }
      other_sessions = project == :all ? kept : kept.reject { |s| mine_ids[s.id] }
      others = other_sessions.group_by { |s| roots[s.id] }.except(nil, root)
                   .map { |other, sessions| project_of(other, sessions.size) }
                   .sort_by { |p| [-p.session_count, p.name, p.path] }
      Window.new(project_root: root, project: root && project_of(root, mine.size), picked_by: picked_by,
                 projects: others.freeze, summaries: mine.first(max).freeze, roots: roots.freeze, days: days,
                 since: since.utc.iso8601,
                 capped: mine.size > max, unreadable: [files - listed.size, 0].max)
    end

    # The saved sessions a reader of "this project's sessions" lists, newest
    # updated first (Session.list's summaries, archived ones included; no
    # test_run or scratch session): what .window lists before its window,
    # and what ctx.sessions.list (the knowledge bundle's sessions source)
    # reads. No window, no cap.
    # @param project [:all, :none, String] :all no filter; :none the
    #   sessions in no project (Session#project_root nil); a root, the
    #   sessions of that project (a worktree's session has its repository's)
    # @param project_id [String, nil] the asking project's id, when it has one;
    #   old sessions with the same id match even after its root moved, a
    #   copied folder's don't (ProjectScope::Members)
    # @param changed_since [Time, nil] only the files written after it
    #   (Session.list's changed_since:, before any is parsed)
    # @return [Array<Session>]
    def summaries(project: :all, changed_since: nil, state_dir: Session.default_state_dir, project_id: nil)
      keep(listing(state_dir: state_dir, changed_since: changed_since), project, {}, project_id: project_id)
    end

    # Every saved session's id, from the folder's file names (no file read):
    # what an index of sessions keeps rows for.
    # @return [Array<String>]
    def present_ids(state_dir: Session.default_state_dir)
      Dir.glob(File.join(state_dir, "*#{SessionPaths::FILE_EXT}"))
         .map { |path| File.basename(path, SessionPaths::FILE_EXT) }.select { |id| SessionPaths.valid_id?(id) }
    end

    def listing(state_dir:, changed_since: nil)
      Session.list(state_dir: state_dir, include_archived: true, sort: "updated_at", order: "desc",
                   changed_since: changed_since)
    end

    # +listed+ without test_run and scratch sessions, of +project+ (as
    # .summaries takes it); +cache+ is Session#project_root's. A non-nil
    # +project_id+ also keeps sessions from before the project's root moved;
    # two nil ids never match each other.
    def keep(listed, project, cache, project_id: nil)
      kept = listed.reject { |s| s.test_run || s.scratch }
      case project
      when :all then kept
      when :none then kept.select { |s| s.project_root(cache: cache).nil? }
      else
        members = ProjectScope::Members.new(root: project.to_s, id: project_id, cache: cache)
        kept.select { |s| members.include?(s) }
      end
    end

    # The window (.window's parameters) and each kept session's counts.
    # @return [Listing]
    def read(project: nil, days: DAYS, now: Time.now)
      found = window(project: project, days: days, now: now)
      since = Time.iso8601(found.since)
      hosts = configured_hosts
      unreadable = found.unreadable
      sessions = found.summaries.map do |summary|
        counts, unread = session_counts(summary, since: since, hosts: hosts, root: found.roots[summary.id])
        unreadable += unread
        counts
      end
      Listing.new(project: found.project, picked_by: found.picked_by, projects: found.projects,
                  sessions: sessions.freeze, days: found.days, since: found.since, sessions_capped: found.capped, unreadable: unreadable)
    end

    # One session's counts over the window (what .read does per kept
    # session; not the runtime's API).
    # @param summary [Session] a Session.list summary
    # @param since [Time]
    # @param hosts [Hash] config.yml's hosts (a model ref's host prefix)
    # @param root [String, nil] its project's root (Window#roots)
    # @return [Array(SessionCounts, Integer)] the counts, and how many of its
    #   files didn't read
    def session_counts(summary, since:, hosts: configured_hosts, root: nil)
      dir = Session.session_dir(summary.id)
      analytics = AnalyticsFile.read(dir)
      unreadable = analytics.nil? && File.exist?(AnalyticsFile.path(dir)) ? 1 : 0
      analytics ||= {}
      records = hashes(analytics["turn_records"]).select { |t| (at = time(t["started_at"])) && at >= since }
      turn_ids = records.to_h { |t| [t["id"], true] }.except(nil)
      tools = hashes(analytics["tool_records"]).select { |r| turn_ids.key?(r["turn_id"]) }
      by_turn = tools.group_by { |r| r["turn_id"] }
      lines, steers, unread_messages = message_counts(summary.id, since)
      cards, unread_cards = card_counts(dir, turn_ids, since)
      counts = SessionCounts.new(
        id: summary.id, created_at: summary.created_at, updated_at: summary.updated_at, model_name: summary.model_name,
        delegate: summary.delegate?, chain_link: !summary.continues.to_s.empty?,
        turns: records.map { |t| turn_counts(t, by_turn.fetch(t["id"], []), hosts) }.freeze,
        tool_calls_by_tool: tally(tools), tool_errors_by_tool: tally(tools.select { |r| r["status"] == "error" }),
        blocked: tools.count { |r| r["status"] == "blocked" }, auto_allowed: tools.count { |r| r["guardrail"] },
        mid_turn_lines: lines, steers_by_source: steers, **cards,
        context_window: analytics["context"].is_a?(Hash) ? number(analytics["context"]["window_tokens"]) : nil,
        side_cost: side_cost(analytics["side"]), schedule_id: schedule_id(summary.first_turn_client_id),
        parent_id: word(summary.parent_id), continues: word(summary.continues), project: root && File.basename(root)
      )
      [counts, unreadable + unread_messages + unread_cards]
    end

    # config.yml's hosts, by name ({} with none).
    def configured_hosts
      hosts = ConfigFile.section("hosts")
      hosts.is_a?(Hash) ? hosts : {}
    end

    # The project +project+'s folder is in, else the newest kept session a
    # person started's, else the newest kept session with a root's.
    # @return [Array(String, String, String, nil)] the root, how it was picked,
    #   and its id (nil when it has none), or [nil, nil, nil]
    def pick_root(project, kept, roots, cache)
      unless project.to_s.empty?
        root = ProjectScope.root_for(File.expand_path(project.to_s), cache: cache)
        if root
          found = ProjectScope.project_for(File.expand_path(project.to_s))
          project_id = found&.id if found&.root == root
          return [root, "folder", project_id]
        end
      end
      with_root = kept.select { |s| roots[s.id] }
      newest = with_root.find { |s| person_started?(s) } || with_root.first
      newest ? [roots[newest.id], "newest", newest.project_id] : [nil, nil, nil]
    end

    # A session a person started: not a delegate, and its first prompt's
    # sender is none (an older file, an idle start, a continue, chi send)
    # or the owner's (a web tab, a TUI: ClientId.owner?), also when another
    # session's model passed their words on (forward:).
    def person_started?(summary)
      return false if summary.delegate?

      sender = summary.first_turn_client_id
      sender.nil? || ClientId.owner?(sender) || ClientId.forward?(sender)
    end

    def project_of(root, count) = Project.new(name: File.basename(root), path: Paths.tilde(root), session_count: count)

    def turn_counts(record, tools, hosts)
      status = record["status"].to_s
      cancel = cancel_of(status, record["cancellation_reason"].to_s)
      bundle = record["cancelled_by"].to_s
      bundle = "hook" if bundle.empty?
      TurnCounts.new(
        id: record["id"], started_at: record["started_at"], status: status, cancel: cancel,
        cancel_bundle: cancel == "hook" ? bundle : nil,
        automatic: record["automatic"] == true, model: model_of(record, hosts), cost: cost_of(record),
        tool_calls: tools.size, tool_errors: tools.count { |r| r["status"] == "error" },
        tool_calls_by_tool: tally(tools), tool_errors_by_tool: tally(tools.select { |r| r["status"] == "error" }),
        failure_kind: status == "failed" ? failure_kind(record["failure"]) : nil,
        context_used_tokens: number(record["context_used_tokens"]),
        **RECORD_NUMBERS.to_h { |key| [key, number(record[key.to_s])] },
        tool_ms: tools.sum { |r| number(r["duration_ms"]) || 0 }, waited_ms: tools.sum { |r| waited_ms(r) },
        **RECORD_WORDS.to_h { |key| [key, word(record[key.to_s])] }
      )
    end

    # How long a call stood on an approval (System 1's judging included):
    # what its duration leaves out of its start to its end, to a few ms of
    # rounding. A call cut while its card was open has none: its duration
    # holds the wait.
    def waited_ms(tool)
      duration = number(tool["duration_ms"])
      started = time(tool["started_at"])
      completed = time(tool["completed_at"])
      return 0 unless duration && started && completed

      [((completed - started) * 1000).round - duration, 0].max
    end

    # CANCELS' word for a turn, nil for one that wasn't canceled.
    def cancel_of(status, reason)
      return "interrupted" if reason == INTERRUPTED || status == INTERRUPTED
      return nil unless status == "canceled"
      return "you" if YOU_REASONS.include?(reason)

      reason == "hook" ? "hook" : "other"
    end

    # The record's model, else its model_ref without a configured host's
    # prefix ("main:org/model:Q4" is "org/model:Q4"; "org/model:Q4" stays).
    # nil for a moving word ("main:served": the turn failed before its host
    # named a model).
    def model_of(record, hosts)
      model = record["model"]
      return model if model.is_a?(String) && !model.empty?

      ref = record["model_ref"]
      return nil if !ref.is_a?(String) || ref.empty? || AnsweredModel.moving?(ref)

      ModelRef.split(ref, hosts: hosts).last
    end

    # Reported plus estimated: a generation has one or the other
    # (SessionMetrics::Cost). String keys, as analytics.json reads.
    def cost_of(record) = number(record["cost"]).to_f + number(record["cost_estimate"]).to_f

    # @param failure [Hash, nil] a turn record's failure
    # @return [String] a FAILURE_KINDS word
    def failure_kind(failure)
      failure = {} unless failure.is_a?(Hash)
      by_kind = KIND_FAILURES[failure["error_kind"]]
      return by_kind if by_kind

      line = %w[summary message error_class].map { |key| failure[key] }.find { |v| v.is_a?(String) && !v.strip.empty? }
      return "none" unless line

      line = line.scrub
      FAILURE_RULES.find { |_, pattern| pattern.match?(line) }&.first || "other"
    end

    # The owner's mid-turn lines (input Speaker.of reads as :owner, no turn
    # start) and the plugins' steers by source, whose time is in the window.
    # Only role, kind, source, author, turn_start and the time are looked at.
    # @return [Array(Integer, Hash, Integer)] lines, steers, unreadable files
    def message_counts(id, since)
      messages = SessionMessages.read(Session.session_file(id))
      lines = 0
      steers = Hash.new(0)
      messages.each do |message|
        next unless message.is_a?(Hash)
        next unless (at = time(message[MessageTime::KEY.to_s])) && at >= since

        case message["kind"]
        when Speaker::INPUT_KIND
          # Converted for Speaker alone: most messages of the many files read here are outside the window.
          lines += 1 if Speaker.of(SessionMessages.symbolize(message)) == :owner && !message["turn_start"]
        when Speaker::KIND then steers[message["source"].to_s] += 1
        end
      end
      [lines, steers.to_h.freeze, 0]
    rescue JSON::ParserError, SystemCallError
      [0, {}.freeze, 1]
    end

    # cards.json's approvals by rule and hook notices by bundle in the
    # window, and whether it is at either cap. Read raw (symbol keys, String
    # types), as `chi guardrails replay` reads it; a version other than
    # CardStore's (2) doesn't read.
    # @return [Array(Hash, Integer)] the SessionCounts members, unreadable files
    def card_counts(dir, turn_ids, since)
      path = File.join(dir, Bridge::CardStore::FILE)
      return [empty_cards, 0] unless File.exist?(path)

      data = JSON.parse(File.read(path).force_encoding(Encoding::UTF_8), symbolize_names: true)
      unless data.is_a?(Hash) && data[:version] == Bridge::CardStore::FORMAT_VERSION && data[:entries].is_a?(Array)
        return [empty_cards, 1]
      end

      entries = data[:entries].grep(Hash)
      in_window = entries.select { |entry| entry_in_window?(entry, turn_ids, since) }
      caps = entries.map { |entry| Bridge::CardStore.cap_class(entry) }
      [{ approvals_by_rule: approvals(in_window), hook_notices_by_bundle: hook_notices(in_window),
         cards_at_cap: caps.count(:card) >= Bridge::CardStore::CAPACITY,
         notices_at_cap: caps.count(:notice) >= Bridge::CardStore::CAPACITY }, 0]
    rescue JSON::ParserError, SystemCallError
      [empty_cards, 1]
    end

    def empty_cards
      { approvals_by_rule: {}.freeze, hook_notices_by_bundle: {}.freeze, cards_at_cap: false, notices_at_cap: false }
    end

    # An entry of a windowed turn; a question with no turn id by when it
    # was asked; any other entry without one is left out.
    def entry_in_window?(entry, turn_ids, since)
      return turn_ids.key?(entry[:turn_id]) unless entry[:turn_id].nil?
      return false unless entry[:type] == "question" && entry[:pending_question].is_a?(Hash)

      (at = time(entry[:pending_question][:created_at])) && at >= since
    end

    def approvals(entries)
      rows = Hash.new { |hash, rule| hash[rule] = APPROVAL_COUNTS.to_h { |count| [count, 0] } }
      entries.each do |entry|
        next unless entry[:type] == "question" && entry[:pending_question].is_a?(Hash)

        facts = Guardrails::ApprovalFacts.from_h(entry[:pending_question][:approval])
        next unless facts

        row = rows[facts.rule.to_s.empty? ? NO_RULE : facts.rule.to_s]
        row["asked"] += 1
        answer = entry[:answer]
        next row["unanswered"] += 1 if entry[:cancelled] || !answer.is_a?(Hash)

        index = Array(answer[:selected_indices]).first
        label = SystemOne::ApprovalLabel.choice(index.is_a?(Integer) ? index : nil, Array(facts.scopes))
        row[{ "allow_once" => "once", "allow_wide" => "wide" }.fetch(label, "denied")] += 1
        row["by_parent"] += 1 if answer[:by] == "parent_agent"
      end
      rows.transform_values(&:freeze).freeze
    end

    # Hook notices by bundle (HookLabel.source). A label that is neither a
    # bundle hook's nor one word (a hook's failure line) is skipped, and so
    # are chi's own (CHI_OWN_HOOKS: a model switch's mark, a served follow,
    # a thinking note), which no plugin wrote.
    def hook_notices(entries)
      counts = Hash.new(0)
      entries.each do |entry|
        next unless entry[:type] == "hook_notice"

        label = entry[:hook].to_s
        next if CHI_OWN_HOOKS.include?(label)

        source = HookLabel.source(label)
        next if source == label && (label.empty? || label.match?(/\s/))

        counts[source] += 1
      end
      counts.to_h.freeze
    end

    def side_cost(side)
      return 0.0 unless side.is_a?(Hash)

      number(side["cost_sum"]).to_f + number(side["cost_estimate_sum"]).to_f
    end

    def schedule_id(sender)
      return nil unless sender.is_a?(String) && sender.start_with?(ClientId::SCHEDULE_PREFIX)

      id = sender.delete_prefix(ClientId::SCHEDULE_PREFIX)
      id.empty? ? nil : id
    end

    def tally(records) = records.map { |r| r["tool"].to_s }.tally.freeze

    def hashes(value) = value.is_a?(Array) ? value.grep(Hash) : []

    def number(value) = value.is_a?(Numeric) ? value : nil

    def word(value) = value.is_a?(String) && !value.empty? ? value : nil

    def time(value)
      value.is_a?(String) ? Time.iso8601(value) : nil
    rescue ArgumentError
      nil
    end
  end
end
