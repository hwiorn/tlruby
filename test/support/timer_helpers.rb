# frozen_string_literal: true

require "support/approved_operations"

# Only the specified operations in this temporary project. A timer grant
# does not extend to anything the woken model asks to run.
module TimerHelpers
  include ApprovedOperations

  def grant_calls(*operations)
    (@grants ||= []).concat(operations)
  end

  def with_screen(*replies, home: nil, project: nil, **options, &test)
    ScreenFolder.make do |base|
      project ||= File.join(base, "project")
      home ||= File.join(base, "home")
      FileUtils.mkdir_p([home, project])
      @grants.to_a.each { |_, tool, args| approve_operation(home, project, tool, args) }
      @grants = []
      super(*replies, home: home, project: project, **options, &test)
    end
  end

  private

  def final_operation(project, name, arguments)
    return [arguments, nil] if name == "timer"

    super
  end
end
