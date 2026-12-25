# frozen_string_literal: true

# Project catalog root and folder-source moves after a marked folder moves.
class Plugin
  PROJECT_DOCS_NOTE = /\Aproject-docs: (.+) has no git work tree, /

  private

  # Write root last and never write unchanged data.
  def follow_root(catalog, ctx)
    return unless catalog.kind == :project

    new = ctx.project.root
    return if new.nil? || !root_change?(catalog.load, new)

    catch(:knowledge_root_unchanged) do
      catalog.update do |data|
        throw :knowledge_root_unchanged unless root_change?(data, new)
        old = old_root(data)
        if old && old != new
          data["sources"].each do |source|
            location = source["location"].to_s
            next unless source["kind"] == FOLDER_KIND &&
                        (location == old || location.start_with?("#{old}/"))

            to = new + location.delete_prefix(old)
            next unless File.directory?(to) && inside_root?(to, new)
            next if FolderAdapter.refusal(to, project: ctx.project)
            next if data["sources"].any? { |other| other["name"] != source["name"] && other["location"] == to }

            source.merge!("location" => to, "gen" => SecureRandom.hex(6))
            source.delete("refreshed_at")
          end
          data["notes"].map! do |note|
            note.sub(PROJECT_DOCS_NOTE) do
              Regexp.last_match(1) == old ? "project-docs: #{new} has no git work tree, " : note
            end
          end
        end
        data["root"] = new
      end
    end
  end

  def old_root(data)
    data["root"] || data["sources"].filter_map { |source| source["project_root"] }.first ||
      data["notes"].filter_map { |note| note[PROJECT_DOCS_NOTE, 1] }.first
  end

  def root_change?(data, new)
    old = old_root(data)
    unchanged = (data["root"] && old == new) ||
                (old && old != new && File.directory?(old) && File.realpath(old) != new)
    !unchanged
  rescue SystemCallError
    false
  end

  def inside_root?(location, root)
    real = File.realpath(location)
    real_root = File.realpath(root)
    real == real_root || real.start_with?("#{real_root}/")
  rescue SystemCallError
    false
  end

  # Warn once per worker for a selected folder that is not a directory;
  # participants never get this notice.
  def warn_missing_sources(selected, sources, catalog, ctx)
    return unless ctx.turn_author.nil?

    names = selected.to_h { |source| [source["name"], true] }
    sources.each do |source|
      next unless names[source["name"]] && source["kind"] == FOLDER_KIND
      next if source["last_error"].to_s.empty? || File.directory?(source["location"].to_s)

      key = [catalog.dir, source["name"], source["location"]]
      first = @mutex.synchronize do
        next false if @warned_missing[key]

        @warned_missing[key] = true
        true
      end
      next unless first

      progress = if source["refreshed_at"]
                   "results are from #{Time.at(source["refreshed_at"].to_i).strftime("%d %b %Y")}."
                 else
                   "nothing from it is indexed."
                 end
      declared = ctx.respond_to?(:declared_tools) ? ctx.declared_tools : []
      tools = if declared.include?(REMOVE)
                ""
              else
                " (chi needs its tools for that: /toolkit add knowledge_remove knowledge_add)"
              end
      ctx.notify("source #{source["name"]}: folder #{source["location"]} is gone, #{progress} " \
                 "Ask chi to remove it, and to add the new path if it moved.#{tools}", level: :warn)
    end
  end

  def relocate_hits(hits, sources)
    by_name = sources.to_h { |source| [source["name"], source] }
    hits.map do |hit|
      source = by_name[hit["source"]]
      next hit unless source&.dig("kind") == FOLDER_KIND

      path = File.join(source["location"].to_s, hit["key"].to_s)
      hit.merge("path" => path, "ptr" => path)
    end
  end
end
