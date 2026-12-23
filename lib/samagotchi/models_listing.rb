# frozen_string_literal: true

require_relative "config"
require_relative "host_model"
require_relative "served_lookup"
require_relative "served_ref"

module Samagotchi
  # /models: every host's models as text. Loaded on first use
  # (SessionCommands autoloads it).
  class ModelsListing
    # A remote catalog has hundreds of ids (OpenRouter ~380): plain /models
    # shows this many per host; /models <text> lists every match.
    MODELS_PER_HOST = 20

    # @param registry [HostRegistry]
    def initialize(registry)
      @registry = registry
    end

    # @param filter [String] only ids containing it (any case); "" lists
    #   up to MODELS_PER_HOST per host
    # @return [String]
    def text(filter = "")
      needle = filter.downcase
      # Aggregate across all hosts (lazy discovery, skip-on-error)
      results = @registry.list_all_models
      return "no hosts configured" if results.nil? || results.empty?

      aliases = ConfigFile.model_aliases
      by_model = Hash.new { |h, k| h[k] = [] }
      # A bare alias shows next to its id on every host, a host:model one
      # only under its host.
      aliases.each do |alias_name, model_id|
        host, bare = @registry.parse_qualified_model(model_id)
        by_model[host ? "#{host}:#{bare}".downcase : model_id.downcase] << alias_name
      end
      by_model.each_value { |v| v.uniq!; v.sort! }

      seen = Set.new
      lines = []
      host_rows = HostModel.rows(results, @registry.entries)
      # Sort hosts for deterministic output
      results.keys.sort.each do |hname|
        data = results[hname]
        host_label = "#{hname} (#{data.host}:#{data.port})"
        # Declared ids (hosts.<name>.models) first, as "(config)", never cut
        # by MODELS_PER_HOST; a host that failed keeps only those, as
        # "(config, host down)" under its unreachable line.
        rows = host_rows.fetch(hname, [])
        if data.error
          lines << "#{host_label} — unreachable: #{data.error}"
          next if rows.empty?
        elsif rows.empty?
          lines << "#{host_label} — no models discovered"
          next
        end
        declared = []
        shown = []
        batch_variants = batch_variant_ids(rows, needle)
        rows.each do |row|
          identifier = row.id.to_s.empty? ? "unknown" : row.id
          seen << identifier.to_s.downcase
          # also track host-qualified seen for orphan logic
          seen << "#{hname}:#{identifier}".downcase
          next if !row.configured && batch_variants.include?(identifier)
          next unless needle.empty? || identifier.to_s.downcase.include?(needle)

          (row.configured ? declared : shown) << [row, identifier]
        end
        served_line = served_models_line(hname, data, by_model, needle)
        next if declared.empty? && shown.empty? && !served_line

        lines << "#{host_label}:" unless data.error
        lines << served_line if served_line
        hidden = needle.empty? ? [shown.size - MODELS_PER_HOST, 0].max : 0
        (declared + shown.first(shown.size - hidden)).each do |row, identifier|
          raw = row.info&.raw || {}
          raw_status = raw["status"] || raw[:status]
          status = raw_status.is_a?(Hash) ? (raw_status["value"] || raw_status[:value] || raw_status["status"] || raw_status[:status]) : raw_status
          status = ["config", status].reject { |s| s.to_s.empty? }.join(", ") if row.configured
          status = "#{status}, host down" if row.unavailable
          base = status.to_s.empty? ? "  #{identifier}" : "  #{identifier} (#{status})"
          alias_list = (by_model[identifier.to_s.downcase] || []) + (by_model["#{hname}:#{identifier}".downcase] || [])
          alias_list.uniq!
          lines << (alias_list.empty? ? base : "#{base} (alias: #{alias_list.join(", ")})")
        end
        batch = batch_variants.count { |id| needle.empty? || id.downcase.include?(needle) }
        batch_note = "#{batch} :batch variant#{"s" unless batch == 1}"
        if hidden.positive?
          more = batch.positive? ? "#{hidden} more, plus #{batch_note}" : "#{hidden} more"
          lines << "  … and #{more}; /models <text> lists the ids containing <text>"
        elsif batch.positive?
          lines << "  … plus #{batch_note}; /models :batch lists them"
        end
      end
      # Warnings for unreachable hosts are already in lines; no failover
      # A served target (main:served) is no orphan: it names no listed id.
      orphans = aliases.reject do |_, model_id|
        @registry.served?(model_id) || seen.include?(model_id.downcase) || seen.include?(@registry.parse_qualified_model(model_id).last.downcase)
      end
      unless orphans.empty? || !needle.empty?
        lines << ""
        lines << "orphan aliases (target not discovered):"
        orphans.sort.each { |alias_name, model_id| lines << "  #{alias_name} -> #{model_id}" }
      end
      lines = [needle.empty? ? "no models discovered" : "no model ids contain #{filter.inspect}"] if lines.empty?
      lines.join("\n")
    rescue StandardError => e
      "unable to list models: #{e.message}"
    end

    private

    # A host's served row for /models ("  served → q8 (alias: splash)"):
    # only when its own listing names exactly one id (ServedLookup.one_id),
    # and +needle+ is blank or in `served` or the id; nil otherwise. An
    # alias of host:served (or of a bare `served`, on the default host)
    # shows on it.
    def served_models_line(hname, data, by_model, needle)
      id = data.error ? nil : ServedLookup.one_id(data.models)
      return nil unless id && (needle.empty? || ServedRef::WORD.include?(needle) || id.downcase.include?(needle))

      # by_model's keys are downcased (the registry downcases host names too).
      aliases = by_model.fetch("#{hname}:#{ServedRef::WORD}".downcase, [])
      aliases += by_model.fetch(ServedRef::WORD, []) if hname == @registry.default_entry&.name
      base = "  #{ServedRef::WORD} → #{id}"
      aliases.empty? ? base : "#{base} (alias: #{aliases.uniq.join(", ")})"
    end

    # OpenRouter lists a "<id>:batch" variant next to many ids (71 of 457 on
    # 2026-09-23), which only repeats the model. The ids of such variants
    # whose plain id is listed too, unless the filter asks for batch.
    def batch_variant_ids(models, needle)
      return Set.new if needle.include?("batch")

      # Any case: a declared id keeps its own spelling (HostModel.rows).
      ids = models.map { |entry| entry.id.to_s }
      plain = ids.to_set(&:downcase)
      ids.select { |id| id.downcase.end_with?(":batch") && plain.include?(id.downcase.delete_suffix(":batch")) }.to_set
    end
  end
end
