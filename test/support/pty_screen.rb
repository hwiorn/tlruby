# frozen_string_literal: true

require_relative "clean_environment"
require_relative "patience"
require_relative "screen_folder"
require "pty"
require "io/console"
require "minitest"
require "ratatui"
require "strscan"

# Runs a command in a pseudo terminal and keeps a small virtual screen by reading
# what it writes. Ending the block kills every process of the session.
class PTYScreen
  COLS = 80
  ROWS = 24
  WITHIN = if ENV.keys.any? { |key| key.start_with?("RBS_TEST_") }
             32.0
           elsif ENV["CI"]
             12.0
           else
             8.0
           end
  # What a terminal says to the questions about the keyboard: the enhancement
  # flags first and then its attributes.
  ANSWERS = {
    kitty: { "?u" => "\e[?0u", "c" => "\e[?62;22c" },
    plain: { "c" => "\e[?62;22c" },
    half: { "?u" => "\e[?0u" },
    silent: {}
  }.freeze
  KEYS = {
    enter: "\r", newline: "\n", esc: "\e", backspace: "\x7F", delete: "\e[3~", left: "\e[D", right: "\e[C",
    ctrl_c: "\x03", ctrl_d: "\x04", ctrl_g: "\a", ctrl_z: "\x1A", shift_enter: "\e[13;2u"
  }.freeze
  # A shell that says how the terminal is set before and after the command, and
  # stays so that the terminal stays open.
  SHELL = 'stty -g; "$@"; echo "EXIT $?"; stty -g; echo DONE; read line'
  # The same with job control, for a command that stops itself.
  JOB_SHELL = 'set -m; stty -g; "$@"; echo STOPPED; stty -g; read line; fg >/dev/null; ' \
              'echo "EXIT $?"; stty -g; echo DONE; read line'
  # The bit of BSD's local flags that the kernel keeps for itself: set on a
  # return to canonical mode, cleared with the next input. No program sets it.
  BSD_PENDIN = 0x2000_0000

  # How a cell is drawn: colours are nil (the terminal's own), a palette number
  # or [red, green, blue].
  Pen = Data.define(:fg, :bg, :bold, :dim, :reverse, :italic, :underline)
  PLAIN = Pen.new(fg: nil, bg: nil, bold: false, dim: false, reverse: false, italic: false, underline: false)

  # The interpreter of the output.
  class Grid
    attr_reader :cols, :rows, :x, :y, :cursor_visible, :alternate, :paste, :keyboard_pushes, :osc, :clears

    def placements = @placements.values

    def initialize(cols, rows)
      @cols = cols
      @rows = rows
      @x = @y = 0
      @cells = blank
      @saved = nil
      @history = []
      @alternate = false
      @cursor_visible = true
      @paste = false
      @keyboard_pushes = 0
      @osc = []
      @placements = {}
      @clears = 0
      @pending = +"".b
      @pen = PLAIN
    end

    def resize(cols, rows)
      @cells = Array.new(rows) { |row| Array.new(cols) { |col| @cells.dig(row, col) || [" ", PLAIN] } }
      if (saved = @saved)
        @saved = Array.new(rows) { |row| Array.new(cols) { |col| saved.dig(row, col) || [" ", PLAIN] } }
      end
      @cols = cols
      @rows = rows
      @x = [@x, cols - 1].min
      @y = [@y, rows - 1].min
    end

    def primary
      @history + (@saved || @cells).map { |row| row.map(&:first).join.rstrip }
    end

    def line(row) = @cells.fetch(row).map(&:first).join

    def lines = (0...@rows).map { |row| line(row) }

    # Every row as cells of [character, Pen].
    def styled = @cells.map(&:dup)

    # Yields what the terminal is asked, such as "c" or "?u", or the whole
    # answer when it is the grid that knows it.
    def feed(bytes, &asked)
      @pending << bytes
      text = @pending.dup.force_encoding(Encoding::UTF_8)
      cut = Grid.cut(text)
      scanner = StringScanner.new(text.byteslice(0, text.bytesize - cut).scrub)
      nil while !scanner.eos? && step(scanner, &asked)
      @pending = (scanner.rest + text.byteslice(text.bytesize - cut, cut).to_s).b
    end

    # How many bytes at the end of +text+ are of a character that a read cut,
    # which wait for the rest.
    def self.cut(text)
      cut = 0
      cut += 1 while cut < 4 && !text.byteslice(0, text.bytesize - cut).valid_encoding?
      text.byteslice(0, text.bytesize - cut).valid_encoding? ? cut : 0
    end

    private

    def blank = Array.new(@rows) { blank_row }

    def blank_row = Array.new(@cols) { [" ", PLAIN] }

    # Takes one token, or answers false for one that is not complete yet.
    def step(scanner, &asked)
      if scanner.scan(/\e\[([<>=?]?)([0-9;:]*)([ -\/]*)([@-~])/)
        control(scanner[1], scanner[2], scanner[4], &asked)
      elsif scanner.scan(/\e\](.*?)(?:\a|\e\\)/m)
        @osc << scanner[1]
        @placements[[@x, @y]] = [:iterm, @x, @y] if scanner[1].start_with?("1337;File=inline=1;")
        asked.call("11?") if scanner[1] == "11;?"
      elsif scanner.scan(/\e7/)
        @saved_cursor = [@x, @y]
      elsif scanner.scan(/\e8/)
        @x, @y = @saved_cursor if @saved_cursor
        true
      elsif scanner.scan(/\e_G([^;]+);.*?\e\\/m)
        attrs = scanner[1].split(",").map { _1.split("=", 2) }.to_h
        id = attrs["i"]
        @placements[id] = [:kitty, @x, @y] if attrs["a"] == "T"
        @placements.delete(id) if attrs["d"] == "I"
        true
      elsif scanner.scan(/\eP(.*?)\e\\/m)
        @placements[[@x, @y]] = [:sixel, @x, @y] if scanner[1].start_with?("0;1;0q")
        true
      elsif scanner.check(/\e(?:P|_|\]1337;)/) && scanner.rest_size < 131_072
        return false
      elsif scanner.scan(/\e[ -\/]*[0-OQ-Z\\^-~]/)
        true
      elsif scanner.check(/\e/)
        return false if scanner.rest_size < 4096

        scanner.getch
      elsif (plain = scanner.scan(/[^\e\x00-\x1f\x7f]+/))
        plain.each_grapheme_cluster { |cluster| put(cluster) }
      else
        move(scanner.getch)
      end
      true
    end

    def move(character)
      case character
      when "\r" then @x = 0
      when "\n" then down
      when "\b" then @x = [@x - 1, 0].max
      when "\t" then @x = [((@x / 8) + 1) * 8, @cols - 1].min
      end
    end

    def down
      return @y += 1 if @y < @rows - 1

      @history << @cells.first.map(&:first).join.rstrip unless @alternate
      @cells.shift
      @cells << blank_row
    end

    def put(cluster)
      width = cluster.ascii_only? ? 1 : Ratatui::Span.raw(cluster).width
      return join(cluster) if width.zero?

      if @x + width > @cols
        @x = 0
        down
      end
      blank_halves(@cells[@y], width)
      @cells[@y][@x] = [cluster, @pen]
      (1...width).each { |offset| @cells[@y][@x + offset] = ["", @pen] }
      @x += width
    end

    # A mark of no width belongs to the character before the cursor.
    def join(mark)
      character, pen = @cells[@y][[@x - 1, 0].max]
      @cells[@y][[@x - 1, 0].max] = [character + mark, pen]
    end

    # As a terminal does, writing over one half of a wide character blanks the
    # other.
    def blank_halves(row, width)
      row[@x - 1] = [" ", PLAIN] if @x.positive? && row[@x].first == ""
      row[@x + width] = [" ", PLAIN] if @x + width < @cols && row[@x + width].first == ""
    end

    def control(prefix, given, final, &asked)
      numbers = given.split(";").map(&:to_i)
      first = [numbers[0].to_i, 1].max
      case [prefix, final]
      in ["", "H" | "f"] then place(first - 1, [numbers[1].to_i, 1].max - 1)
      in ["", "A"] then place(@y - first, @x)
      in ["", "B"] then place(@y + first, @x)
      in ["", "C"] then place(@y, @x + first)
      in ["", "D"] then place(@y, @x - first)
      in ["", "G"] then place(@y, first - 1)
      in ["", "d"] then place(first - 1, @x)
      in ["", "J"] then erase_screen(numbers[0].to_i)
      in ["", "X"] then @placements.delete([@x, @y])
      in ["", "K"] then erase_line(numbers[0].to_i)
      in ["?", "h" | "l"] then numbers.each { |mode| private_mode(mode, final == "h") }
      in [">", "u"] then @keyboard_pushes += 1
      in ["<", "u"] then @keyboard_pushes -= first
      in ["?", "u"] then asked.call("?u")
    in ["?", "n"] if numbers == [996] then asked.call("996n")
      in ["", "c"] then asked.call("c")
      # Every terminal says where its cursor is, so the grid gives the answer.
      in ["", "n"] if numbers == [6] then asked.call("\e[#{@y + 1};#{@x + 1}R")
      in ["", "m"] then select_pen(numbers.empty? ? [0] : numbers)
      else true
      end
    end

    def select_pen(numbers)
      until numbers.empty?
        number = numbers.shift
        @pen = case number
               when 0 then PLAIN
               when 1 then @pen.with(bold: true)
               when 2 then @pen.with(dim: true)
               when 3 then @pen.with(italic: true)
               when 4 then @pen.with(underline: true)
               when 7 then @pen.with(reverse: true)
               when 22 then @pen.with(bold: false, dim: false)
               when 23 then @pen.with(italic: false)
               when 24 then @pen.with(underline: false)
               when 27 then @pen.with(reverse: false)
               when 30..37 then @pen.with(fg: number - 30)
               when 90..97 then @pen.with(fg: number - 82)
               when 38 then @pen.with(fg: extended(numbers))
               when 39 then @pen.with(fg: nil)
               when 40..47 then @pen.with(bg: number - 40)
               when 100..107 then @pen.with(bg: number - 92)
               when 48 then @pen.with(bg: extended(numbers))
               when 49 then @pen.with(bg: nil)
               when 58 then extended(numbers) && @pen
               else @pen
               end
      end
    end

    # What follows 38, 48 or 58: a palette number or three parts of a colour.
    def extended(numbers) = numbers.shift == 5 ? numbers.shift : numbers.shift(3)

    def place(row, col)
      @y = row.clamp(0, @rows - 1)
      @x = col.clamp(0, @cols - 1)
    end

    def erase_screen(part)
      @clears += 1 if part == 2
      return @cells = blank if part >= 2

      rows = part.zero? ? (@y + 1...@rows) : (0...@y)
      rows.each { |row| @cells[row] = blank_row }
      erase_line(part)
    end

    def erase_line(part)
      cols = { 0 => (@x...@cols), 1 => (0..@x) }.fetch(part) { (0...@cols) }
      cols.each { |col| @cells[@y][col] = [" ", PLAIN] }
    end

    def private_mode(mode, on)
      case mode
      when 25 then @cursor_visible = on
      when 2004 then @paste = on
      when 1047, 1049
        return if on == @alternate

        if on
          @origin = [@x, @y]
          @saved, @cells = @cells, blank
          @x = @y = 0
        else
          @cells, @saved = @saved, nil
          @x, @y = @origin
          resize(@cols, @rows)
        end
        @alternate = on
      end
    end
  end

  attr_reader :pid

  # The shell that runs +script+. The bash of macOS sees a job stop only when it
  # is interactive (Apple's jobs.c asks wait for stops by interactive_shell),
  # and an interactive bash puts the terminal's settings back by itself, which
  # would hide what the command left. So job control is dash's there, which
  # does neither.
  def self.shell_command(script, platform = RUBY_PLATFORM)
    return ["/bin/dash", "-c", script] if platform.include?("darwin") && script.start_with?("set -m")

    ["bash", "--norc", "--noprofile", "-c", script]
  end

  # Runs +argv+ with +env+ in +chdir+, under +shell+ when one is given, and
  # yields the screen.
  def self.run(argv, env:, cols: COLS, rows: ROWS, chdir: Dir.pwd, terminal: :kitty, shell: SHELL)
    screen = new(argv, env: env, cols: cols, rows: rows, chdir: chdir, terminal: terminal, shell: shell)
    begin
      yield screen
    ensure
      screen.close
    end
  end

  def initialize(argv, env:, cols:, rows:, chdir:, terminal:, shell:)
    @grid = Grid.new(cols, rows)
    # A Hash says what this terminal answers: a String, or an Array of the
    # pieces it arrives in.
    @answers = terminal.is_a?(Hash) ? terminal : ANSWERS.fetch(terminal)
    @output = +"".b
    @lock = Thread::Mutex.new
    @changed = Thread::ConditionVariable.new
    @writing = Thread::Mutex.new
    @done = false
    command = shell ? [*PTYScreen.shell_command(shell), "bash", *argv] : argv
    sized = "stty cols #{Integer(cols)} rows #{Integer(rows)}; cd \"$0\" && exec \"$@\""
    @reader, @writer, @pid = PTY.spawn(env, "sh", "-c", sized, chdir, *command)
    @thread = Thread.new { read }
  end

  def type(text) = @writing.synchronize { @writer.write(text) }

  def key(name) = type(KEYS.fetch(name))

  def resize(cols, rows)
    @lock.synchronize { @grid.resize(cols, rows) }
    @reader.winsize = [rows, cols]
  end

  def primary = @lock.synchronize { @grid.primary.join("\n") }

  def lines = @lock.synchronize { @grid.lines }

  def text = lines.join("\n")

  # Every row as cells of [character, Pen].
  def styled = @lock.synchronize { @grid.styled }

  # All that was written, but for a character the last read cut.
  def output
    text = @lock.synchronize { @output.dup }.force_encoding(Encoding::UTF_8)
    text.byteslice(0, text.bytesize - Grid.cut(text)).to_s
  end

  def bytes = @lock.synchronize { @output.bytesize }

  # The column and row of the cursor.
  def cursor = @lock.synchronize { [@grid.x, @grid.y] }

  def cursor_visible? = @lock.synchronize { @grid.cursor_visible }

  def alternate? = @lock.synchronize { @grid.alternate }

  def paste? = @lock.synchronize { @grid.paste }

  def keyboard_pushes = @lock.synchronize { @grid.keyboard_pushes }

  def placements = @lock.synchronize { @grid.placements }

  def osc = @lock.synchronize { @grid.osc.dup }

  # Waits until the block is true of this screen and returns the seconds it
  # took. Fails with +message+ and the screen otherwise.
  def wait_until(message, within: WITHIN)
    started = now
    deadline = started + Patience.patient(within)
    loop do
      seen = @lock.synchronize { @output.bytesize }
      return now - started if yield(self)

      @lock.synchronize do
        left = deadline - now
        fail_with(message) if left <= 0 || (@done && @output.bytesize == seen)
        @changed.wait(@lock, [left, 0.05].min) if @output.bytesize == seen
      end
    end
  end

  # Waits until the screen shows +wanted+, a String or a Regexp.
  def wait_for(wanted, message = "#{wanted.inspect} never appeared on screen", within: WITHIN)
    wait_until(message, within: within) { lines.any? { |line| wanted.is_a?(Regexp) ? line.match?(wanted) : line.include?(wanted) } }
  end

  def wait_gone(wanted, within: WITHIN)
    wait_until("#{wanted.inspect} stayed on screen", within: within) { !text.include?(wanted) }
  end

  # The row of the first line that holds +wanted+.
  def row_of(wanted) = lines.index { |line| line.include?(wanted) }

  # What is between the two rules of the input box, at the bottom of the screen.
  def input_lines
    all = lines
    # The upper one names the shell while a command of the user's is typed.
    rules = all.each_index.select { |row| all[row].start_with?("───", "── ◈ ") }
    return [] if rules.size < 2

    all[(rules[-2] + 1)...rules[-1]].map(&:rstrip)
  end

  # The process of the command the shell runs.
  def command_pid
    deadline = now + Patience.patient(WITHIN)
    loop do
      found = processes.find { |process| process[:parent] == @pid }
      return found[:pid] if found
      raise Minitest::Assertion, "the command never started" if now > deadline

      sleep 0.01
    end
  end

  # Every `stty -g` printed so far, to compare: GNU stty writes numbers with
  # colons between, BSD stty (macOS) "gfmt1:" and names with values.
  def settings
    output.scan(/^(?:[0-9a-f]+(?::[0-9a-f]+){10,}|gfmt1:[a-z0-9=:]+)\r?$/).map do |line|
      line.strip.sub(/(?<=:lflag=)\h+/) { |flags| (flags.hex & ~BSD_PENDIN).to_s(16) }
    end
  end

  # The terminal is as the command found it: the shell can be used at once.
  def restored?
    found = settings
    !alternate? && cursor_visible? && !paste? && keyboard_pushes.zero? && found.size >= 2 &&
      found.first == found.last
  end

  def state
    "alternate screen #{alternate?}, cursor visible #{cursor_visible?}, bracketed paste #{paste?}, " \
      "keyboard pushes #{keyboard_pushes}"
  end

  # Closes the terminal under the command, as closing its window does, and
  # returns how the command ended. Run it without a shell.
  def hang_up
    @thread.kill.join
    @writer.close
    @reader.close unless @reader.closed?
    deadline = now + Patience.patient(WITHIN)
    loop do
      _, status = Process.wait2(@pid, Process::WNOHANG)
      return status if status
      raise Minitest::Assertion, "the command did not end with its terminal" if now > deadline

      sleep 0.01
    end
  end

  # Ends every process this screen started.
  def close
    3.times do
      found = processes
      break if found.empty?

      found.each do |process|
        Process.kill(:KILL, process[:pid])
      rescue Errno::ESRCH
        # It ended by itself meanwhile.
      end
      sleep 0.01
    end
    @writer.close
    @thread.join(Patience.patient(2))
    @reader.close
    Process.wait(@pid)
  rescue Errno::ECHILD
    # The reader of the terminal has reaped it already.
  end

  private

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def fail_with(message)
    raise Minitest::Assertion, "#{message}\nscreen:\n#{@grid.lines.map(&:rstrip).join("\n")}"
  end

  # The live processes of the session of this terminal, and what they started,
  # also in sessions of its own, as tlruby starts commands.
  def processes(running = running_processes)
    mine, others = running.partition { |one| one[:session] == @pid }
    loop do
      pids = mine.map { |one| one[:pid] }
      started, others = others.partition { |one| pids.include?(one[:parent]) }
      break mine if started.empty?

      mine += started
    end
  end

  def running_processes
    return listed_by_ps unless File.directory?("/proc/self")

    Dir.glob(File.join("/proc", "[0-9]*", "stat")).filter_map { |path| process(path) }
  end

  # Where there is no /proc (macOS).
  def listed_by_ps
    IO.popen(%w[ps -A -o pid=,ppid=,state=], &:readlines).filter_map do |line|
      pid, parent, state = line.split
      next if state.start_with?("Z")

      { pid: Integer(pid), parent: Integer(parent), session: Process.getsid(Integer(pid)) }
    rescue Errno::ESRCH
      # It ended after ps listed it.
    end
  end

  def process(path)
    line = File.read(path)
    state, parent, _group, session = line[(line.rindex(")") + 2)..].split
    { pid: Integer(path[%r{\d+}]), parent: Integer(parent), session: Integer(session) } if state != "Z"
  rescue Errno::ENOENT, Errno::ESRCH
    nil
  end

  def read
    loop do
      chunk = @reader.readpartial(65_536)
      asked = []
      @lock.synchronize do
        @output << chunk
        @grid.feed(chunk) { |question| asked << question }
        # The shell says so when the command has ended: nothing more will come.
        @done = true if @output.end_with?("DONE\r\n")
        @changed.broadcast
      end
      asked.each { |question| answer(question) }
    end
  rescue EOFError, Errno::EIO, IOError
    @lock.synchronize do
      @done = true
      @changed.broadcast
    end
  end

  # Pieces of an answer arrive apart, as over a slow line.
  def answer(question)
    return type(question) if question.start_with?("\e[")

    Array(@answers[question]).each_with_index do |piece, number|
      sleep 0.001 unless number.zero?
      type(piece)
    end
  end
end
