# frozen_string_literal: true

# Loaded first (`ruby -r`) by a worker a spec starts: with
# KILL_AT="Samagotchi::TurnCheckpoint#begin_turn@2" the process kills itself
# (SIGKILL) as the second call of that method begins, before its first line. A
# class or module method is written the same way. RAISE_AT, written alike, raises
# there instead. Without either, nothing.
%w[KILL_AT RAISE_AT].each do |key|
  next unless (at = ENV.delete(key))

  name, nth = at.split("@")
  owner, method_name = name.split("#")
  calls = 0
  TracePoint.new(:call) do |call|
    next unless call.method_id.to_s == method_name && [owner, "#<Class:#{owner}>"].include?(call.defined_class.to_s)

    calls += 1
    next unless calls == nth.to_i

    raise "planted crash" if key == "RAISE_AT"

    Process.kill("KILL", Process.pid)
  end.enable
end
