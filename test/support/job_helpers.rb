# frozen_string_literal: true

require "support/approved_operations"

# Only pre-authorize actual bash calls queued for this profile and project.
# An unexpected retry outside the sandbox must never be approved.
module JobHelpers
  include ApprovedOperations

  def calls(*operations, **options)
    reply = super
    @job_grants ||= {}.compare_by_identity
    @job_grants[reply] = operations.filter_map do |_, tool, arguments|
      arguments if tool == "bash" && arguments.is_a?(Hash)
    end
    reply
  end

  def approve_jobs(replies, home, project)
    replies.each do |reply|
      @job_grants&.fetch(reply, [])&.each { |arguments| approve_operation(home, project, "bash", arguments) }
    end
  end

  def with_screen(*replies, home: nil, project: nil, **options, &test)
    ScreenFolder.make do |base|
      project ||= File.join(base, "project")
      home ||= File.join(base, "home")
      FileUtils.mkdir_p([home, project])
      approve_jobs(replies, home, project)
      super(*replies, home: home, project: project, **options, &test)
    end
  end

  def allow(screen, _commands = 1, &progress)
    screen.wait_until("the approved command to proceed", within: patient(10)) do
      flunk "ungranted operation:\n#{screen.text}" if window_rows(screen)

      progress.call
    end
  end
end
