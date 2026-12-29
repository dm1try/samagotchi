# frozen_string_literal: true

require "time"
require "uri"
require_relative "../installed_bundles"
require_relative "../log"
require_relative "../plugin/loader"
require_relative "../plugin/reload_words"
require_relative "../plugin/start_lines"
require_relative "../session_paths"
require_relative "../shown_text"
require_relative "../worker_link"

module Samagotchi
  module SelfReport
    # `chi self plugins [NAME]`: what runs in the plugins of the session
    # this chi runs in, asked from its own worker (Bridge GET /plugins,
    # Plugin::Runtime#state), in the agent's words; and the `plugins` row of
    # plain `chi self`. It never guesses: without an answer it prints the
    # bundles on disk and one line saying why (no session, an older worker,
    # a one-turn run, a worker that didn't answer).
    # The session id a command of an execute runs under
    # (Tools::Builtins.parent_env; "chi" for an Engine with no session):
    # chi self's and chi self plugins' one name for it.
    PARENT_SESSION_ENV = "SAMAGOTCHI_PARENT_SESSION"

    module Plugins
      # How long to wait for the worker's answer: it answers in milliseconds,
      # even mid-turn; a worker that takes longer is said not to answer.
      READ_TIMEOUT = 2
      NAME = Plugin::ReloadWords::NAME
      SHOWN = Plugin::ReloadWords::SHOWN

      # What the ask found: +kind+ :rows (+body+ the worker's answer, string
      # keys), :no_session, :older, :one_turn or :no_answer (+detail+ why).
      Answer = Data.define(:kind, :body, :detail) do
        def initialize(kind:, body: nil, detail: nil) = super
      end

      LINES = {
        no_session: "not run inside a chi session: these are the plugins on disk, which a session's worker loads at its " \
                    "start (inside a session, chi self plugins says what its worker runs)",
        older: "this session's worker can't say what it runs (it is older than this chi): ask the user to restart the " \
               "session (or to type #{NAME} there for the list)".freeze,
        one_turn: "a one-turn run loads the installed plugins at its start"
      }.freeze

      module_function

      # The text of `chi self plugins [NAME]`.
      # @param bundle [String, nil] one bundle's row and its kept versions
      # @return [String]
      def text(bundle = nil, env: ENV)
        answer = ask(env: env, bundle: bundle)
        return worker_text(answer.body, bundle) if answer.kind == :rows

        line = LINES.fetch(answer.kind) do
          "this session's worker didn't answer (#{answer.detail}): the list below is what is on disk, not what it runs"
        end
        [line, disk_text(bundle)].join("\n")
      end

      # Plain `chi self`'s row, nil unless a worker answers and something
      # differs from the installed versions: "22 loaded in this worker, 1
      # trial, 1 marked failed (chi self plugins lists them)".
      # @return [String, nil]
      def summary(env: ENV)
        answer = ask(env: env)
        return nil unless answer.kind == :rows

        rows = answer.body["plugins"]
        running = rows.select { |row| row["state"] == "running" }
        notes = [counted(running.count { |row| trial?(row) }, "trial"),
                 counted(running.count { |row| !trial?(row) && behind?(row) }, "not the version on disk", plural: false),
                 counted(running.count { |row| row["failure"] }, "marked failed", plural: false),
                 counted(rows.count { |row| row["state"] == "failed_to_load" }, "failed to load", plural: false)].compact
        return nil if notes.empty?

        "#{running.size} loaded in this worker, #{notes.join(", ")} (chi self plugins lists them)"
      end

      # Ask the worker of the session in +env+.
      # @return [Answer]
      def ask(env: ENV, bundle: nil)
        id = env[PARENT_SESSION_ENV].to_s.strip
        return Answer.new(kind: :no_session) if id.empty? || id == "chi" || !SessionPaths.valid_id?(id)

        link = WorkerLink.resolve(SessionPaths.session_dir(id, state_dir: SessionPaths.default_state_dir(env: env)), unlink: false)
        return asked(link, id, bundle) if link.live?
        return Answer.new(kind: :one_turn) if link.owner&.tui?

        Answer.new(kind: :no_answer, detail: link_detail(link))
      rescue StandardError => e
        Log.warn(:plugins, "self_plugins_ask_failed", error: e.class.name, msg: e.message.to_s[0, 300])
        Answer.new(kind: :no_answer, detail: "#{e.class}: #{e.message}"[0, 200])
      end

      def asked(link, id, bundle)
        return Answer.new(kind: :older) unless link.features.include?(WorkerLink::PLUGINS_FEATURE)

        path = bundle ? "plugins?#{URI.encode_www_form(bundle: bundle)}" : "plugins"
        status, body = link.client(id, read_timeout: READ_TIMEOUT).get(path)
        return Answer.new(kind: :rows, body: body) if status == 200 && body.is_a?(Hash) && body["plugins"].is_a?(Array)

        Answer.new(kind: :no_answer, detail: status ? "HTTP #{status}" : "no reply in #{READ_TIMEOUT} s")
      end

      def link_detail(link)
        case link
        when WorkerLink::Starting then "it is starting"
        when WorkerLink::Leaving then "it is leaving"
        when WorkerLink::Skew then "it is a newer chi's"
        else "no worker runs it"
        end
      end

      # -- the worker's answer ------------------------------------------

      def worker_text(body, bundle)
        rows = body["plugins"]
        rows = rows.select { |row| row["bundle"] == bundle } if bundle
        if bundle && rows.empty?
          none = "no plugin named #{bundle} runs in this session's worker or is installed"
          # A test bundle taken out (plan J1) leaves its kept versions.
          return none if Array(body["versions"]).empty?

          return [none, *versions_lines(bundle, body["versions"], installed: false)].join("\n")
        end
        return "this session's worker runs no plugins, and no installed bundle has one" if rows.empty?

        lines = ["plugins in this session's worker:", *rows.flat_map { |row| row_lines(row, names: !bundle.nil?) }]
        lines.concat(versions_lines(bundle, body["versions"], installed: !rows.first["installed"].nil?)) if bundle
        lines.join("\n")
      end

      def row_lines(row, names: false)
        ["- #{row_head(row)}", "  can #{row["out"] ? "load" : "reload"}: #{reload_words(row)}", waiting_line(row), *(names ? name_lines(row) : [])].compact
      end

      # The most names of one kind `chi self plugins NAME` shows.
      NAMES_SHOWN = 40

      # What the running version registered at its load, by name (plan C3:
      # the row's names; none from an older worker's row, which has no
      # key). A plugin with init tasks may register more after its load.
      def name_lines(row)
        names = row["names"]
        return [] unless names.is_a?(Hash) && !names.empty?

        registered = row["registered"]
        lines = names.map do |kind, list|
          total = registered.is_a?(Hash) && registered.key?(kind) && count_kind?(kind) ? registered[kind] : nil
          "#{kind_words(kind)}: #{shown_names(Array(list), total: total)}"
        end
        return lines.map { |line| "  #{line}" } unless names.key?("inits")

        ["  registered at load:", *lines.map { |line| "    #{line}" }]
      end

      # The first NAMES_SHOWN of +list+, then how many more the list has;
      # each name on one line as its bytes are (ShownText.escape).
      def shown_names(list, total: nil)
        shown = list.first(NAMES_SHOWN).map { |name| ShownText.escape(name) }
        more = total.is_a?(Numeric) ? total - shown.size : list.size - shown.size
        more.positive? ? "#{shown.join(", ")}, …and #{more} more" : shown.join(", ")
      end

      def count_kind?(kind)
        %w[commands tools prompt_sections toolkits peers audiences judgments services inits].include?(kind)
      end

      # The agent's approved switch that waits for its turn's end (plan D).
      def waiting_line(row)
        waiting = row["waiting"] or return nil
        what = waiting["form"].to_s == "out" ? "going out" : waiting["hash"].to_s[0, SHOWN]
        "  #{row["bundle"]}: #{what} waits for the turn's end (the agent asked; the user approved)"
      end

      def row_head(row)
        name = row["bundle"]
        case row["state"]
        when "not_loaded"
          return "#{name}: out of this session (config.yml's bundle.on_demand when it was created)" if row["out"]

          # Not on disk at all (ReloadCheck's unknown: no standing, nothing
          # running): a test bundle the agent's approved switch waits to
          # load (plan D), not one installed after the worker started. A
          # waiting name whose bundle is on disk without a plugin (or
          # unreadable) has no "installed" either; its reason says why.
          if row["installed"].nil? && row.dig("reload", "why") == "unknown"
            return "#{name}: not loaded yet (a test bundle, not installed)"
          end

          "#{name}: not loaded in this worker (installed after it started)"
        when "failed_to_load" then "#{name}: failed to load in this worker#{load_failure(row["failure"])}"
        else running_head(row)
        end
      end

      def running_head(row)
        hash = row["hash"].to_s
        parts = ["#{row["bundle"]}@#{hash[0, SHOWN]}, #{origin_words(row["origin"], installed: !row["installed"].nil?)}"]
        disk = row.dig("installed", "hash")
        parts << if row["installed"].nil? && row.dig("origin", "kind") == "folder" then "not installed" # a test bundle (plan J1)
                 elsif row["installed"].nil? then "not installed with a plugin now"
                 elsif disk && disk != hash then "on disk #{disk[0, SHOWN]}"
                 end
        failure = row["failure"]
        parts << "marked failed (#{failure["hook"]}: #{failure["error"]})" if failure && failure["kind"] == "hook"
        parts << "ran #{row["left"][0, SHOWN]} until its last worker left" if row["left"]
        parts.compact.join("; ")
      end

      def load_failure(failure)
        return "" unless failure && failure["kind"] == "load"

        " (#{failure["reason"]}#{" at #{failure["location"]}" if failure["location"]})"
      end

      def origin_words(origin, installed: true)
        Plugin::ReloadWords.origin_words(origin && Plugin::Origin.new(kind: origin["kind"].to_sym, path: origin["path"]),
                                         installed: installed)
      end

      # The row's reload key (Plugin::ReloadCheck's answer) in words.
      def reload_words(row)
        reload = row["reload"] || {}
        name = row["bundle"]
        if reload["can"] && row["out"]
          return "yes (the user types /bundle #{name}; the agent asks with plugin_reload)"
        end

        if reload["can"]
          back = row["back"] ? "; --back loads #{row["back"][0, SHOWN]}" : ""
          return "yes (the user types #{NAME} #{name}; the agent asks with plugin_reload#{back})"
        end

        "no, #{refusal_words(reload["why"], reload["detail"], name)}"
      end

      def refusal_words(why, detail, name)
        case why
        when "removed" then "it was uninstalled after this worker started: a session restart drops it"
        # Plan J2: a plugin from the start or an install, uninstalled since.
        when "out_only"
          "it was uninstalled after this worker started: the user's #{NAME} #{name} --out takes it out, or the " \
            "agent asks with plugin_reload(out: true) (a session restart drops it too)"
        when "reserved" then "it has one of chi's own names, which no plugin loads under"
        when "not_at_start" then "it was installed after this worker started: a session restart loads it"
        when "no_plugin" then "its installed bundle has no plugin: a session restart drops it"
        when "refused" then "its installed bundle can't be read (#{detail})"
        when "out_of_scope" then "a change needs a session restart (#{Array(detail).map { |key| kind_words(key) }.join(", ")})"
        when "no_reload" then "the plugin says it can't be reloaded on the fly (#{detail})"
        when "guard"
          return "it is a required plugin that failed at this worker's start: a session restart loads it" if detail == "failed_at_start"

          "a change needs a session restart (a guard)"
        # No standing and nothing of it running: a folder brings it in.
        when "unknown"
          "nothing of it runs here: a folder loads with the user's #{Plugin::ReloadWords.way(name, :from, agent: false)} " \
            "or the agent's #{Plugin::ReloadWords.way(name, :from, agent: true)}"
        else detail.nil? || detail.to_s.empty? ? why.to_s : "#{why} (#{detail})"
        end
      end

      # A kind's words, plural ("init tasks"); a key this chi has no words
      # for (a newer worker's) as it is, "_" as a space.
      def kind_words(key)
        word = Plugin::ReloadWords::COUNT_WORDS[key.to_s.to_sym]
        word ? "#{word}s" : key.to_s.tr("_", " ")
      end

      def versions_lines(bundle, versions, installed: true)
        versions = Array(versions)
        return ["this worker kept no version of #{bundle}"] if versions.empty?

        count = "#{versions.size} version#{"s" unless versions.size == 1}"
        ["#{bundle}: #{count} kept in this worker, the newest run first:",
         *versions.map { |version| "- #{version["hash"].to_s[0, SHOWN]} #{version_words(bundle, version, installed).join(", ")}" }]
      end

      # What a kept version is, in /reload NAME --list's order.
      def version_words(bundle, version, installed)
        words = []
        words << version["state"] if %w[running loaded].include?(version["state"])
        failure = version["failure"]
        words << "failed (#{failure["hook"]}: #{failure["error"]})" if failure
        words << "refused (#{version["refused"]})" if version["refused"]
        if version["asked"]
          words << "a question is open for the user (`#{NAME} #{bundle} --to #{version["hash"].to_s[0, SHOWN]} --yes` applies it)"
        end
        words << "read, never loaded" if words.empty?
        words << "its bytes dropped" if version["dropped"]
        words << origin_words(version["origin"], installed: installed)
        words << "ran #{ran_time(version["ran_at"])}" if version["ran_at"]
        words
      end

      def ran_time(iso)
        Time.iso8601(iso).localtime.strftime("%H:%M:%S")
      rescue ArgumentError
        iso
      end

      # -- the disk -------------------------------------------------------

      # The installed bundles with a plugin (or +bundle+ alone): version,
      # the installed plugin's hash, a --dev link's folder.
      def disk_text(bundle = nil)
        standings = InstalledBundles.standings(holding: :plugin).to_a
        standings = standings.select { |standing| standing.name == bundle } if bundle
        return "no installed bundle named #{bundle} has a plugin" if bundle && standings.empty?
        return "no installed bundle has a plugin" if standings.empty?

        ["plugins installed on disk:", *standings.map { |standing| "- #{disk_line(standing)}" }].join("\n")
      end

      def disk_line(standing)
        return "#{standing.name}: can't be read (#{standing.refusal.text})" if standing.unreadable?

        record = standing.record
        hash = Plugin::StartLines.installed_hash(standing.name)
        line = "#{standing.name} #{record.version || "?"}#{", plugin #{hash[0, SHOWN]}" if hash}"
        line += " (linked from #{record.source}, --dev)" if record.dev
        line += " (#{standing.refusal.text})" if standing.too_new?
        line
      end

      def trial?(row) = row.dig("origin", "kind") == "folder"

      def behind?(row)
        disk = row.dig("installed", "hash")
        disk && disk != row["hash"]
      end

      def counted(count, word, plural: true)
        return nil unless count.positive?

        "#{count} #{word}#{"s" if plural && count != 1}"
      end
    end
  end
end
