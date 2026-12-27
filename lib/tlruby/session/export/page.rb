# frozen_string_literal: true

# What the page shows of each kind of entry follows Pi (packages/coding-agent/
# src/core/export-html at 9d2e941), MIT License, Copyright (c) 2026 Earendil
# Inc. See NOTICE. The page itself is written here: it needs no script.

require "digest"
require "json"
require_relative "../../modes/print"
require_relative "../../shell_line"
require_relative "../../skill_call"
require_relative "../../todo"
require_relative "../../tui/diff_view"
require_relative "../../tui/markdown"
require_relative "../../tui/theme"

module TLRuby
  module Session
    module Export
      # A conversation as one HTML file with its own style, no script and
      # nothing from outside. All of the conversation is written as text; the
      # system prompt is not in it.
      class Page
        STYLE = <<~CSS
          body { margin: 0 auto; max-width: 60rem; padding: 1rem; background: Canvas; color: var(--body);
            font: 0.9rem/1.5 ui-monospace, Menlo, Consolas, monospace; }
          h1 { color: var(--accent); font-size: 1.2rem; }
          section { margin: 1rem 0; white-space: pre-wrap; overflow-wrap: anywhere; }
          pre { margin: 0.25rem 0; white-space: pre-wrap; overflow-wrap: anywhere; }
          summary { cursor: pointer; color: var(--muted); }
          img { display: block; max-width: 100%; height: auto; }
          .user, .tool, .shell { border-left: 3px solid var(--ruby); padding: 0.25rem 0.75rem; }
          .tool, .shell { border-color: var(--added); }
          .failed { border-color: var(--removed); }
          .thinking, .note, .dim { color: var(--muted); }
          .thinking { font-style: italic; }
          .error { color: var(--removed); }
          .title, .heading { color: var(--accent); font-weight: bold; }
          .bullet { color: var(--ruby); }
          .inline, .code, .added { color: var(--added); }
          .removed { color: var(--removed); }
          .added_word, .removed_word { color: Canvas; }
          .added_word { background: var(--added); }
          .removed_word { background: var(--removed); }
          .accent { color: var(--accent); }
          .strong { font-weight: bold; }
          .muted { color: var(--muted); }
        CSS
        ESCAPES = { "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", '"' => "&quot;", "'" => "&#39;" }.freeze
        # What a browser shows from a data address without running anything.
        IMAGE_TYPES = %w[image/png image/jpeg image/gif image/webp].freeze
        # What is longer than this is folded away.
        FOLDED_LINES = 10
        FOLDED_CHARS = 2000

        def self.render(header, name, entries, pause:) = new(header, name, entries, pause).render

        def initialize(header, name, entries, pause)
          @header = header
          @name = name
          @entries = entries
          @pause = pause
          @parts = [] #: Array[String]
          @edits = {} #: Hash[String, value]
          @results = {} #: Hash[record, record]
          @results.compare_by_identity
          @paired = {} #: Hash[record, bool]
          @paired.compare_by_identity
        end

        def render
          shown = shown_entries
          answers(shown)
          shown.each do |one|
            @pause.call
            entry(one)
          end
          [head, *@parts, "</main>\n</body>\n</html>\n"].join
        end

        private

        def head
          style = "#{colours(:light)}@media (prefers-color-scheme: dark) { #{colours(:dark)}}\n#{STYLE}"
          policy = "default-src 'none'; style-src 'sha256-#{[Digest::SHA256.digest(style)].pack("m0")}'; " \
                   "img-src data:; base-uri 'none'; form-action 'none'"
          title = escape(clean(@name.to_s.empty? ? "tlruby session" : @name))
          "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n" \
            "<meta http-equiv=\"Content-Security-Policy\" content=\"#{policy}\">\n" \
            "<meta name=\"referrer\" content=\"no-referrer\">\n" \
            "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" \
            "<title>#{title}</title>\n<style>#{style}</style>\n</head>\n<body>\n<header>\n<h1>#{title}</h1>\n" \
            "<p class=\"dim\">Session #{escape(clean(@header["id"]))}, " \
            "started #{escape(clean(@header["timestamp"]))}</p>\n</header>\n<main>\n"
        end

        def colours(theme)
          set = TUI::Theme::TONES.fetch(theme).filter_map do |name, rgb|
            "--#{name}: #{format("#%02x%02x%02x", *rgb)};" if rgb
          end
          ":root { color-scheme: light dark; #{set.join(" ")} }\n"
        end

        # The entries as the context edits left them, as the screen shows them.
        def shown_entries
          @entries.each { |one| @edits[one["targetId"]] = one["replacement"] if one["type"] == "context_edit" }
          @entries.filter_map { |one| edited(one) }
        end

        def edited(entry)
          return entry unless @edits.key?(entry["id"])

          replacement = @edits[entry["id"]] or return
          content = replacement["content"] if replacement.is_a?(Hash)
          return entry unless content
          return entry.merge("content" => content) if entry["type"] == "custom_message"

          message = entry["message"]
          message.is_a?(Hash) ? entry.merge("message" => message.merge("content" => content)) : entry
        end

        # Providers can reuse call ids. Pair the actual blocks and messages
        # within a turn, not every occurrence of that id in the conversation.
        def answers(entries)
          pending = {} #: Hash[String, record]
          entries.each do |one|
            message = one["message"]
            next unless one["type"] == "message" && message.is_a?(Hash)

            case message["role"]
            when "toolResult"
              call = pending.delete(message["toolCallId"]) or next
              @results[call] = message
              @paired[message] = true
            when "assistant"
              pending.clear
              blocks(message["content"]).each { |block| pending[block["id"]] = block if block["type"] == "toolCall" }
            when "user" then pending.clear
            end
          end
        end

        def entry(entry)
          case entry["type"]
          when "message" then message(entry["message"])
          when "custom_message" then custom(entry["content"], entry["customType"]) unless entry["display"] == false
          when "compaction"
            summary("Summarized the conversation here, about #{entry["tokensBefore"]} tokens before", entry["summary"])
          when "branch_summary" then summary("Summary of a branch that was left", entry["summary"])
          end
        end

        def message(message)
          return unless message.is_a?(Hash)

          case message["role"]
          when "user" then user(message["content"])
          when "assistant" then assistant(message)
          when "toolResult"
            tool(message["toolName"].to_s, nil, message) unless @paired[message]
          when "bashExecution" then shell(message)
          when "custom" then custom(message["content"], message["customType"]) unless message["display"] == false
          when "branchSummary", "compactionSummary" then summary("Summary", message["summary"])
          end
        end

        def user(content)
          text = said(content)
          return custom(text, nil) if Todo::Notice.notice?(text)

          call = SkillCall.read(text)
          return section("user", "#{escape(clean(text))}#{pictures(content)}") unless call

          skill(call)
          words = "#{escape(clean(call.rest))}#{pictures(content)}"
          section("user", words) unless words.empty?
        end

        # A called skill, folded; what it holds opens without a script.
        def skill(call)
          section("tool", "<details><summary>[skill] #{escape(clean(call.name))}</summary>" \
                          "<pre>#{escape(clean(call.content))}</pre></details>")
        end

        def assistant(message)
          blocks(message["content"]).each { |one| block(one) }
          case message["stopReason"]
          when "aborted" then note("Operation aborted", "error")
          when "error" then note("Error: #{message["errorMessage"] || "the request failed"}", "error")
          when "length" then note("The answer was cut at the length limit", "error")
          end
        end

        def block(block)
          case block["type"]
          when "thinking"
            section("thinking", prose(block["thinking"])) unless block["thinking"].to_s.strip.empty?
          when "text" then section("answer", prose(block["text"])) unless block["text"].to_s.strip.empty?
          when "toolCall" then tool(block["name"].to_s, block["arguments"], @results[block])
          end
        end

        def tool(name, arguments, result)
          call = arguments.nil? ? name : title(name, arguments)
          first, *rest = call.lines(chomp: true)
          rows = result && change(name, result)
          parts = ["<div class=\"title\">#{escape(rest.empty? ? first.to_s : "#{first} …")}#{counted(rows)}</div>"]
          parts << folded(call) if !rest.empty? || call.length > 60
          if result
            content = result["content"]
            parts << output(name, rows, result) << pictures(content)
          else
            parts << "<div class=\"dim\">No result when this was exported</div>"
          end
          section(result && result["isError"] ? "tool failed" : "tool", parts.join)
        end

        # The rows of the diff of a change that was made, as on the screen.
        def change(name, result)
          details = result["details"]
          return unless %w[edit write].include?(name) && !result["isError"] && details.is_a?(Hash)

          diff = details["diff"]
          TUI::DiffView.numbered(diff) if diff.is_a?(String) && !diff.empty?
        end

        def counted(rows)
          return "" unless rows

          added, removed = TUI::DiffView.counts(rows)
          " #{span("+#{added}", :added)} #{span("-#{removed}", :removed)}"
        end

        def output(name, rows, result)
          if rows
            html = rows.map { |row| spans(row) }.join("\n")
            return fold(html, rows.size, rows.sum { |row| row.sum { |text, _| text.length } })
          end

          text = said(result["content"])
          name == "bash" ? printed(text) : folded(text)
        end

        def title(name, arguments)
          given = arguments.is_a?(Hash) ? arguments : {} #: Hash[String, value]
          clean(case name
                when "bash" then "$ #{given["command"]}"
                when "read", "write", "edit", "ls" then "#{name} #{given["path"]}"
                when "grep", "find" then "#{name} #{given["pattern"]} #{given["path"]}".rstrip
                else "#{name} #{JSON.generate(arguments, max_nesting: false)}"
                end)
        end

        def shell(message)
          run = ShellLine::Execution.read(message) or return
          parts = ["<div class=\"title\">#{escape(clean(run.title))}</div>", printed(run.shown)]
          parts << "<div class=\"dim\">#{escape(clean(run.notes.join("\n")))}</div>" unless run.notes.empty?
          section(run.result.is_error ? "shell failed" : "shell", parts.join)
        end

        # A note the program gave the model: of the to-do list, as the screen
        # says it, or of a mod, under its name.
        def custom(content, label)
          text = said(content)
          if Todo::Notice.notice?(text)
            return note(if text.include?("The user changed the to-do list:")
                          "To-do: the model was told of your changes"
                        else
                          "To-do: the model was reminded of the open items"
                        end)
          end

          section("note", "#{"[#{escape(clean(label))}] " if label}#{escape(clean(text))}#{pictures(content)}")
        end

        def summary(said, text)
          section("note", "#{escape(said)}<details><summary>Summary</summary>#{prose(text)}</details>")
        end

        def note(text, kind = "note") = section(kind, escape(clean(text)))

        def section(kind, body)
          @parts << "<section class=\"#{kind}\">#{body}</section>\n"
        end

        def blocks(content) = content.is_a?(Array) ? content.grep(Hash) : []

        # The text of a content that is one string or blocks.
        def said(content)
          return content if content.is_a?(String)

          blocks(content).filter_map { |one| one["text"].to_s if one["type"] == "text" }.join("\n")
        end

        def pictures(content) = blocks(content).filter_map { |one| picture(one) if one["type"] == "image" }.join

        # Only a picture a browser cannot run is put in, and only when its data
        # is nothing but base64.
        def picture(block)
          type, data = block.values_at("mimeType", "data")
          unless IMAGE_TYPES.include?(type) && data.is_a?(String) && data.match?(%r{\A[A-Za-z0-9+/]+={0,2}\z})
            return "<div class=\"dim\">[image]</div>"
          end

          "<img src=\"data:#{type};base64,#{data}\" alt=\"image\">"
        end

        # Markdown as the screen reads it.
        def prose(text)
          markdown = TUI::Markdown.new
          clean(text).split("\n", -1).map do |line|
            runs, = markdown.line(line)
            runs.map { |part, style| span(part, (style unless style == :text)) }.join
          end.join("\n")
        end

        def folded(text)
          shown = clean(text).rstrip
          return "" if shown.empty?

          fold(escape(shown), shown.count("\n") + 1, shown.length)
        end

        # What a command printed, a diff in it in its colours.
        def printed(text)
          shown = clean(text).rstrip
          return "" if shown.empty?

          lines = shown.split("\n", -1)
          roles = TUI::DiffView.unified(lines)
          html = lines.zip(roles).map { |line, role| span(line, role) }.join("\n")
          fold(html, lines.size, shown.length)
        end

        def fold(html, lines, length)
          return "<pre>#{html}</pre>" if lines <= FOLDED_LINES && length <= FOLDED_CHARS

          "<details><summary>#{lines == 1 ? "1 line" : "#{lines} lines"}</summary><pre>#{html}</pre></details>"
        end

        # The parts of one row, those of a kind that follow each other as one.
        def spans(row)
          row.chunk_while { |one, two| one.last == two.last }.map do |run|
            span(run.map(&:first).join, run.fetch(0).last)
          end.join
        end

        def span(text, role) = role ? "<span class=\"#{role}\">#{escape(text)}</span>" : escape(text)

        # Without the terminal sequences and other controls.
        def clean(text) = Modes::Print.clean(text.to_s.scrub.gsub(/\r\n?/, "\n"))

        def escape(text) = text.gsub(/[&<>"']/, ESCAPES)
      end
    end
  end
end
