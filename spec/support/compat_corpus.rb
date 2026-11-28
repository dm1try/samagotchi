# frozen_string_literal: true

module CompatCorpus
  def self.versions_to_check(compat_root, current_version = Samagotchi::VERSION)
    current = Gem::Version.new(current_version)
    versions = Dir.children(compat_root).select do |name|
      File.directory?(File.join(compat_root, name)) && Gem::Version.correct?(name)
    end

    at_or_below = versions
      .select { |version| Gem::Version.new(version) <= current }
      .max_by { |version| Gem::Version.new(version) }
    below = versions
      .select { |version| Gem::Version.new(version) < current }
      .max_by { |version| Gem::Version.new(version) }

    [at_or_below, below].compact.uniq
  end
end
