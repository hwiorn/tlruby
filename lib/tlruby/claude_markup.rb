# frozen_string_literal: true

module TLRuby
  # Strips and simplifies Claude Code, Codex, and AGY session XML markup tags
  # that commonly leak into resumed or handed-off transcripts.
  module ClaudeMarkup
    NOISE_BLOCK_RE = %r{
      <(?:
        system-reminder |
        local-command-caveat |
        ide_opened_file |
        ide_selection |
        user-prompt-submit-hook |
        command-message |
        collaboration_mode |
        hook_prompt |
        command_sessions |
        codex_internal_context |
        skills_instructions |
        environment_context |
        user_instructions |
        workspace_roots |
        turn_aborted |
        ADDITIONAL_METADATA |
        SYSTEM_MESSAGE |
        USER_SETTINGS_CHANGE |
        CONTEXT_SUMMARY
      )(?:\s[^>]*)?>.*?</(?:
        system-reminder |
        local-command-caveat |
        ide_opened_file |
        ide_selection |
        user-prompt-submit-hook |
        command-message |
        collaboration_mode |
        hook_prompt |
        command_sessions |
        codex_internal_context |
        skills_instructions |
        environment_context |
        user_instructions |
        workspace_roots |
        turn_aborted |
        ADDITIONAL_METADATA |
        SYSTEM_MESSAGE |
        USER_SETTINGS_CHANGE |
        CONTEXT_SUMMARY
      )>
    }mix

    UNWRAP_BLOCK_RE = %r{<USER_REQUEST(?:\s[^>]*)?>(.*?)</USER_REQUEST>}mi

    TASK_NOTIFICATION_RE = %r{<task-notification(?:\s[^>]*)?>(.*?)</task-notification>}mi
    COMMAND_NAME_RE = %r{<command-name(?:\s[^>]*)?>(.*?)</command-name>(?:\s*<command-args(?:\s[^>]*)?>(.*?)</command-args>)?}mi
    COMMAND_ARGS_RE = %r{<command-args(?:\s[^>]*)?>(.*?)</command-args>}mi
    LOCAL_CMD_OUT_RE = %r{<local-command-(?:stdout|stderr)(?:\s[^>]*)?>(.*?)</local-command-(?:stdout|stderr)>}mi
    STRAY_META_BLOCK_RE = %r{<(?:task-id|tool-use-id|output-file|usage)(?:\s[^>]*)?>.*?</(?:task-id|tool-use-id|output-file|usage)>}mi
    STRAY_TAG_RE = %r{</?(?:
      system-reminder |
      task-notification |
      task-id |
      tool-use-id |
      output-file |
      usage |
      subagent_tokens |
      tool_uses |
      duration_ms |
      command-name |
      command-message |
      command-args |
      local-command-stdout |
      local-command-stderr |
      local-command-caveat |
      ide_opened_file |
      ide_selection |
      user-prompt-submit-hook |
      collaboration_mode |
      hook_prompt |
      command_sessions |
      codex_internal_context |
      skills_instructions |
      environment_context |
      user_instructions |
      workspace_roots |
      turn_aborted |
      USER_REQUEST |
      ADDITIONAL_METADATA |
      SYSTEM_MESSAGE |
      USER_SETTINGS_CHANGE |
      CONTEXT_SUMMARY
    )(?:\s[^>]*)?>}ix

    # Cleans Claude session markup from +text+, preserving content inside fenced
    # code blocks untouched.
    def self.strip(text)
      return text if text.nil? || text.empty? || !text.include?("<")

      unless text.include?("```") || text.include?("~~~")
        return clean_segment(text)
      end

      # Split around fenced code blocks so literal XML examples in code stay intact.
      parts = text.split(/(^ {0,3}(?:`{3,}|~{3,})[^\n]*\n.*?^ {0,3}(?:`{3,}|~{3,})[ \t]*$)/m)
      parts.each_with_index.map do |part, idx|
        idx.odd? ? part : clean_segment(part)
      end.join
    end

    def self.clean_segment(text)
      return text unless text.include?("<")

      out = text.gsub(NOISE_BLOCK_RE, "")
      out = out.gsub(UNWRAP_BLOCK_RE) { Regexp.last_match(1).to_s.strip }
      out = out.gsub(TASK_NOTIFICATION_RE) do
        body = Regexp.last_match(1).to_s
        summary = extract_tag(body, "summary")
        status = extract_tag(body, "status")
        if summary && !summary.empty?
          status && !status.empty? ? "[task #{status}: #{summary}]" : "[task: #{summary}]"
        elsif status && !status.empty?
          "[task #{status}]"
        else
          ""
        end
      end
      out = out.gsub(COMMAND_NAME_RE) do
        cmd = Regexp.last_match(1).to_s.strip
        args = Regexp.last_match(2).to_s.strip
        args.empty? ? cmd : "#{cmd} #{args}"
      end
      out = out.gsub(COMMAND_ARGS_RE) { Regexp.last_match(1).to_s.strip }
      out = out.gsub(LOCAL_CMD_OUT_RE) { Regexp.last_match(1).to_s }
      out = out.gsub(STRAY_META_BLOCK_RE, "")
      out = out.gsub(STRAY_TAG_RE, "")
      # Collapse excessive blank lines left after removing metadata blocks.
      out.gsub(/\n{3,}/, "\n\n").strip
    end

    def self.extract_tag(body, name)
      match = body.match(%r{<#{Regexp.escape(name)}(?:\s[^>]*)?>(.*?)</#{Regexp.escape(name)}>}mi)
      match && match[1].to_s.strip
    end
  end
end
