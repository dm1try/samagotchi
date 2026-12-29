# frozen_string_literal: true

require "samagotchi/git_env"

# A before_tool_call guard against near-misses of protected identifiers in
# a tool call's command or paths: the user's home folder name, login, git
# name and email, the repo name, and any names from config. A local model
# that once misspelled a name in a path keeps copying the wrong spelling;
# a rejection that names the right one breaks the loop.
#
# A token with a shell glob (*?[]{}) is not checked. In "~name" the name
# after "~" is checked. For a name with a digit, a token that differs from
# it only in digits (ISSUE-8932 for ISSUE-8926, run-3 for run-2) is not a
# near miss: numbered siblings, not a misspelling. Nor is the name of a
# worktree of this repository that is there (app-fix-b seen from app-fix-a).
#
# Settings (config.yml, `bundles: known-names:`), all optional:
#   names: [jonathandoe]         names to protect besides the derived ones
#   mode: reject                 reject (default) | correct | ask
#   derive: [home, user, git, repo]   which names to derive (default all);
#                                repo: this checkout's folder name and the
#                                main checkout's
#   ignore: [jondoe]             names never to protect (a real near name)
#   min_length: 6                shorter names and tokens are skipped
#   max_distance: 2              edits allowed; default 1 for a name under
#                                10 characters, 2 otherwise
class KnownNames
  MODES = %w[reject ask correct].freeze
  DERIVATIONS = %w[home user git repo].freeze
  DEFAULT_MIN_LENGTH = 6
  # Splits a command or path into tokens; each token's [-_.] parts are
  # candidates too. Backticks, "$" and "!" split: shell/markdown wrappers
  # and prefixes, not part of a name. "#" and "~" split: in "~name" (that
  # user's home) the name after it is what is checked.
  TOKEN_SPLIT = %r{[/\s"'=:,;|&()<>@~#!$`]+}
  PART_SPLIT = /[-_.]+/
  # Separators at a token's start or end, dropped before it is compared.
  EDGE_SEPARATORS = /\A[-_.]+|[-_.]+\z/
  # A candidate with a shell glob character is not checked: `acme*`
  # is a pattern over the name, not a misspelling of it.
  GLOB = /[*?\[\]{}]/
  ASK_OPTIONS = ["Correct it and run", "Run as is", "Deny"].freeze

  def initialize(settings = {})
    @names = list(settings["names"])
    @ignore = list(settings["ignore"]).map(&:downcase)
    @mode = MODES.include?(settings["mode"].to_s) ? settings["mode"].to_s : "reject"
    derive = settings.key?("derive") ? list(settings["derive"]) & DERIVATIONS : DERIVATIONS
    @derive = derive
    @min_length = [settings["min_length"].to_i, 1].max
    @min_length = DEFAULT_MIN_LENGTH if settings["min_length"].nil?
    max = settings["max_distance"].to_i
    @max_distance = max.positive? ? max : nil
    @git_cache = {}
    @main_cache = {}
  end

  def call(event)
    return unless event.is_a?(Hash) && event[:type] == :before_tool_call

    hit = find_near_miss(event)
    return unless hit

    case @mode
    when "correct" then correct(event, hit)
    when "ask" then ask(event, hit)
    else reject(event, hit)
    end
  rescue StandardError => e
    event[:notify]&.call("known-names failed: #{e.class}: #{e.message}", level: :warn)
  end

  # Damerau-Levenshtein distance (optimal string alignment: an adjacent
  # transposition counts as one edit).
  def self.distance(a, b)
    a = a.to_s
    b = b.to_s
    return b.length if a.empty?
    return a.length if b.empty?

    prev2 = nil
    prev = (0..b.length).to_a
    a.each_char.with_index(1) do |ca, i|
      row = [i]
      b.each_char.with_index(1) do |cb, j|
        cost = ca == cb ? 0 : 1
        best = [prev[j] + 1, row[j - 1] + 1, prev[j - 1] + cost].min
        if i > 1 && j > 1 && ca == b[j - 2] && a[i - 2] == cb
          best = [best, prev2[j - 2] + 1].min
        end
        row << best
      end
      prev2 = prev
      prev = row
    end
    prev.last
  end

  private

  # The first candidate that is a near miss of a known name.
  # @return [Hash, nil] {miss:, name:, distance:, where:}
  def find_near_miss(event)
    names = known_names(event)
    return nil if names.empty?

    siblings = nil
    scan_targets(event).each do |where, text|
      text.split(TOKEN_SPLIT).each do |raw_token|
        next if exempt_whole_token?(raw_token, names)

        option = raw_token.start_with?("-r") ? "-r" : nil
        candidates(raw_token).each do |token|
          next if exempt_candidate?(token, names)
          next if names.key?(token.downcase)

          # "coffee_assistant-" (a prefix search) is the name, not a misspelling.
          candidate = token.gsub(EDGE_SEPARATORS, "")
          down = candidate.downcase
          next if candidate.empty? || names.key?(down)

          names.each do |name_down, name|
            next if camel_case?(candidate, name) || separator_variant?(candidate, name)

            max = @max_distance || (name.length < 10 ? 1 : 2)
            bare = name_down.gsub(EDGE_SEPARATORS, "")
            next if digits_only?(down, bare)
            next if (candidate.length - bare.length).abs > max

            d = self.class.distance(down, bare)
            next unless d.between?(1, max)

            # Asked only here: a git call at a near miss, not at every call.
            siblings ||= worktree_names(event)
            next if siblings.include?(down) || siblings.include?(raw_token.gsub(EDGE_SEPARATORS, "").downcase)

            hit = { miss: candidate, name: name, distance: d, where: where }
            glued_option = option
            if glued_option && candidate.start_with?("r")
              # Prefer the plain name when it is closer: "-relese_kit" is a
              # single-dash misspelling of "release_kit", not a glued -r option.
              option_distance = self.class.distance(raw_token.delete_prefix("-r").downcase, bare)
              glued_option = nil if d < option_distance
            end
            if glued_option
              hit[:option] = glued_option
              hit[:option_token] = raw_token
              replacement = candidate.start_with?("r") ? "r#{name}" : name
              hit[:option_replacement] = raw_token.sub(candidate, replacement)
              hit[:miss] = candidate.start_with?("r") ? candidate.delete_prefix("r") : candidate
            end
            return hit
          end
        end
      end
    end
    nil
  end

  # Skip only a whole token that is exactly -r plus a known name, including
  # the candidates made from its separator parts.
  def exempt_whole_token?(token, names)
    token.start_with?("-r") && names.key?(token.delete_prefix("-r").downcase)
  end

  # A known name followed by a backslash and its suffix is not a typo.
  def exempt_candidate?(candidate, names)
    names.key?(candidate.sub(/\\.*\z/, "").downcase)
  end

  # "CoffeeAssistant" or "coffeeAssistant" for "coffee_assistant": the
  # name's own class or variable form, not a misspelling of it. Only a
  # form with a capital; separator variants are handled separately.
  def camel_case?(candidate, name)
    parts = name.split(PART_SPLIT)
    return false if parts.size < 2

    upper = parts.map(&:capitalize).join
    [upper, upper[0].downcase + upper[1..]].include?(candidate)
  end

  # A different separator between the same letters is also a real form:
  # "coffee-assistant" for "coffee_assistant". Removing all separators is not.
  def separator_variant?(candidate, name)
    return false unless candidate.match?(PART_SPLIT) && name.match?(PART_SPLIT)

    candidate.downcase.gsub(PART_SPLIT, "") == name.downcase.gsub(PART_SPLIT, "") &&
      candidate.count("-_.") == name.count("-_.")
  end

  # "ISSUE-8932" for "ISSUE-8926", "run-3" for "run-2": numbered siblings
  # (tickets, worktrees, versions) aren't misspellings, so a token whose
  # non-digit characters are the name's, in order, passes whatever its
  # digits. Only for a name with a digit: for "johndoe", "johndoe2" (an
  # added digit) is still a near miss. A digit in place of a letter
  # ("j0hndoe") never matches here: its letters differ. Both come in
  # downcased, without edge separators.
  def digits_only?(down, name_down)
    return false unless name_down.match?(/\d/)

    down.delete("0-9") == name_down.delete("0-9")
  end

  # [where, text] pairs to scan: the command, the cwd a command names,
  # each path, and a write/edit call's own path (in case normalisation
  # dropped it). Not file contents.
  def scan_targets(event)
    targets = event[:targets].is_a?(Hash) ? event[:targets] : {}
    call = event[:call].is_a?(Hash) ? event[:call] : {}
    pairs = []
    pairs << ["command", targets[:command].to_s] unless targets[:command].to_s.empty?
    pairs << ["cwd", call[:cwd].to_s] unless call[:cwd].to_s.strip.empty?
    Array(targets[:paths]).each { |path| pairs << ["path", path.to_s] }
    pairs << ["path", call[:path].to_s] if %w[write edit].include?(call[:name].to_s) && !call[:path].to_s.empty?
    pairs
  end

  def candidates(text)
    text.split(TOKEN_SPLIT).flat_map { |token| [token] + token.split(PART_SPLIT) }
        .uniq.select { |c| c.length >= @min_length && !c.match?(GLOB) }
  end

  # downcased name => name as given, minus ignored and short ones
  def known_names(event)
    names = @names + derived_names(event)
    names.each_with_object({}) do |name, acc|
      next if name.length < @min_length

      down = name.downcase
      next if @ignore.include?(down) || acc.key?(down)

      acc[down] = name
    end
  end

  def derived_names(event)
    names = []
    names << File.basename(Dir.home) if @derive.include?("home")
    names << ENV["USER"].to_s if @derive.include?("user")
    context = event[:context].is_a?(Hash) ? event[:context] : {}
    root = context[:repo_root].to_s
    names.push(File.basename(root), main_name(root)) if @derive.include?("repo") && !root.empty?
    names.concat(git_names(root)) if @derive.include?("git") && !root.empty?
    names.map { |name| name.to_s.strip }.reject(&:empty?)
  rescue StandardError
    names
  end

  # The main checkout's folder name, from any of its worktrees; "" for a bare
  # repository. One git call per repo root.
  def main_name(root)
    @main_cache[root] ||= begin
      main = worktrees(root).first.to_s
      File.exist?(File.join(main, ".git")) ? File.basename(main) : ""
    end
  end

  # The folder names, downcased, of the session's repository's checkouts
  # that are there now (one made earlier in this session counts).
  def worktree_names(event)
    root = event.dig(:context, :repo_root).to_s
    return [] if root.empty?

    worktrees(root).select { |dir| File.directory?(dir) }.map { |dir| File.basename(dir).downcase }
  end

  # Every checkout git knows of the repository at +root+, the main one first.
  def worktrees(root)
    git(root, "worktree", "list", "--porcelain").scan(/^worktree (.+)$/).flatten
  end

  # The words of git's user.name and the local part of user.email, one
  # git call per repo root.
  def git_names(root)
    @git_cache[root] ||= begin
      name = git_config(root, "user.name")
      email = git_config(root, "user.email")
      name.split(/\s+/) + [email.split("@").first.to_s]
    end
  end

  def git_config(root, key) = git(root, "config", "--get", key)

  def git(root, *args)
    IO.popen(Samagotchi::GitEnv::UNSET, ["git", "-C", root, *args], err: File::NULL, &:read).to_s.strip
  rescue StandardError
    ""
  end

  def reject(event, hit)
    tool = event[:call].is_a?(Hash) ? event[:call][:name] : nil
    edits = hit[:distance] == 1 ? "1 edit" : "#{hit[:distance]} edits"
    advice_name = hit[:option_replacement] || hit[:name]
    event[:guardrail]&.deny!(
      "\"#{hit[:miss]}\" in the #{hit[:where]} is #{edits} away from the known name \"#{hit[:name]}\"",
      source: "hook known_names, bundle known-names",
      advice: "Retry with \"#{advice_name}\". If \"#{hit[:miss]}\" is really what you meant, say so to the user instead of retrying."
    )
    event[:notify]&.call("rejected #{tool}: \"#{hit[:miss]}\" looks like \"#{hit[:name]}\"")
  end

  # Tools whose content is file text: it is left as written.
  FILE_TEXT_TOOLS = %w[write memory_write].freeze

  # The same call with the near miss replaced (whole tokens, everywhere it
  # appears in the command or read path (content), the path and the cwd).
  # Not in file text: a write's content, an edit's old and new text.
  def correct(event, hit)
    call = event[:call]
    miss = hit[:option] ? hit[:option_token] : hit[:miss]
    replacement = hit[:option] ? hit[:option_replacement] : hit[:name]
    pattern = /(?<![A-Za-z0-9])#{Regexp.escape(miss)}(?![A-Za-z0-9])/
    fixed = call.dup
    keys = FILE_TEXT_TOOLS.include?(call[:name].to_s) ? %i[path cwd] : %i[content path cwd]
    keys.each do |key|
      next unless fixed[key].is_a?(String)

      fixed[key] = fixed[key].gsub(pattern, replacement)
    end
    event[:call] = fixed
    event[:notify]&.call("corrected \"#{hit[:miss]}\" → \"#{hit[:name]}\" in #{call[:name]}")
  end

  def ask(event, hit)
    tool = event[:call].is_a?(Hash) ? event[:call][:name] : nil
    answer = event[:ask_user]&.call(
      question: "#{tool}: #{event[:params]}\n\"#{hit[:miss]}\" looks like a misspelling of \"#{hit[:name]}\".",
      options: ASK_OPTIONS, header: "known-names"
    )
    choice = answer.is_a?(Hash) ? Array(answer[:selected]).first.to_s : ""
    case choice
    when ASK_OPTIONS[0] then correct(event, hit)
    when ASK_OPTIONS[1] then nil
    else reject(event, hit)
    end
  end

  def list(value)
    Array(value).map { |name| name.to_s.strip }.reject(&:empty?)
  end
end

# The host loads one KnownNames, built once from config.yml
# `bundles: known-names:` when the plugin loads, on before_tool_call at
# priority 50. A raise in the handler is logged and the call goes on;
# KnownNames#call turns its own errors into a notice first.
class Plugin
  PRIORITY = 50

  def initialize(settings = {})
    @names = KnownNames.new(settings)
  end

  def register(chi)
    chi.on(:before_tool_call, priority: PRIORITY) { |event, _ctx| @names.call(event) }
  end
end
