# frozen_string_literal: true

# No test reaches a server that is not on this machine. Connecting to anything
# but a loopback address or a unix socket, and looking such a name up, raise
# before anything is sent. It is loaded by test/test_helper.rb and script/proof,
# and names itself in RUBYOPT, so that every Ruby a test starts loads it too:
# the tlruby of an end-to-end test, a copy of the project, a PTY's command.
# Only test code loads it; nothing in lib/ knows of it.
#
# The refused hosts are written, one a line, to the file that
# TLRUBY_TEST_NETWORK_LOG names, with the program and the caller.

return if defined?(NetworkGuard)

require "ipaddr"
require "socket"

module NetworkGuard
  LOG = "TLRUBY_TEST_NETWORK_LOG"
  OPTION = "-r#{__FILE__}".freeze
  # Names that always mean this machine.
  LOCAL_NAMES = ["", "localhost", "ip6-localhost", "ip6-loopback"].freeze
  # A proxy would be asked to reach the host for us.
  PROXIES = %w[http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY].freeze

  class Refused < SocketError
  end

  # Raises unless +host+, a name or an address as written, is this machine.
  def self.check!(host)
    name = host.to_s
    return if local?(name)

    log(name)
    raise Refused, "tlruby tests reach only this machine, not #{name}"
  end

  def self.local?(name)
    return true if LOCAL_NAMES.include?(name.downcase)

    address = IPAddr.new(name.delete_prefix("[").delete_suffix("]").sub(/%.*\z/, ""))
    # The unspecified address connects to this machine.
    address.loopback? || address.to_i.zero?
  rescue IPAddr::Error
    false
  end

  def self.log(host)
    path = ENV[LOG] or return
    from = caller_locations.find { |at| at.path != __FILE__ && at.path.include?("/test/") }
    File.open(path, "a") { |file| file.puts([host, $PROGRAM_NAME, from&.to_s].join("\t")) }
  end

  # Refuses a packed address or an Addrinfo of another machine; a unix socket
  # has no host.
  def self.check_address!(address)
    info = address.is_a?(Addrinfo) ? address : Addrinfo.new(address)
    check!(info.ip_address) if info.ip?
  end

  # Checks the host that each of +names+ on +target+ takes first.
  def self.check_first(target, *names)
    guard = Module.new do
      names.each do |name|
        define_method(name) do |host, *rest, **options, &block|
          NetworkGuard.check!(host)
          super(host, *rest, **options, &block)
        end
      end
    end
    target.prepend(guard)
  end

  module Connect
    def connect(address)
      NetworkGuard.check_address!(address)
      super
    end

    def connect_nonblock(address, **options)
      NetworkGuard.check_address!(address)
      super
    end
  end

  # A datagram names its receiver as a packed address, or as host and port.
  module Datagrams
    def send(message, flags, *receiver)
      case receiver.size
      when 1 then NetworkGuard.check_address!(receiver.first)
      when 2 then NetworkGuard.check!(receiver.first)
      end
      super
    end
  end

  def self.guard!
    # TCPSocket's initialize stays as it is: Net::HTTP reads its parameters.
    check_first(TCPSocket.singleton_class, :new, :open)
    check_first(Socket.singleton_class, :tcp, :getaddrinfo)
    check_first(Addrinfo.singleton_class, :tcp, :udp, :getaddrinfo)
    check_first(IPSocket.singleton_class, :getaddress)
    check_first(UDPSocket, :connect)
    UDPSocket.prepend(Datagrams)
    Socket.prepend(Connect)
    PROXIES.each { |name| ENV.delete(name) }
    given = ENV.fetch("RUBYOPT", "")
    ENV["RUBYOPT"] = "#{given} #{OPTION}".strip unless given.split.include?(OPTION)
  end
end

NetworkGuard.guard!
