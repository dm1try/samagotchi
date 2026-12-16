# frozen_string_literal: true

require_relative "host_registry"

module Samagotchi
  # The hosts' model listings (HostRegistry#list_all_models) as rows a user
  # picks from: GET /api/models and `chi models`. Every name question goes
  # to ModelRef / HostRegistry#resolve; nothing here parses a ref.
  module ModelCatalog
    # host: the host that listed (or declares) the id; ref: the name
    # `--model` takes for it (see .spell); configured: declared under
    # hosts.<name>.models (HostModel.rows); unavailable: a declared id of a
    # host that failed to list its models (still pickable); served: the
    # host's `served` row (ref "host:served", id the one id it lists now).
    Row = Data.define(:host, :id, :ref, :configured, :unavailable, :served) do
      def initialize(host:, id:, ref:, configured: false, unavailable: false, served: false) = super
    end
    # rows: the default host's first, then the others by name, each host's
    # served row first (a host whose own listing names exactly one id:
    # ServedLookup.one_id, never its declared ids), then its declared ids
    # (HostModel.rows; a host that failed keeps only those); warnings:
    # "host: error" per host that failed.
    Listing = Data.define(:rows, :warnings)

    module_function

    # @param results [Hash{String => HostRegistry::HostListing}] list_all_models' answer
    # @param registry [#default_entry, #entries]
    # @return [Listing]
    def listing(results, registry:)
      default_host = registry.default_entry&.name
      rows = []
      warnings = []
      host_rows = HostModel.rows(results, registry.entries)
      results.keys.sort_by { |name| [name == default_host ? 0 : 1, name] }.each do |host|
        error = results[host].error
        warnings << "#{host}: #{error}" if error
        rows << served_row(host, results[host]) if served_id(results[host])
        host_rows.fetch(host, []).each do |row|
          id = row.id
          next if id.strip.empty? || (!row.configured && id.end_with?(":batch"))

          rows << Row.new(host: host, id: id, ref: spell(host, id, default_host), configured: row.configured,
                          unavailable: row.unavailable)
        end
      end
      Listing.new(rows: rows, warnings: warnings)
    end

    # The one id +data+ (a HostListing) lists, nil when it failed or lists
    # none or several: a `served` ref on that host would run on it.
    def served_id(data) = data.error ? nil : ServedLookup.one_id(data.models)

    # +host+'s served row: "host:served" (any host, the default too: one
    # spelling everywhere), running on the id it lists now.
    def served_row(host, data)
      Row.new(host: host, id: served_id(data), ref: "#{host}:#{ServedRef::WORD}", served: true)
    end

    # A listed id as a ref that routes back to its host: bare on the
    # default host (a bare id goes there first), "host:id" elsewhere and for
    # a default-host id with a ':' (bare, "qwen3:8b" would name a host qwen3).
    # '/' doesn't name a host, so "openai/gpt-4o" stays bare.
    def spell(host, id, default_host)
      host == default_host && !id.include?(":") ? id : "#{host}:#{id}"
    end

    # `chi models --format json`'s object. default_host: where bare names
    # go first (its rows are the "default host" group). default: the default's listed
    # row name when it resolves to one, else its resolved ref; default_typed:
    # the alias it was typed as. A row whose name resolves elsewhere (an
    # alias named like the id shadows it) carries shadowed_by; a declared id
    # of a host that failed to list carries unavailable.
    # @param default_name [String, nil] default.model as configured
    # @return [Hash]
    def payload(results, registry:, default_name:)
      listing = listing(results, registry: registry)
      models = listing.rows.map do |row|
        hash = { name: row.ref, host: row.host, id: row.id }
        hash[:configured] = true if row.configured
        hash[:unavailable] = true if row.unavailable
        hash[:served] = true if row.served
        shadow = shadowed_by(row, registry)
        shadow ? hash.merge(shadowed_by: shadow) : hash
      end
      default, typed = default_for(default_name, listing.rows, registry)
      { default: default, default_typed: typed, default_host: registry.default_entry&.name, models: models,
        aliases: aliases(registry, results: results).map { |row| row.slice(:name, :ref, :host) },
        warnings: listing.warnings }
    end

    # The alias (or the ref) that takes +row+'s name elsewhere, or nil
    # (never for a served row: `served` is reserved, no alias takes it).
    def shadowed_by(row, registry)
      return nil if row.served

      target = registry.resolve(row.ref)
      return nil if target.entry.name == row.host && target.bare_model == row.id

      registry.model_ref(row.ref).alias_name || "#{target.entry.name}:#{target.bare_model}"
    end

    def default_for(name, rows, registry)
      return [nil, nil] if name.to_s.strip.empty?

      ref = registry.model_ref(name)
      row = served_default_row(name, rows, registry)
      unless ServedRef.served?(ref)
        target = registry.resolve(name)
        row = rows.find { |r| !r.served && r.host == target.entry.name && r.id.casecmp?(target.bare_model) }
      end
      [row ? row.ref : ref.ref, ref.alias_name ? name.to_s.strip : nil]
    end

    # The served row a served default (`served`, `main:served`, an alias of
    # one) names: its host's, nil when it has none or +name+ isn't served.
    def served_default_row(name, rows, registry)
      return nil unless registry.served?(name)

      host = registry.served_entry(name).name
      rows.find { |r| r.served && r.host == host }
    end

    # GET /api/models' models and default (chi web's picker): the web's own
    # spelling, kept as it was (bare on the default host, "host:id"
    # elsewhere), a served row as "host:served" with served: true and its id.
    # The default the payload names: a served default is its row's name;
    # one no row matches is unshifted ({name:, host: nil, id: name}).
    # @param listing [Listing, nil] nil: the hosts are still listing
    # @return [Array(Array<Hash>, String, nil)] the models and the default
    def web_models(listing, registry:, default:)
      default_host = registry.default_entry&.name
      models = Array(listing&.rows).map do |row|
        model = { name: web_name(row, default_host), host: row.host, id: row.id }
        model[:configured] = true if row.configured
        model[:unavailable] = true if row.unavailable
        model[:served] = true if row.served
        model
      end
      served = default && listing ? served_default_row(default, listing.rows, registry) : nil
      default = served.ref if served
      models.unshift({ name: default, host: nil, id: default }) if default && models.none? { |m| m[:name].casecmp?(default) }
      [models, default]
    end

    # A row's name on chi web: a served row's ref, a default-host id bare,
    # another host's "host:id".
    def web_name(row, default_host)
      return row.ref if row.served

      row.host == default_host ? row.id : "#{row.host}:#{row.id}"
    end

    # config.yml's aliases, each under the host its target goes to: the
    # default host's first, then by host and name.
    def aliases(registry, results: nil)
      default_host = registry.default_entry&.name
      names = begin
        ConfigFile.model_aliases
      rescue StandardError
        {}
      end
      rows = names.keys.filter_map do |name|
        alias_row(name, registry, results)
      end
      rows.sort_by { |row| [row[:host] == default_host ? 0 : 1, row[:host], row[:name]] }
    end

    def alias_row(name, registry, results)
      ref = registry.model_ref(name).ref
      target = registry.resolve(name)
      unknown_host = unknown_alias_host(ref, registry, results)
      host = unknown_host || target.entry.name
      row = { name: name, ref: ref, host: host }
      if results
        listing = results[host]
        if unknown_host
          row[:unknown] = true
        elsif listing&.error
          row[:unavailable] = true
        elsif !listing && host != registry.default_entry&.name
          row[:unknown] = true
        end
      elsif unknown_host
        row[:unknown] = true
      end
      row
    rescue StandardError => e
      Log.warn(:model, "alias_listing_failed", alias: name.to_s, error: e.class.name, msg: e.message.to_s[0, 500])
      ref = ConfigFile.model_aliases.fetch(name, "").to_s
      prefix = ref.split(":", 2).first
      { name: name.to_s, ref: ref, host: prefix.to_s, unknown: true }
    end

    # An unconfigured prefix may also be part of a model id (qwen3:8b).
    # Keep a listed default-host id on that host; otherwise retain the
    # prefix the alias names instead of presenting it as the default host.
    def unknown_alias_host(ref, registry, results)
      prefix, rest = ref.to_s.split(":", 2)
      known_host = registry.entries.keys.any? { |name| name.to_s.casecmp?(prefix.to_s) }
      return nil if rest.to_s.empty? || known_host

      explicit = ConfigFile.unknown_host_prefix(ref, hosts: registry.entries)
      return explicit if explicit
      return nil unless prefix.match?(ConfigFile::HOST_NAME_RE)

      default = registry.default_entry
      listing = default && results&.[](default.name)
      return nil unless listing && listing.error.nil?

      listed = listing&.models&.any? { |model| model.id.casecmp?(ref) }
      declared = default&.models&.key?(ref.downcase)
      prefix unless listed || declared
    end
  end
end
