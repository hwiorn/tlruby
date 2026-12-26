# frozen_string_literal: true

require "fileutils"
require "rbconfig"
require "rubygems/installer"
require "rubygems/package"

# The gem of this project, built and then installed without its dependencies
# and without the network, everything below one temporary folder. The release
# test and script/proof read what it holds.
module InstalledGem
  ROOT = File.dirname(__dir__, 2)

  # What the environment says of the home folder and of installed gems while the
  # gem is built, installed and run: all of it below +temporary+.
  def self.elsewhere(temporary)
    home = File.join(temporary, "gems")
    { "HOME" => temporary, "GEM_HOME" => home, "GEM_PATH" => home, "GEM_SPEC_CACHE" => File.join(temporary, "specs") }
  end

  # Returns the folder the files of the gem were installed into.
  def self.install(temporary)
    apart(temporary) do
      spec = Gem::Specification.load(File.join(ROOT, "tlruby.gemspec"))
      file = File.join(temporary, "#{spec.full_name}.gem")
      Gem::DefaultUserInteraction.use_ui(Gem::SilentUI.new) do
        Dir.chdir(ROOT) { Gem::Package.build(spec, false, false, file) }
        Gem::Installer.at(file, install_dir: Gem.dir, ignore_dependencies: true, wrappers: true).install.gem_dir
      end
    end
  end

  def self.files(folder) = Dir.glob("**/*", File::FNM_DOTMATCH, base: folder).select { File.file?(File.join(folder, _1)) }

  # The environment of a command run from the installed gem: nothing of this
  # process's but the search path, and +options+ for Ruby.
  def self.environment(temporary, options)
    elsewhere(temporary).merge("PATH" => ENV.fetch("PATH"), "RUBYOPT" => options)
  end

  # Runs the block with RubyGems and the environment turned to +temporary+.
  def self.apart(temporary)
    environment = ENV.to_h
    paths = [Gem.dir, Gem.path]
    ENV.update(elsewhere(temporary))
    Gem.use_paths(ENV.fetch("GEM_HOME"), [ENV.fetch("GEM_HOME")])
    yield
  ensure
    ENV.replace(environment)
    Gem.use_paths(*paths)
  end
  private_class_method :apart
end
