# frozen_string_literal: true

module TLRuby
  # What a start names and no usual session runs is read when it is first used:
  # compiled code is most of what tlruby holds. A file that names one of these
  # requires this one.
  autoload :Image, "#{__dir__}/image"
  autoload :PlainFrontMatter, "#{__dir__}/plain_front_matter"
  autoload :SettingsEdit, "#{__dir__}/settings_edit"
  autoload :Trash, "#{__dir__}/trash"

  module Agent
    autoload :Budget, "#{__dir__}/agent/budget"
    autoload :Children, "#{__dir__}/agent/children"
    autoload :Goal, "#{__dir__}/agent/goal"
  end

  module LLM
    autoload :OpenAIClient, "#{__dir__}/llm/openai_completions"
    autoload :OpenAICompletions, "#{__dir__}/llm/openai_completions"
    autoload :OpenAIModels, "#{__dir__}/llm/openai_completions"
    autoload :OpenAIResponses, "#{__dir__}/llm/openai_responses"
  end

  module PTC
    autoload :Runner, "#{__dir__}/ptc/runner"
    autoload :Worker, "#{__dir__}/ptc/worker"
  end

  module Session
    autoload :Details, "#{__dir__}/session/details"
    autoload :Export, "#{__dir__}/session/export"
    autoload :List, "#{__dir__}/session/list"
    autoload :Migrate, "#{__dir__}/session/migrate"
  end


  module TUI
    autoload :Checklist, "#{__dir__}/tui/checklist"
    autoload :ChildRuby, "#{__dir__}/tui/child_ruby"
    autoload :GraphView, "#{__dir__}/tui/graph_view"
    autoload :Unwrap, "#{__dir__}/tui/unwrap"
  end
end
