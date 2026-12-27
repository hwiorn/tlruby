# frozen_string_literal: true

module TLRuby
  VERSION = "0.2.0"

  # Loaded on first use, so that --help and --version need neither.
  autoload :Config, "#{__dir__}/tlruby/config"
  autoload :Models, "#{__dir__}/tlruby/models"
  autoload :SystemPrompt, "#{__dir__}/tlruby/system_prompt"
  autoload :SkillSettings, "#{__dir__}/tlruby/skill_settings"
  autoload :Skills, "#{__dir__}/tlruby/skills"
  autoload :PromptTemplates, "#{__dir__}/tlruby/prompt_templates"
  autoload :ProjectTrust, "#{__dir__}/tlruby/project_trust"
  autoload :SkillManager, "#{__dir__}/tlruby/skill_manager"
  # Only an import loads the importer.
  autoload :FolderImport, "#{__dir__}/tlruby/folder_import"
end

require_relative "tlruby/io_buffer_warning"
require_relative "tlruby/error_log"
require_relative "tlruby/hang_watch"
require_relative "tlruby/reporter"
require_relative "tlruby/kernel"
require_relative "tlruby/cli"
