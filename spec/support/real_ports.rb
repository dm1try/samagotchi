# frozen_string_literal: true

require "fileutils"
require "socket"

# No spec talks to the developer's own servers: a connect to chi web's default
# port or the local model server's, on any host, is refused before it leaves
# (as on CI, where nothing listens there), and spec_helper's around hook fails
# the example that made it. WebMock alone can't: it sees Net::HTTP, not the
# raw TCPSocket of BridgeClient, and many specs turn it off. The code under
# test often rescues a refused connect, so each one is noted, in a file: a
# fork's (fork_chi) counts too. A child process that is not a fork isn't seen.
module SpecRealPorts
  # An opt-in live run may use a model server on 8000 (SAMAGOTCHI_INTEGRATION_PORT).
  PORTS = (ENV["SAMAGOTCHI_INTEGRATION"] == "1" ? [4567] : [4567, 8000]).freeze
  ROOT = File.expand_path("../..", __dir__)
  NOTES = File.join(SPEC_TMPDIR, "real_port_connects")

  module_function

  # @raise [Errno::ECONNREFUSED] for one of PORTS
  def check(port)
    return unless PORTS.include?(port.to_i)

    example = RSpec.current_example
    note = "#{example ? "#{example.location} (#{example.full_description})" : "code outside an example"} connected to port #{port}, " \
           "a real server's on a developer's machine: stub the request or start a server on a free port " \
           "(spec/support/real_ports.rb), at #{caller.find { |line| line.start_with?(ROOT) && !line.start_with?(__FILE__) }}"
    File.write(NOTES, "#{note}\n", mode: "a")
    raise Errno::ECONNREFUSED, note
  end

  # The connects noted since the last call, or nil.
  def take
    return unless File.exist?(NOTES)

    File.read(NOTES).tap { FileUtils.rm_f(NOTES) }
  end

  # TCPSocket.new and .open, so Net::HTTP too. Not TCPServer's: it has its own.
  module TCPConnect
    def initialize(*args, **opts, &)
      SpecRealPorts.check(args[1])
      super
    end
  end

  # Socket.tcp and Addrinfo#connect end in one of these.
  module SocketConnect
    def connect(addr)
      SpecRealPorts.check(SpecRealPorts.port_of(addr))
      super
    end

    def connect_nonblock(addr, **)
      SpecRealPorts.check(SpecRealPorts.port_of(addr))
      super
    end
  end

  def port_of(addr)
    info = addr.is_a?(Addrinfo) ? addr : Addrinfo.new(addr)
    info.ip_port if info.ip?
  end

  TCPSocket.prepend(TCPConnect)
  Socket.prepend(SocketConnect)
end
