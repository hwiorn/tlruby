# frozen_string_literal: true

# What the page shows of each kind of entry follows Pi (packages/coding-agent/
# src/core/export-html at 9d2e941), MIT License, Copyright (c) 2026 Earendil
# Inc. See NOTICE. The page itself is written here: it needs no script.

require "digest"
require "json"
require_relative "../../modes/print"
require_relative "../../shell_line"
require_relative "../../todo"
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
          .inline, .code { color: var(--added); }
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
          @results = {} #: Hash[String, record]
          @calls = {} #: Hash[String, bool]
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

        # The results of the calls, to show each under its call.
        def answers(entries)
          entries.each do |one|
            message = one["message"]
            next unless one["type"] == "message" && message.is_a?(Hash)

            case message["role"]
            when "toolResult" then @results[message["toolCallId"]] = message
            when "assistant"
              blocks(message["content"]).each { |block| @calls[block["id"]] = true if block["type"] == "toolCall" }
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
            tool(message["toolName"].to_s, nil, message) unless @calls[message["toolCallId"]]
          when "bashExecution" then shell(message)
          when "custom" then custom(message["content"], message["customType"]) unless message["display"] == false
          when "branchSummary", "compactionSummary" then summary("Summary", message["summary"])
          end
        end

        def user(content)
          text = said(content)
          return custom(text, nil) if Todo::Notice.notice?(text)

          section("user", "#{escape(clean(text))}#{pictures(content)}")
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
          when "toolCall" then tool(block["name"].to_s, block["arguments"], @results[block["id"]])
          end
        end

        def tool(name, arguments, result)
          call = arguments.nil? ? name : title(name, arguments)
          first, *rest = call.lines(chomp: true)
          parts = ["<div class=\"title\">#{escape(rest.empty? ? first.to_s : "#{first} …")}</div>"]
          parts << folded(call) if !rest.empty? || call.length > 60
          if result
            content = result["content"]
            parts << folded(said(content)) << pictures(content)
          else
            parts << "<div class=\"dim\">No result when this was exported</div>"
          end
          section(result && result["isError"] ? "tool failed" : "tool", parts.join)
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
          parts = ["<div class=\"title\">#{escape(clean(run.title))}</div>", folded(run.shown)]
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
            runs.map do |part, style|
              style == :text ? escape(part) : "<span class=\"#{style}\">#{escape(part)}</span>"
            end.join
          end.join("\n")
        end

        def folded(text)
          shown = clean(text).rstrip
          return "" if shown.empty?

          count = shown.count("\n") + 1
          return "<pre>#{escape(shown)}</pre>" if count <= FOLDED_LINES && shown.length <= FOLDED_CHARS

          "<details><summary>#{count == 1 ? "1 line" : "#{count} lines"}</summary><pre>#{escape(shown)}</pre></details>"
        end

        # Without the terminal sequences and other controls.
        def clean(text) = Modes::Print.clean(text.to_s.scrub.gsub(/\r\n?/, "\n"))

        def escape(text) = text.gsub(/[&<>"']/, ESCAPES)
      end
    end
  end
end
