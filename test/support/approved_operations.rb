# frozen_string_literal: true

require "json"
require "support/fake_llm"
require "tlruby/tools/edit"
require "tlruby/tools/policy"
require "tlruby/tools/sandbox"
require "tlruby/tools/write"

# Lets a test whose command has no screen run one exact call: the answer is
# "always" from the real policy, so it covers this profile, work folder, tool
# and arguments and nothing else. The sandbox stays on.
module ApprovedOperations
  # +project+ is the folder tlruby is started in and +name+ is "bash", "edit" or
  # "write". +arguments+ are those of the call the fake model makes. Fails when
  # the call cannot be granted, as a command on a system that cannot confine it.
  def approve_operation(home, project, name, arguments)
    FakeLLM.mark_told(home)
    given = JSON.parse(JSON.generate(arguments))
    final, path = final_operation(project, name, given)
    policy = TLRuby::Tools::Policy.new(cwd: project, folder: File.join(home, ".tlruby", "agent"),
                                       session_id: "fixture", sandbox: TLRuby::Tools::Sandbox.new(cwd: project),
                                       confirm: ->(_reason, _call, once_only) { once_only ? :deny : :always })
    permit = policy.permit(TLRuby::LLM::ToolCall.new(id: "fixture", name: name, arguments: final), path)

    assert_instance_of TLRuby::Tools::Policy::Permit, permit, permit.to_s
  end

  private

  # The arguments as the tool will run them, and the file it says it changes.
  def final_operation(project, name, arguments)
    case name
    when "bash", "subagent", "ptc" then [arguments, nil]
    when "write" then [arguments, TLRuby::Tools::Write.new(cwd: project).changed_path(arguments)]
    when "edit"
      edit = TLRuby::Tools::Edit.new(cwd: project)
      prepared = edit.prepare_arguments(arguments)
      [prepared, edit.changed_path(prepared)]
    else raise ArgumentError, "no fixture grant for the tool #{name}"
    end
  end
end
