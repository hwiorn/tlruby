# frozen_string_literal: true

require_relative "terminal_reports"

module TLRuby
  module TUI
    class Screen
      # Only the interactive SSH app accepts clipboard reports. It owns all
      # real input, even while starting up and after a request has expired.
      def use_remote_input
        @remote = !Gem.win_platform? && %w[SSH_CONNECTION SSH_CLIENT SSH_TTY MOSH_CONNECTION].any? do |key|
          !@env[key].to_s.empty?
        end
      end

      def remote? = @remote
      def recovering? = @framer&.draining == true

      def remote_events
        framer, decoder = @framer, @decoder
        tty = IO.console
        return sleep(0.02) unless tty && framer && decoder

        # The scheduler waits for one IO with kqueue on macOS, which refuses
        # /dev/tty; a select it hands to a thread.
        # Steep finds no overload of IO.select for a list with a time limit.
        ready = IO.select([tty], nil, nil, framer.wait) # steep:ignore UnresolvedOverloading
        return unless decoder.equal?(@decoder)

        bytes = Fiber.blocking { tty.read_nonblock(4096, exception: false) } if ready
        return sleep(0.01) if ready && !bytes

        framer.feed(bytes.is_a?(String) ? bytes : "") do |kind, body|
          break unless decoder.equal?(@decoder)

          case kind
          when :keys
            decoder.decode(body) do |event|
              yield event
              break unless decoder.equal?(@decoder)
            end
          when :invalid
            write("\e[c") if framer.draining
            yield({ type: :terminal_report, kind: kind, body: body })
          when :paste then yield({ type: :paste, text: body })
          when :attributes then @graphics.attributes(body)
          when :scheme
            write(REPORTS_ON) if @follow && !@reports
            @reports = true
            yield({ type: :color_scheme_changed, scheme: BackgroundQuery::SCHEMES.fetch(body) })
          when :background then yield({ type: :background, ground: BackgroundQuery.shade(body) })
          else yield({ type: :terminal_report, kind: kind, body: body })
          end
        end
      end

      def read_picture(cancel)
        transfer = @transfer = TerminalClipboard.new
        forget = cancel.on_abort { @transfer = nil if @transfer.equal?(transfer) }
        begin
          write(TerminalClipboard::QUERY) unless cancel.aborted?
          until transfer.result
            return if cancel.aborted? || !@transfer.equal?(transfer)

            sleep(0.02)
            transfer.expire
          end
          transfer.result unless cancel.aborted?
        ensure
          forget.call
          @transfer = nil if @transfer.equal?(transfer)
        end
      end

      def terminal_report(kind, body)
        if kind == :keyboard && @query
          @query = false
          write("\e[>1u")
          @enhanced = true
        elsif (request = @transfer&.receive(kind, body))
          write(request)
        end
      end

      private

      def start_input
        require_relative "key_decoder"
        @decoder = KeyDecoder.new
        @framer = TerminalReports.new
        return unless @env[SKIP_VARIABLE].to_s.empty?

        @query = @inline.nil?
        write(BackgroundQuery::QUESTION)
        write("\e[?u") if @query
      end

      def stop_input
        @transfer = @framer = nil
        write("\e[<u") if @enhanced
        @reports = @enhanced = @query = false
        @decoder&.close
        @decoder = nil
      end
    end
  end
end
