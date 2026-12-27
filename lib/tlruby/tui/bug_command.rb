# frozen_string_literal: true

require "rbconfig"
require "uri"

module TLRuby
  module TUI
    # /bug [summary]: opens a pre-filled GitHub issue form with safe environment
    # diagnostics and session context analysis so AI or maintainers can triage
    # what was being worked on, or shows a popup when a browser cannot open.
    module BugCommand
      DESCRIPTION = "Report a bug on GitHub with session context"
      ISSUES_URL = "https://github.com/hwiorn/tlruby/issues/new"
      MAX_URL_BYTES = 4000
      MAX_TITLE_CHARS = 120
      MAX_EXCERPT_CHARS = 160
      SECRET_PATTERN = /\b(?:sk-[A-Za-z0-9_-]{12,}|ghp_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16})\b/
      BEARER_PATTERN = /\bBearer\s+[A-Za-z0-9._-]{12,}\b/i
      CONTROL_BYTES = /\e(?:\[[0-9;?]*[ -\/]*[@-~]|_.*?(\e\\|\x07)|\].*?(\e\\|\x07)|[PX^_].*?\e\\|.)|[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]/m

      def self.run(argument, host, opener: nil, analyzer: nil)
        about = host.about
        session = host.session
        ai_notes = run_analyzer(analyzer, argument, session: session, about: about)
        url = issue_url(argument, about: about, session: session, analysis: ai_notes)
        opened = begin
          opener ? (opener.call(url) ? true : false) : open_browser(url)
        rescue StandardError
          false
        end

        if opened
          host.notice("Opened GitHub issue form: #{url}")
        else
          body = report_body(argument, about: about, session: session, analysis: ai_notes)
          host.open_popup("Report a bug", "Open this URL to file a bug on GitHub:\n\n#{url}\n\n---\n\n#{body}")
        end
      end

      def self.issue_url(argument = "", about: nil, session: nil, analysis: nil)
        title = clean_title(argument)
        body = report_body(argument, about: about, session: session, analysis: analysis)
        url = encode_url(title, body)
        return url if url.bytesize <= MAX_URL_BYTES

        overflow = url.bytesize - MAX_URL_BYTES
        keep = body.bytesize - overflow - 64
        trimmed = body.byteslice(0, keep > 0 ? keep : 0).to_s.scrub("")
        encode_url(title, "#{trimmed}\n...")
      end

      def self.report_body(argument = "", about: nil, session: nil, analysis: nil)
        summary = sanitize(argument).strip
        lines = [
          "## Description",
          summary.empty? ? "<!-- Describe the bug -->" : summary
        ]

        ai_text = sanitize(analysis.to_s).strip
        unless ai_text.empty?
          lines << ""
          lines << "## AI Analysis"
          lines << ai_text
        end

        ctx_lines = context_lines(session)
        unless ctx_lines.empty?
          lines << ""
          lines << "## Context Analysis"
          lines.concat(ctx_lines)
        end

        lines.concat([
                       "",
                       "## Steps to Reproduce",
                       "1. ",
                       "",
                       "## Expected Behavior",
                       "",
                       "## Environment",
                       "- tlruby: #{TLRuby::VERSION}",
                       "- ruby: #{RUBY_VERSION} (#{RUBY_PLATFORM})",
                       "- ratatui-rb: #{ratatui_version}"
                     ])
        if about
          lines << "- provider/model: #{sanitize(about.provider)}/#{sanitize(about.model)}"
          lines << "- thinking: #{sanitize(about.thinking.to_s)}" if about.thinking
        end
        term = sanitize(ENV["TERM"].to_s).strip
        term_program = sanitize(ENV["TERM_PROGRAM"].to_s).strip
        lines << "- terminal: #{term}" unless term.empty?
        lines << "- term_program: #{term_program}" unless term_program.empty?
        lines.join("\n")
      end

      def self.context_lines(session)
        return [] unless session

        branch = session.branch
        return [] if branch.empty?

        user_prompts = [] #: Array[String]
        tool_events = [] #: Array[String]
        failures = [] #: Array[String]
        compaction = nil #: String?

        branch.each do |entry|
          type = entry["type"]
          if type == "compaction"
            summary = excerpt(entry["summary"].to_s)
            compaction = summary unless summary.empty?
            next
          end
          next unless type == "message"

          message = entry["message"]
          next unless message.is_a?(Hash)

          case message["role"]
          when "user"
            text = excerpt(extract_text(message["content"]))
            user_prompts << text unless text.empty?
          when "assistant"
            stop_reason = message["stopReason"].to_s
            error_msg = excerpt(message["errorMessage"].to_s)
            if stop_reason == "error" || !error_msg.empty?
              failures << "assistant(#{stop_reason.empty? ? "error" : stop_reason}): #{error_msg}"
            end
            content = message["content"]
            if content.is_a?(Array)
              content.each do |block|
                next unless block.is_a?(Hash) && block["type"] == "toolCall"

                tool_name = sanitize(block["name"].to_s).strip
                tool_events << tool_name unless tool_name.empty?
              end
            end
          when "toolResult"
            tool_name = sanitize(message["toolName"].to_s).strip
            if message["isError"]
              err = excerpt(extract_text(message["content"]))
              failures << "tool(#{tool_name.empty? ? "unknown" : tool_name}): #{err}"
            end
          end
        end

        out = ["- session entries: #{branch.size}"]
        out << "- prior summary: #{compaction}" if compaction
        user_prompts.last(3).each do |prompt|
          out << "- working on: #{prompt}"
        end
        out << "- recent tools: #{tool_events.last(6).join(", ")}" unless tool_events.empty?
        failures.last(3).each do |failure|
          out << "- observed error: #{failure}"
        end
        out
      end

      def self.open_browser(url)
        host_os = RbConfig::CONFIG["host_os"].to_s
        cmd = case host_os
              when /darwin/i then ["open", url]
              when /mswin|mingw|cygwin/i then ["cmd", "/c", "start", "", url]
              else
                return false if ENV["DISPLAY"].to_s.empty? && ENV["WAYLAND_DISPLAY"].to_s.empty?

                ["xdg-open", url]
              end
        pid = ::Kernel.spawn(*cmd, in: File::NULL, out: File::NULL, err: File::NULL)
        ::Process.detach(pid)
        true
      rescue StandardError
        false
      end

      def self.run_analyzer(analyzer, argument, session:, about:)
        return nil unless analyzer

        ctx = context_lines(session).join("\n")
        analyzer.call(argument, ctx, about)
      rescue StandardError
        nil
      end

      def self.encode_url(title, body)
        params = { "labels" => "bug", "title" => title, "body" => body }
        "#{ISSUES_URL}?#{URI.encode_www_form(params)}"
      end

      def self.clean_title(argument)
        cleaned = sanitize(argument).gsub(/\s+/, " ").strip
        return cleaned if cleaned.length <= MAX_TITLE_CHARS

        cleaned[0, MAX_TITLE_CHARS].to_s
      end

      def self.excerpt(text)
        cleaned = sanitize(text).gsub(/\s+/, " ").strip
        return cleaned if cleaned.length <= MAX_EXCERPT_CHARS

        "#{cleaned[0, MAX_EXCERPT_CHARS]}..."
      end

      def self.extract_text(content)
        return content if content.is_a?(String)
        return "" unless content.is_a?(Array)

        parts = [] #: Array[String]
        content.each do |block|
          next unless block.is_a?(Hash) && block["type"] == "text"

          parts << block["text"].to_s
        end
        parts.join(" ")
      end

      def self.sanitize(text)
        cleaned = text.to_s.gsub(CONTROL_BYTES, " ")
                      .gsub(SECRET_PATTERN, "[REDACTED]")
                      .gsub(BEARER_PATTERN, "Bearer [REDACTED]")
        home = begin
          Dir.home
        rescue StandardError
          ""
        end
        cleaned = cleaned.gsub(home, "~") unless home.empty?
        cleaned
      end

      def self.ratatui_version
        spec = Gem.loaded_specs["ratatui-rb"]
        spec ? spec.public_send(:version).to_s : "unknown"
      end

      private_class_method :run_analyzer, :encode_url, :clean_title, :excerpt, :extract_text, :sanitize, :ratatui_version
    end
  end
end
