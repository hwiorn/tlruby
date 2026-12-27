# frozen_string_literal: true

# The search from the filesystem root to the working folder, Pi's names of the
# files and the shadowing in a linked worktree are adapted from Pi
# (packages/coding-agent/src/core/resource-loader.ts and
# footer-data-provider.ts at 9d2e941), MIT License, Copyright (c) 2026 Earendil
# Inc. See NOTICE.

require "strscan"
require_relative "modes/print"

module TLRuby
  module SystemPrompt
    # The instruction files of a run: tlruby's and Pi's own, those of other
    # tools, and the files they import with @path, as Claude Code
    # (https://code.claude.com/docs/en/memory) and Gemini CLI (its Memory Import
    # Processor) describe it.
    class Instructions
      # The names that are looked for, from the contextFiles setting.
      class Settings
        NAMES = ["AGENTS.override.md", "AGENTS.md", "AGENTS.MD", "CLAUDE.md", "CLAUDE.MD", "GEMINI.md"].freeze
        # Read only where a folder has none of the names, and only in the project.
        FALLBACKS = [".github/copilot-instructions.md", ".cursor/rules", ".cursorrules", ".windsurfrules",
                     ".clinerules"].freeze
        # The user's files of other tools, under the home folder.
        GLOBALS = { "claude" => ".claude/CLAUDE.md", "codex" => ".codex/AGENTS.md",
                    "gemini" => ".gemini/GEMINI.md" }.freeze

        # What is wrong with the value of contextFiles, or nil.
        def self.problem(value)
          return if value.nil?
          return "contextFiles must be an object" unless value.is_a?(Hash)

          unknown = value.keys - %w[names fallbacks global]
          unless unknown.empty?
            return "contextFiles.#{Instructions.clean(unknown.first)} is not known: use names, fallbacks or global"
          end

          %w[names fallbacks].each do |key|
            list = value[key]
            next if list.nil? || (list.is_a?(Array) && list.all? { |name| name?(name) })

            return "contextFiles.#{key} must be a list of file names, each inside its folder"
          end
          global = value["global"]
          return if global.nil? || (global.is_a?(Array) && (global - GLOBALS.keys).empty?)

          "contextFiles.global must be a list of #{GLOBALS.keys.join(", ")}"
        end

        def self.name?(name)
          name.is_a?(String) && !name.empty? && !name.include?("\0") && !name.start_with?("/", "~") &&
            !name.split("/").include?("..")
        end
        private_class_method :name?

        # @dynamic names, fallbacks, project_names, project_fallbacks, global_files, home
        attr_reader :names, :fallbacks, :project_names, :project_fallbacks, :global_files, :home

        # +mine+ and +theirs+ are contextFiles of the user's and of the
        # project's settings, already checked. A project's lists count only in
        # its own folders, and it cannot turn on the user's global files.
        def initialize(mine = nil, theirs = nil, home: nil)
          none = {} #: Hash[String, untyped] # untyped: what contextFiles holds
          mine ||= none
          theirs ||= none
          @home = home
          @names = mine["names"] || NAMES
          @fallbacks = mine["fallbacks"] || FALLBACKS
          @project_names = theirs["names"] || @names
          @project_fallbacks = theirs["fallbacks"] || @fallbacks
          wanted = mine["global"] || [] #: Array[String]
          @global_files = home ? wanted.map { |tool| File.join(home, GLOBALS.fetch(tool)) } : []
        end
      end

      # One file that is to be read.
      class Entry
        # +real+ is where the file is that was read, +shown+ the path the user
        # is told, +bound+ the folder its imports have to stay in, and +own+
        # says that it is one of the user's own files.
        # @dynamic path, real, shown, text, bound, own, size, depth, children
        attr_reader :path, :real, :shown, :text, :bound, :own, :size, :depth, :children

        # What goes into the prompt, or nil when it is left out, and the paths
        # that it imports once they are looked for.
        # @dynamic included, included=, imports, imports=
        attr_accessor :included, :imports

        def initialize(path, text, real:, shown:, bound:, own:, size:, depth:)
          @path = path
          @real = real
          @shown = shown
          @own = own
          @cut = text.bytesize > FILE_LIMIT
          @text = @cut ? Instructions.head(text, FILE_LIMIT) : text
          @bound = bound
          @size = size
          @depth = depth
          @children = [] #: Array[Entry]
        end

        def cut? = @cut
      end

      # Claude Code's file of the user's private notes on a project.
      LOCAL = "CLAUDE.local.md"
      # Pi has no limits. One file may take about a third of a 200,000 token
      # window, and all of them together two thirds, which leaves room for the
      # task itself. No file written to be read as instructions comes near.
      FILE_LIMIT = 256 * 1024
      TOTAL_LIMIT = 2 * FILE_LIMIT
      # Claude Code follows four imports deep and Gemini CLI five.
      MAX_DEPTH = 5
      # The most files that are imported, and the most different words after an
      # @ that are looked at in one file.
      MAX_IMPORTS = 100
      MAX_PATHS = 1000
      # Where Linux lists what a process has open.
      OPEN_FILES = "/proc/self/fd"
      CUT = "[tlruby cut this file here: the rest of it is not included]"
      IMPORT = /(?<!\S)@((?:\\ |[^\s\0])+)/
      # What opens and ends HTML comments, code spans and paragraphs.
      MARKS = /<!--|-->|`+|\n[ \t\r]*(?=\n)/
      # What a mark is, by its first byte, and the kinds that are not runs of
      # backticks, whose kind is their length.
      BACKTICK = "`".ord
      LESS_THAN = "<".ord
      HYPHEN = "-".ord
      COMMENT_OPEN = -1
      COMMENT_END = -2
      BLANK_LINE = 0
      FENCE = /\A[ \t]*(?:>[ \t]*)*(`{3,}(?=[^`]*\z)|~{3,})/
      LIST_ITEM = /\A {0,3}(?:[-*+]|\d{1,9}[.)])(?:\s|\z)/
      FRONT_MATTER = /\A---[ \t]*\r?\n(.*?)^---[ \t]*\r?$/m
      ALWAYS_APPLY = /^alwaysApply:[ \t]*true[ \t\r]*(?:#.*)?$/
      SECRET_NAME = /\A(?:\.env(?:\.(?!(?:example|sample|template|dist)\z).*)?|.+\.env|auth\.json|
                         credentials(?:\.json|\.ya?ml)?|secrets?\.(?:json|ya?ml|toml)|
                         \.netrc|\.npmrc|\.pypirc|\.git-credentials|id_(?:rsa|dsa|ecdsa|ed25519)(?:_sk)?|
                         .+\.(?:pem|key|p12|pfx|jks|keystore|kdbx))\z/ix
      SECRET_PLACE = %r{/(?:\.ssh|\.aws|\.gnupg|\.git)/|/\.(?:tlruby|pi)/(?:agent/)?models\.json\z}i
      PRIVATE_KEY = /^-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY(?: BLOCK)?-----\r?$/
      # Only the start of a tag that would end a block is rewritten, so that the
      # rest of the text is as its author wrote it.
      CLOSING_TAG = %r{<(?=\s*/\s*project_(?:instructions|context)(?![\w-]))}i

      # What is shown of the files that were read, or nil when there are none.
      def self.listing(files)
        "Context files: #{files.map { |path| clean(path) }.join(", ")}" unless files.empty?
      end

      # +text+ as one line that the terminal takes as text only.
      def self.clean(text) = Modes::Print.clean(CLI.text(text)).tr("\n\t", "  ")

      # The first +bytes+ of +text+, ending with a line where one ends there.
      def self.head(text, bytes)
        head = text.byteslice(0, bytes).to_s.scrub("")
        line = head.rindex("\n")
        line ? head[0..line].to_s : head
      end

      # @dynamic notices
      attr_reader :notices

      def initialize(notices, settings = Settings.new)
        @notices = notices
        @settings = settings
        @left = TOTAL_LIMIT
        @seen = {} #: Hash[String, bool]
        @imports = 0
      end

      # The user's files, then those of the folders from the root to +cwd+, each
      # file once and followed by what it imports: its path, its content and the
      # path to show for it.
      def found(cwd, agent_dir)
        @left = TOTAL_LIMIT
        @imports = 0
        user, *folders = direct(cwd, agent_dir)
        entries = without_copies([*user, *folders.flatten(1)].uniq(&:real))
        # What is nearest to the work is kept first when not everything fits.
        first = [*user, *folders.reverse.flatten(1)] & entries
        @seen = first.to_h { |entry| [entry.real, true] }
        first.each { |entry| charge(entry) }
        first.each { |entry| follow(entry) }
        entries.flat_map { |entry| flat(entry) }.filter_map do |entry|
          text = entry.included
          [entry.path, text, entry.shown] if text
        end
      end

      # Read only below the trusted working directory. Count imported files in
      # the digest of the instruction that brought them into this conversation.
      def descendants(cwd, path, shown)
        root = File.realpath(cwd)
        folder = File.realpath(path)
        folder = File.dirname(folder) unless File.directory?(folder)
        return unless within?(folder, root) && folder != root

        @child_root = root
        folders = [] #: Array[String]
        until folder == root
          folders << folder
          folder = File.dirname(folder)
        end
        entries = folders.reverse.flat_map { |dir| folder_files(dir, root, nil) }.uniq(&:real)
        @seen = entries.to_h { |entry| [entry.real, true] }
        entries.each { |entry| follow(entry) }
        # Large imports must not crowd out small nested rules. Presentation
        # still follows the order of folders and the import graph.
        entries.flat_map { |entry| flat(entry) }.sort_by(&:size).each { |entry| charge(entry) }
        files = [] #: Array[[String, String, String]]
        entries.each do |entry|
          group = flat(entry).filter_map do |item|
            text = item.included
            [item.path, text, item.shown] if text
          end #: Array[[String, String, String]]
          digest = Digest::SHA256.hexdigest(JSON.generate(group))
          next if shown[entry.real] == digest

          shown[entry.real] = digest
          files.concat(group)
        end
        section(files)
      end

      def section(files)
        return if files.empty?

        ["Project-specific instructions and guidelines:", *files.map { |path, content| block(path, content) }]
          .join("\n\n")
      end

      # The file's text, or its first +bytes+, or nil when it is no regular file
      # or, with a notice, cannot be read.
      def read(path, bytes = nil)
        opened(path) { |file, _| text_of(file, bytes) }
      end

      private

      # The files that are named by no other: the user's, then one list for each
      # folder from the root to +cwd+.
      def direct(cwd, agent_dir)
        tree = git_of(cwd)&.first
        # A work tree that holds the user's own folder is their home, not a project.
        tree = nil if tree && agent_dir && within?(real(agent_dir), tree)
        root = tree || real(cwd)
        hidden = shadowed(cwd)
        folders = [cwd]
        folders << File.dirname(folders.last.to_s) until folders.last == File.dirname(folders.last.to_s)
        [user_files(agent_dir), *folders.reverse.map { |folder| folder_files(folder, root, hidden) }]
      end

      def user_files(agent_dir)
        files = @settings.global_files.filter_map do |path|
          load(path, bound: real(File.dirname(path)), own: true)
        end
        own = main_file(agent_dir, @settings.names, bound: real(agent_dir), own: true) if agent_dir
        own ? [*files, own] : files
      end

      # One of the names, else what other tools left there, and the private notes.
      def folder_files(folder, root, hidden)
        here = real(folder)
        inside = within?(here, root)
        home = inside ? root : here
        names = inside ? @settings.project_names : @settings.names
        main = main_file(folder, names, bound: root, inside: home)
        files = [] #: Array[Entry]
        if main
          files << main unless File.join(here, main.path.delete_prefix(File.join(folder, ""))) == hidden
        elsif inside
          files = @settings.project_fallbacks.flat_map { |name| fallback(File.join(folder, name), root) }
        end
        local = load(File.join(folder, LOCAL), bound: root, inside: home)
        local ? [*files, local] : files
      end

      # The first of +names+ in +folder+ that can be read.
      def main_file(folder, names, bound:, inside: bound, own: false)
        tried = [] #: Array[String]
        names.each do |name|
          path = File.join(folder, name)
          # Where the file system takes no note of case (macOS), AGENTS.MD opens
          # the file AGENTS.md: what was said of it is not said again. Only the
          # names are compared, as the folder may hold bytes that are no text.
          next if tried.any? { |other| File.basename(other).casecmp?(name) && File.identical?(other, path) }

          tried << path
          entry = load(path, bound: bound, inside: inside, own: own)
          return entry if entry
        end
        nil
      end

      def fallback(path, root)
        return rule_files(path, root) if File.directory?(path)

        entry = load(path, bound: root)
        entry ? [entry] : []
      end

      # Cursor's rules that always apply, or the Markdown files of another
      # tool's folder.
      def rule_files(folder, root)
        return refuse(folder, nil, "leads outside #{root}") || [] unless within?(real(folder), root)

        cursor = folder.end_with?("/.cursor/rules")
        Dir.children(folder).sort.filter_map do |name|
          path = File.join(folder, name)
          next unless name.end_with?(cursor ? ".mdc" : ".md") && File.file?(path)

          entry = load(path, bound: root)
          entry if entry && (!cursor || entry.text[FRONT_MATTER, 1]&.match?(ALWAYS_APPLY))
        end
      rescue SystemCallError => error
        notify("Warning: Could not read #{folder}: #{error.message}")
        []
      end

      # The file that +path+ opens, if it may be read. +inside+ is the folder it
      # belongs to.
      #
      # Pi follows every link. Here a repository cannot ship a link that takes
      # any file of the user's to the model: a link that leads out of its folder
      # is followed only to a file that bears the name of instructions, since
      # people share one such file between projects, and the user's own links
      # are followed anywhere. No file that holds secrets is read, and nothing
      # that is not a regular file.
      def load(path, bound:, inside: bound, own: false, from: nil, depth: 0)
        opened(path) do |file, target|
          root = @child_root
          next refuse(path, from, "leads outside #{root}") if root && !within?(target, root)

          named = Settings::NAMES.include?(File.basename(target))
          outside = !within?(target, inside)
          # Only a link that lies in the folder may lead out of it.
          if outside && !((own || named) && within?(real(File.dirname(path)), inside))
            next refuse(path, from, "leads outside #{inside}")
          end
          next secret(path, from) if stored?(path, target, own || outside ? target : target.delete_prefix(inside))

          # Room for a byte order mark and one byte more than the limit.
          text = text_of(file, FILE_LIMIT + 4)
          # A file of instructions may well show what a key looks like.
          next secret(path, from) if (outside || !named) && text.match?(PRIVATE_KEY)

          Entry.new(path, text, real: target, shown: outside && !own ? target : path, bound: bound, own: own,
                                size: file.size, depth: depth)
        end
      end

      # Yields the regular file that +path+ opens and where that very file is,
      # so that what is judged is what is read. Opening never waits: not for the
      # writer of a pipe, and no device is opened.
      def opened(path)
        return special(path) unless File.file?(path)

        File.open(path, File::RDONLY | File::NONBLOCK | File::NOCTTY) do |file|
          file.binmode
          yield file, location(file, path) if file.stat.file?
        end
      rescue SystemCallError => error
        notify("Warning: Could not read #{path}: #{error.message}")
      end

      def location(file, path)
        File.readlink(File.join(OPEN_FILES, file.fileno.to_s))
      rescue SystemCallError
        # There is no such list (macOS): the resolved path counts only while it
        # names the very file that is open.
        target = File.realpath(path)
        named = File.stat(target)
        held = file.stat
        raise Errno::ESTALE, path unless named.dev == held.dev && named.ino == held.ino

        target
      end

      def text_of(file, bytes)
        (file.read(bytes) || +"").force_encoding(Encoding::UTF_8).scrub.delete_prefix("\uFEFF")
      end

      # A link to a pipe, a device or a socket is worth a word. What only bears
      # the name is passed over, as in Pi.
      def special(path)
        return unless File.symlink?(path) && File.exist?(path) && !File.directory?(path)

        notify("Warning: #{path} leads to what is not a regular file, so it is not read")
      end

      def stored?(path, target, place)
        SECRET_PLACE.match?(place.scrub) || [path, target].any? { |file| SECRET_NAME.match?(File.basename(file).scrub) }
      end

      def secret(path, from) = refuse(path, from, "looks like a secret store")

      def refuse(path, from, reason)
        named = from ? "#{from} imports #{path}, which" : path
        notify("Warning: #{named} #{reason}, so it is not read")
      end

      # A file under a name Pi does not know is left out when another one that is
      # read says the same and imports the same.
      def without_copies(entries)
        pi = entries.select do |entry|
          name = File.basename(entry.path)
          name != "GEMINI.md" && Settings::NAMES.include?(name) && !@settings.global_files.include?(entry.path)
        end
        said = pi.to_h { |entry| [[entry.text, targets(entry)], true] }
        entries.select do |entry|
          next true if pi.include?(entry)

          key = [entry.text, targets(entry)]
          next false if said[key]

          said[key] = true
        end
      end

      # Puts as much of the file in as there is room for.
      def charge(entry)
        text = entry.text
        limit = "the instruction files together are limited to #{TOTAL_LIMIT} bytes"
        if @left.zero? && !text.empty?
          notify("Warning: #{entry.path} is left out of the system prompt: #{limit}")
          return
        end

        whole = !entry.cut?
        if text.bytesize > @left
          text = Instructions.head(text, @left)
          @left = 0
          whole = false
          notify("Warning: #{entry.path} is cut in the system prompt: #{limit}")
        else
          @left -= text.bytesize
          unless whole
            notify("Warning: #{entry.path} is #{entry.size} bytes; only its first #{FILE_LIMIT} are in the " \
                   "system prompt")
          end
        end
        entry.included = whole ? text : "#{text}\n#{CUT}"
      end

      # What +entry+ imports, level by level, so that a file is read at the
      # least depth that names it.
      def follow(entry)
        queue = [entry]
        while (from = queue.shift)
          targets(from).each do |path|
            child = import(path, from) or next
            charge(child) unless @child_root
            from.children << child
            queue << child
          end
        end
      end

      # A path that names no file is left as text: it may be a mention or the
      # name of a package.
      def import(path, from)
        return special(path) unless File.file?(path)
        return if @seen[real(path)]

        if @imports == MAX_IMPORTS
          return notify("Warning: only #{MAX_IMPORTS} files are imported; the rest that #{from.path} names are " \
                        "not read")
        end
        @imports += 1
        if from.depth >= MAX_DEPTH
          return notify("Warning: #{from.path} imports #{path}, which is not read: imports are followed " \
                        "#{MAX_DEPTH} deep")
        end
        child = load(path, bound: from.bound, own: from.own, from: from.path, depth: from.depth + 1)
        @seen[child.real] = true if child
        child
      end

      def targets(entry)
        entry.imports ||= named_paths(entry)
      end

      # The paths after an @ that starts a word, from the folder of the file.
      def named_paths(entry)
        folder = File.dirname(entry.path)
        home = @settings.home
        words = prose(entry.text).scan(IMPORT).flatten.uniq
        if words.size > MAX_PATHS
          notify("Warning: #{entry.path} has more than #{MAX_PATHS} different words after an @; only the first " \
                 "#{MAX_PATHS} are looked at")
        end
        words.first(MAX_PATHS).filter_map do |word|
          path = word.to_s.gsub("\\ ", " ")
          if path.start_with?("~")
            File.join(home, path.delete_prefix("~/")) if home && path.start_with?("~/")
          else
            File.absolute_path(path, folder)
          end
        end
      end

      # The text without what nothing is imported from: fenced and indented
      # code, code spans and HTML comments.
      def prose(text)
        fence = nil #: String?
        list = false
        indented = false
        blank = true
        lines = text.each_line.map do |line|
          if fence
            rest = line.strip.sub(/\A[> \t]*/, "")
            fence = nil if rest.start_with?(fence) && rest.delete(fence[0].to_s).empty?
            next "\n"
          end

          empty = line.strip.empty?
          # Indented lines are code after an empty line, unless a list goes on.
          indented = !list && !empty && (blank || indented) && line.start_with?("    ", "\t")
          unless indented || empty
            list = true if LIST_ITEM.match?(line)
            list = false if line.start_with?("#") || (blank && !LIST_ITEM.match?(line) && line.match?(/\A\S/))
          end
          blank = empty
          next "\n" if indented

          fence = line[FENCE, 1]
          fence ? "\n" : line
        end
        without_spans(lines.join)
      end

      # The text with a mark in place of each HTML comment and code span. It is
      # read once forward for its marks and once back to pair them, so that the
      # time grows with the length of the text whatever it holds. A hostile file
      # is mostly marks, so no mark costs a string.
      def without_spans(text)
        froms, kinds = marks_of(text)
        stops = stops_of(froms, kinds, text.bytesize)
        # Pieces are moved as bytes: in characters, each move would read what
        # is already kept again.
        bytes = text.b
        kept = "".b
        done = 0
        froms.each_with_index do |from, index|
          stop = stops[index]
          next unless stop && from >= done

          kept.bytesplice(kept.bytesize, 0, bytes, done, from - done)
          kept << "`"
          done = stop
        end
        kept.bytesplice(kept.bytesize, 0, bytes, done, bytes.bytesize - done)
        kept.force_encoding(text.encoding)
      end

      # The byte each mark starts at, and what it is: the length of a run of
      # backticks, or one of the three others.
      def marks_of(text)
        scanner = StringScanner.new(text)
        froms = [] #: Array[Integer]
        kinds = [] #: Array[Integer]
        while scanner.skip_until(MARKS)
          size = scanner.matched_size.to_i
          from = scanner.pos - size
          froms << from
          kinds << case text.getbyte(from)
                   when BACKTICK then size
                   when LESS_THAN then COMMENT_OPEN
                   when HYPHEN then COMMENT_END
                   else BLANK_LINE
                   end
        end
        [froms, kinds]
      end

      # Where what each mark opens ends, or nil where it opens nothing. A run of
      # backticks is closed by the next run of its length in the same paragraph,
      # and a comment without an end runs to the end of the text.
      def stops_of(froms, kinds, size)
        stops = Array.new(kinds.size) #: Array[Integer?]
        runs = {} #: Hash[Integer, Integer]
        comment = size
        (kinds.size - 1).downto(0) do |index|
          kind = kinds.fetch(index)
          case kind
          when COMMENT_END then comment = froms.fetch(index) + "-->".bytesize
          when COMMENT_OPEN then stops[index] = comment
          when BLANK_LINE then runs.clear
          else
            stops[index] = runs[kind]
            runs[kind] = froms.fetch(index) + kind
          end
        end
        stops
      end

      def flat(entry) = [entry, *entry.children.flat_map { |child| flat(child) }]

      # A linked worktree inside its own repository has its own copy of the file
      # at the repository's root, which is then left out.
      def shadowed(cwd)
        root, common = git_of(cwd)
        return unless root && common

        main = File.dirname(common)
        git = File.join(main, ".git")
        return unless root.start_with?(File.join(main, "")) && File.exist?(git) && File.realpath(git) == common

        file = main_file(root, @settings.project_names, bound: root)
        File.join(main, file.path.delete_prefix(File.join(root, ""))) if file
      end

      # The work tree around +folder+ and the folder its repository keeps what
      # its work trees share.
      def git_of(folder)
        git = File.join(folder, ".git")
        unless File.exist?(git)
          parent = File.dirname(folder)
          return parent == folder ? nil : git_of(parent)
        end

        if File.file?(git)
          named = File.read(git).strip
          return unless named.start_with?("gitdir: ")

          git = File.expand_path(named.delete_prefix("gitdir: "), folder)
        end
        return unless File.exist?(File.join(git, "HEAD"))

        shared = File.join(git, "commondir")
        common = File.file?(shared) ? File.expand_path(File.read(shared).strip, git) : git
        [File.realpath(folder), File.realpath(common)]
      rescue SystemCallError
        nil
      end

      # Where the links of +path+ lead, or +path+ itself when that cannot be told.
      def real(path)
        File.realpath(path)
      rescue SystemCallError
        path
      end

      def within?(path, folder) = path == folder || path.start_with?(File.join(folder, ""))

      def notify(notice)
        line = Instructions.clean(notice)
        @notices << line unless @notices.include?(line)
        nil
      end

      def block(path, content)
        name = path.scrub.gsub(/["<>\n]/, "\"" => "&quot;", "<" => "&lt;", ">" => "&gt;", "\n" => "&#10;")
        "<project_instructions path=\"#{name}\">\n#{content.gsub(CLOSING_TAG, "&lt;")}\n</project_instructions>"
      end
    end
  end
end
