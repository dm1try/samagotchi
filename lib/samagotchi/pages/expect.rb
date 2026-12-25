# frozen_string_literal: true

require "digest"
require "time"
require_relative "../pages"
require_relative "../archive_store"
require_relative "../context_change"
require_relative "../context_sources"
require_relative "../log"
require_relative "../session"

module Samagotchi
  module Pages
    # A session that expects its user to press a choice on a page
    # (`chi page expect`, docs/internals/pages.md): a held pushed source of
    # that session (ContextSources::Source#expects), page-NAME, and no other
    # record. chi web pushes the page's choices into it after a run of its
    # own, and the session's worker gives them as one note before the next
    # turn (ContextAbsorber).
    module Expect
      # How long after `chi page expect` a press still counts.
      SECONDS = 24 * 60 * 60
      SOURCE_PREFIX = "page-"
      # A source's name is as long as a page's (ContextSources::NAME_RE).
      SOURCE_MAX = 40
      DIGEST_CHARS = 8

      # Why a session can't expect a choice on a page.
      class Refused < Pages::Error; end

      # A session that expects one now.
      Waiting = Data.define(:id, :title)

      # One push at a time: the page is read and written to the sessions as
      # one step, so two quick runs end with the newer choices.
      PUSHING = Mutex.new
      private_constant :PUSHING

      module_function

      # The source's name for page +name+: a long one is cut and ends with a
      # digest (the source keeps the page's full name).
      def source_name(name)
        full = "#{SOURCE_PREFIX}#{Pages.check_name!(name)}"
        return full if full.size <= SOURCE_MAX

        "#{full[0, SOURCE_MAX - DIGEST_CHARS - 1]}-#{Digest::SHA256.hexdigest(name)[0, DIGEST_CHARS]}"
      end

      # Starts it for a session, or starts it again: from the choices the
      # page shows now, for SECONDS.
      # @return [ContextSources::Source] its #expects text is those choices
      # @raise [Missing, Refused] no such page, one that never ran, no choices
      # @raise [ContextSources::Invalid] the session is being continued, or
      #   has a source of the name that isn't this
      def start(name, session_id:, why: nil, state_dir: Session.default_state_dir)
        source = source_name(name)
        raise Missing, name unless Pages.exists?(name)

        page = Store.read(name)
        raise Refused, "page #{name} never ran: run it first (chi page run #{name})" unless page.ran_at

        fetched = choices(page) or raise Refused, "page #{name} has no choices, so there is nothing to press"
        own = ContextSources.session_location(session_id, state_dir: state_dir)
        ContextChange.under(session_id, state_dir: state_dir) do
          own.expect(ContextSources::Source.new(name: source, cmd: nil, every_seconds: nil, hint: nil,
                                                why: ContextSources.one_line(why, ContextSources::LINE_MAX_CHARS), scope: own.scope, added_by: "agent", created_at: nil),
                     page: name, fetched: fetched)
        end
      end

      # @return [Boolean] whether the session expected one
      def stop(name, session_id:, state_dir: Session.default_state_dir)
        own = ContextSources.session_location(session_id, state_dir: state_dir)
        source = source_name(name)
        return false unless own.source(source)&.expects

        ContextChange.under(session_id, state_dir: state_dir) { own.remove(source) }
      end

      # The sessions that expect a choice on page +name+ now: not an
      # archived one (a continued one is), nor one started over SECONDS ago.
      # @return [Array<Waiting>] by id
      def sessions(name, state_dir:, now: Time.now)
        root = File.join(ContextSources.root(state_dir: state_dir), "sessions")
        file = "#{source_name(name)}.json"
        Dir.glob(File.join("*", file), base: root).sort.filter_map do |path|
          waiting(File.dirname(path), name, state_dir, now)
        end
      end

      # The page's choices as stored now, pushed to each session that expects
      # one. Best effort: a session that can't take it is a log line.
      # @param access [SessionAccess::Local]
      def push(name, access:, state_dir:)
        waiting = sessions(name, state_dir: state_dir)
        return if waiting.empty?

        PUSHING.synchronize do
          fetched = choices(Store.read(name))
          waiting.each { |session| push_to(session.id, name, fetched, access) } if fetched
        end
      end

      # A page's choices as a source's text, a line per param by its labels
      # ("Period: 30 days"), and as its summary, the same in one line.
      # @return [ContextSources::Fetched, nil] nil for a page with none
      def choices(page)
        lines = page.params.map do |param|
          chosen = param["choices"].find { |choice| choice["value"] == param["value"] }
          ContextSources.one_line("#{param["label"] || param["name"]}: #{chosen ? chosen["label"] : param["value"]}",
                                  ContextSources::SUMMARY_MAX_CHARS)
        end
        return nil if lines.empty?

        ContextSources::Fetched.new(text: lines.join("\n"), wake: false, hint: nil,
                                    summary: ContextSources.one_line(lines.join(", "), ContextSources::SUMMARY_MAX_CHARS))
      end

      def waiting(id, name, state_dir, now)
        return nil unless Session.valid_id?(id)

        own = ContextSources.session_location(id, state_dir: state_dir)
        source = own.source(source_name(name))
        return nil unless source&.expects&.page == name && now - Time.iso8601(source.created_at.to_s) < SECONDS
        return nil if own.muted?(source.name) || ArchiveStore.archived?(Session.session_dir(id, state_dir: state_dir))

        Waiting.new(id: id, title: Session.load(id, state_dir: state_dir, messages: false).display_title)
      rescue ArgumentError, SystemCallError
        nil
      end

      def push_to(id, name, fetched, access)
        require_relative "../context_command"
        target = ContextCommand::Target.new(session_id: id, project_root: nil, cwd: nil, label: id[0, 8])
        pushed = access.context_push(target, source_name(name), fetched)
        return if pushed.status == :pushed

        Log.info(:context, "page_choice_not_pushed", sid: id, page: name, why: pushed.status)
      rescue StandardError => e
        Log.warn(:context, "page_choice_push_failed", sid: id, page: name, error: e.class.name, msg: e.message.to_s[0, 200])
      end

      private_class_method :waiting, :push_to
    end
  end
end
