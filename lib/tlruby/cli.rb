# frozen_string_literal: true

module TLRuby
  # The `tlruby` command. Returns the process exit code.
  module CLI
    def self.run(argv, out: $stdout, err: $stderr)
      unless argv == ["--version"]
        err.puts "usage: tlruby --version"
        return 1
      end

      out.puts "tlruby #{VERSION}"
      0
    end
  end
end
