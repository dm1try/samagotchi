# frozen_string_literal: true

# Loaded first (`ruby -r`) by a worker a spec starts: with
# KILL_AT="Samagotchi::TurnCheckpoint#begin_turn@2" the process kills itself
# (SIGKILL) as the second call of that method begins, before its first line. A
# class or module method is written the same way. Without KILL_AT, nothing.
if (at = ENV.delete("KILL_AT"))
  name, nth = at.split("@")
  owner, method_name = name.split("#")
  calls = 0
  TracePoint.new(:call) do |call|
    next unless call.method_id.to_s == method_name && [owner, "#<Class:#{owner}>"].include?(call.defined_class.to_s)

    calls += 1
    Process.kill("KILL", Process.pid) if calls == nth.to_i
  end.enable
end
