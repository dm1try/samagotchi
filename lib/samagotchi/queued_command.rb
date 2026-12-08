# frozen_string_literal: true

require "securerandom"

module Samagotchi
  # A session command on its way from the Bridge (POST /command, a command
  # sent as a message, the worker's own Bridge#queue_command) to the
  # worker's command queue. +card+: a card's action (the step-limit
  # question's answer), whose line the UIs leave out. The worker adds
  # where it waits (Worker#on_command): +mid_turn+ (the policy it got:
  # :queue, :refuse, :loop), +after_seq+ (the event count then, so a
  # turn's end knows it came before), +after_file+ (the input file it runs
  # after, a basename) and +enqueued_id+ (a file-delivered command's sender).
  # +author+: who sent it when it wasn't the owner ("p:<id>", as a turn's
  # origin author), nil for the owner.
  # +private_args+: the arguments of a command whose catalog entry keeps
  # them out of sight (/callback's address holds a one-time code): +line+,
  # what every event, log line, bubble and echo reads, is then
  # "/callback …", and only #run_line has them.
  # +values+: a params: command's fields sent by name (a form's; +line+ is
  # then the name alone), kept out of sight as private_args are: never in
  # #inspect or #event_fields. +held+: a private command's held request
  # (POST /command held: true): it runs now and answers only that request.
  # +asker+: where that request's asker reaches chi web (AskerLink), set
  # by chi web, never by the page.
  QueuedCommand = Data.define(:command_id, :client_id, :line, :card, :mid_turn, :after_seq, :after_file, :enqueued_id,
                              :author, :private_args, :values, :held, :asker) do
    def initialize(command_id:, line:, client_id: nil, card: false, mid_turn: nil, after_seq: nil, after_file: nil,
                   enqueued_id: nil, author: nil, private_args: nil, values: nil, held: false, asker: nil) = super

    # What #line shows for a command with private arguments.
    HIDDEN = "…"

    # A new command with a fresh id.
    # @param private_args [Boolean] its entry keeps the arguments out of
    #   sight (Commands::Registry#private_args?)
    def self.mint(line, client_id: nil, card: false, author: nil, private_args: false)
      args = nil
      if private_args
        name, rest = line.to_s.strip.split(/\s+/, 2)
        if rest && !rest.empty?
          args = rest
          line = "#{name} #{HIDDEN}"
        end
      end
      new(command_id: SecureRandom.uuid, client_id: client_id, line: line, card: card ? true : false, author: author,
          private_args: args)
    end

    # The line the session runs: #line, with its private arguments back.
    def run_line = private_args ? "#{line.delete_suffix(" #{HIDDEN}")} #{private_args}" : line

    # Never the private arguments nor the values (a log line or an error
    # may print it): the fields that are safe, each named.
    def inspect
      shown = { command_id: command_id, client_id: client_id, line: line, card: card, mid_turn: mid_turn,
                after_seq: after_seq, after_file: after_file, enqueued_id: enqueued_id, author: author,
                private_args: private_args && HIDDEN, values: values && HIDDEN, held: held, asker: asker && HIDDEN }
      "#<data QueuedCommand #{shown.map { |key, value| "#{key}=#{value.inspect}" }.join(", ")}>"
    end
    alias_method :to_s, :inspect

    # The fields its command_queued and command_ran name: card only when
    # it is a card's, author only when it isn't the owner's.
    # @return [Hash]
    def event_fields
      fields = { command_id: command_id, client_id: client_id, line: line }
      fields[:card] = true if card
      fields[:author] = author if author
      fields
    end

    # Whether it waits for the running turn's end (its line was shown at
    # its command_queued).
    def waits_for_turn_end? = mid_turn == :queue
  end
end
