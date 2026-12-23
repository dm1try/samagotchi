# frozen_string_literal: true

require "samagotchi/log"

# The log lines about the prompt cache (ReprefillMeter) an example wrote,
# as "event key=value …" without the time, level, pid and session.
#
#   include CacheLog
#   before { log_to(File.join(tmp, "chi.log")) }
#   expect(cache_lines).to eq(["prompt_changed iteration=1 at=model kept_est=0 prev=100"])
module CacheLog
  EVENTS = %w[prompt_changed cache_miss].freeze

  def log_to(path)
    @cache_log = path
    Samagotchi::Log.configure(path: path, level: :debug, stderr: false)
  end

  def log_text = File.exist?(@cache_log) ? File.read(@cache_log) : ""

  def log_records = Samagotchi::LogLine.each_record(StringIO.new(log_text)).to_a

  # @return [Array<String>] the lines since the last call
  def cache_lines
    all = log_records.select { |record| EVENTS.include?(record.event) }
                     .map { |record| [record.event, *record.fields.map { |key, value| "#{key}=#{value}" }].join(" ") }
    fresh = all.drop(@cache_lines_read.to_i)
    @cache_lines_read = all.size
    fresh
  end
end
