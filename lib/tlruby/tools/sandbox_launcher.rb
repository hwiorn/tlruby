# frozen_string_literal: true

module TLRuby
  module Tools
    # Run as a program of its own, `ruby sandbox_launcher.rb ROOT COMMAND ...`:
    # it gives up writing anywhere but under ROOT, with Linux's Landlock, and
    # becomes COMMAND. Only this process and what it starts are confined. It
    # loads nothing, so that it starts fast and runs no code of the project.
    module SandboxLauncher
      PRCTL = { "x86_64" => 157, "aarch64" => 167 }.freeze
      # Every access that changes the file system: writing, removing, making
      # each kind of file, moving between folders and truncating.
      WRITES = [1, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14].sum { |bit| 1 << bit }
      # The ones of those that a single file can be given.
      FILE_WRITES = (1 << 1) | (1 << 14)

      # Where +bytes+ are, as a number: Kernel#syscall takes no string that
      # holds a zero byte.
      def self.address(bytes) = [bytes].pack("P").unpack1("J").to_i

      def self.run(arguments)
        if arguments.first == "--ack"
          arguments.shift
          channel = IO.for_fd(Integer(arguments.shift.to_s))
          channel.close_on_exec = true
          channel.sync = true
        end
        root, program, *rest = arguments
        confine(root.to_s)
        channel&.write("ready:")
        ::Kernel.exec([program.to_s, program.to_s], *rest)
      rescue SystemCallError, NotImplementedError => e
        channel&.write((e.is_a?(SystemCallError) ? e.errno : Errno::ENOSYS::Errno).to_s)
        warn "tlruby sandbox could not be set up: #{e.message}"
        exit 126
      end

      def self.confine(root)
        prctl = PRCTL[RUBY_PLATFORM[/\A[^-]+/].to_s]
        # Before version 3 of Landlock a file outside could still be truncated.
        raise NotImplementedError, "unsupported system" unless prctl && ::Kernel.syscall(444, 0, 0, 1) >= 3

        attributes = [WRITES].pack("Q")
        ruleset = ::Kernel.syscall(444, address(attributes), 8, 0)
        allow(ruleset, root, WRITES)
        allow(ruleset, File::NULL, FILE_WRITES)
        ::Kernel.syscall(prctl, 38, 1, 0, 0, 0)
        ::Kernel.syscall(446, ruleset, 0)
      end

      def self.allow(ruleset, path, access)
        File.open(path) do |file|
          rule = [access, file.fileno].pack("Ql")
          ::Kernel.syscall(445, ruleset, 1, address(rule), 0)
        end
      end
    end
  end
end

TLRuby::Tools::SandboxLauncher.run(ARGV) if $PROGRAM_NAME == __FILE__
