# frozen_string_literal: true

# The events, their order and their values follow Pi's extension contract
# (packages/coding-agent/docs/extensions.md and src/core/extensions/types.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

module TLRuby
  class PiHooks
    # A name that cannot be hooked: not an event of Pi's, or one whose feature
    # tlruby does not have yet.
    class Unavailable < ArgumentError; end

    # Every event of Pi's, as the refusal and the documentation read it.
    module Events
      # +fires+ is when, +value+ the fields besides :type, +answer+ what a
      # returned Hash means. +role+ is :observe, :change, :block or :handle.
      # +guard+ says a failing hook blocks without being asked to, +tool+ that
      # it can be filtered by tool name. +feature+ names what brings an event
      # tlruby does not raise yet, and is nil for one it does.
      Spec = Data.define(:name, :fires, :value, :answer, :role, :guard, :tool, :feature)
      # Reopened, so that ORDER below is found from inside it.
      class Spec
        # @dynamic initialize, name, fires, value, answer, role, guard, tool, feature
        def order = ORDER.fetch(role)
      end

      ORDER = {
        observe: "all, in load order then registration order",
        change: "load then registration order; each gets what the one before left",
        block: "load then registration order; the first that blocks ends it",
        handle: "load then registration order; the first that answers ends it"
      }.freeze

      def self.seen(name, fires, value, tool: false, feature: nil)
        Spec.new(name: name, fires: fires, value: value, answer: "ignored", role: :observe, guard: false,
                 tool: tool, feature: feature)
      end

      def self.asked(name, fires, value, answer, role: :change, guard: false, tool: false, feature: nil)
        Spec.new(name: name, fires: fires, value: value, answer: answer, role: role, guard: guard, tool: tool,
                 feature: feature)
      end
      private_class_method :seen, :asked

      CANCEL = "{cancel: true} stops it"

      ALL = [
        asked("project_trust", "before project resources load", "cwd", "{trusted:, remember:}",
              role: :handle, feature: "trust that hooks may decide"),
        asked("resources_discover", "after session_start", "cwd, reason", "{skill_paths:, prompt_paths:, theme_paths:}",
              feature: "skill and prompt folders from plugins"),
        seen("mcp_servers_change", "the MCP server list or connection state changes",
             "servers (name, source, state, tool_count)"),
        seen("session_start", "a session starts", "reason, previous_session_file, session_id, session_path"),
        seen("session_info_changed", "the session is named", "name"),
        asked("session_before_switch", "before /new or /resume", "reason, target_session_file", CANCEL, role: :block),
        asked("session_before_fork", "before a fork", "entry_id, position", CANCEL, role: :block),
        asked("session_before_compact", "before compaction",
              "preparation, branch_entries, custom_instructions, reason, will_retry", CANCEL, role: :block),
        seen("session_compact", "after compaction", "compaction_entry, reason, will_retry"),
        seen("session_compact_failed", "compaction failed", "reason, error_message, aborted, will_retry"),
        seen("session_shutdown", "before the session is left", "reason, target_session_file"),
        asked("session_before_tree", "before moving in the tree", "preparation", CANCEL, role: :block),
        seen("session_tree", "after moving in the tree", "new_leaf_id, old_leaf_id"),
        asked("context", "before each model request", "messages", "{messages:} replaces them for this request"),
        asked("context_with_system", "after context", "messages with system messages", "{messages:} sent as given",
              feature: "mods that change the system prompt"),
        asked("cache_warming_decision", "an idle cache is about to be warmed", "model, reason",
              "{action:}", role: :handle, feature: "cache warming"),
        asked("before_provider_request", "the body is built, before it is sent", "payload",
              "a Hash with :model replaces the body"),
        asked("before_provider_headers", "before the HTTP call", "headers", "{headers:} replaces them"),
        seen("after_provider_response", "each HTTP response", "status, headers"),
        seen("provider_stream_event", "each raw stream event", "provider, api, model, data",
             feature: "custom providers"),
        asked("before_agent_start", "a prompt is about to start a run", "message_type, prompt, images, system_prompt",
              "{message:} is added, {system_prompt:} replaces it for the run"),
        seen("agent_start", "a run starts", "none"),
        seen("agent_end", "a run ends", "messages"),
        asked("agent_before_settle", "nothing is left to do", "entries, continue, context, outcome",
              "{entries:, continue:}", feature: "completion hooks and goal loops"),
        seen("agent_settled", "the agent waits for the user again", "aborted"),
        seen("ui_prompt_start", "an extension dialog waits", "reason, kind, title",
             feature: "extension dialogs (ctx.ui)"),
        seen("ui_prompt_end", "an extension dialog closed", "reason, kind, title",
             feature: "extension dialogs (ctx.ui)"),
        seen("turn_start", "a turn starts", "turn_index, timestamp"),
        seen("turn_end", "a turn ends", "turn_index, message, tool_results"),
        seen("message_start", "a message begins", "message"),
        seen("message_update", "the reply grows", "message, assistant_message_event"),
        asked("message_end", "a message is complete", "message",
              "{message:} of the same role replaces its content"),
        seen("tool_execution_start", "a tool call begins", "tool_call_id, tool_name, args", tool: true),
        seen("tool_execution_update", "a running tool reports", "tool_call_id, tool_name, args, partial_result",
             tool: true),
        seen("tool_execution_end", "a tool call is finished", "tool_call_id, tool_name, result, is_error, duration_ms",
             tool: true),
        seen("model_select", "the model changes", "model, previous_model, source"),
        seen("thinking_level_select", "the thinking level changes", "level, previous_level"),
        asked("user_bash", "a ! or !! line", "command, exclude_from_context, cwd",
              "{result: {output:, exit_code:}} stands for running it", role: :handle, guard: true),
        asked("input", "the user sends text", "text, images, source, streaming_behavior",
              "{action: \"continue\" | \"transform\" (text:, images:) | \"handled\"}"),
        asked("tool_call", "before a tool runs", "tool_call_id, tool_name, input",
              "{block: true, reason:} stops it, {input:} replaces the arguments",
              role: :block, guard: true, tool: true),
        asked("tool_result", "after a tool ran", "tool_call_id, tool_name, input, content, details, is_error",
              "{content:, details:, is_error:} replaces those given", tool: true)
      ].to_h { |spec| [spec.name, spec] }.freeze

      # The Spec of +name+, or Unavailable saying why it cannot be hooked.
      def self.fetch(name)
        spec = ALL[name.to_s]
        unless spec
          shown = name.to_s.gsub(/[[:cntrl:]]/, "")
          raise Unavailable, "#{shown} is not an event: Pi has none of that name"
        end
        return spec unless spec.feature

        raise Unavailable, "#{spec.name} is not available yet: it comes with #{spec.feature}"
      end

      # The table as Markdown, for the documentation.
      def self.markdown
        rows = ALL.values.map do |spec|
          available = spec.feature ? "comes with #{spec.feature}" : "now"
          cells = [spec.name, spec.fires, spec.value, spec.answer, spec.order, available]
          "| #{cells.map { |cell| cell.gsub("|", "\\|") }.join(" | ")} |\n"
        end
        "| Event | When | Value | Answer | Order | tlruby |\n|---|---|---|---|---|---|\n#{rows.join}"
      end
    end
  end
end
