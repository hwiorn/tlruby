# frozen_string_literal: true

require_relative "../error_log"
require_relative "../reporter"

module TLRuby
  # The error log of a command of the command line.
  module CLI
    # The log in the agent folder of the HOME of +env+, whose lines go to +err+
    # until a mode says otherwise.
    def self.reporter(env, err)
      home = env["HOME"].to_s
      reporter = nil #: Reporter?
      # ENV and a Hash both list their pairs, which the log takes its secrets from.
      pairs = env #: ErrorLog::_Env
      size = -> do
        rows, columns = IO.console&.winsize
        [columns, rows] if columns && rows
      end #: ^() -> [Integer, Integer]?
      log = ErrorLog.new(Config.agent_dir(home), home: home, env: pairs, terminal_size: size,
                                                 notify: ->(line) { reporter&.tell(line) })
      reporter = Reporter.new(log, ->(line) { say_at_start(err, line) })
    end

    # Print mode is loaded only when there is something to say.
    def self.say_at_start(err, line)
      require_relative "../modes/print"
      Modes::Print.say(err, line)
    end

    # Writes what the log still counts, at the end of a command.
    def self.close(reporter) = reporter&.log&.close

    # What a command that ends on +error+ says. It is written down, unless it
    # was where it was raised, as a plugin's that does not load, or it refuses
    # the session asked for, which leaves every file as it was.
    def self.ended(reporter, error)
      return error.message if error.is_a?(Kernel::PluginError)
      return error.message if error.class.name == "TLRuby::Session::Error" && !reporter.log.session_id

      entry = nil #: ErrorLog::Report?
      # That the log cannot be written is said after why the command ends.
      held = reporter.holding { entry = reporter.record("cli.run", error, handled: "ended with an error") }
      said = entry && entry.written && !refusal?(error) ? entry.notice : error.message
      [said, *held].join("\n")
    end

    # What tlruby raises on purpose, or the system refuses, says itself why. Any
    # other error is a fault, to be looked up in the log.
    def self.refusal?(error)
      error.is_a?(SystemCallError) || error.instance_of?(RuntimeError) || error.class.name.to_s.start_with?("TLRuby::")
    end
  end
end
