# frozen_string_literal: true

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
  WITHIN = 8.0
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

  # The interpreter of the output.
  class Grid
    attr_reader :cols, :rows, :x, :y, :cursor_visible, :alternate, :paste, :keyboard_pushes, :osc, :clears

    def initialize(cols, rows)
      @cols = cols
      @rows = rows
      @x = @y = 0
      @cells = blank
      @saved = nil
      @alternate = false
      @cursor_visible = true
      @paste = false
      @keyboard_pushes = 0
      @osc = []
      @clears = 0
      @pending = +"".b
    end

    def resize(cols, rows)
      @cells = Array.new(rows) { |row| Array.new(cols) { |col| @cells.dig(row, col) || " " } }
      @cols = cols
      @rows = rows
      @x = [@x, cols - 1].min
      @y = [@y, rows - 1].min
    end

    def line(row) = @cells.fetch(row).join

    def lines = (0...@rows).map { |row| line(row) }

    # Yields what the terminal is asked, such as "c" or "?u".
    def feed(bytes, &asked)
      @pending << bytes
      text = @pending.dup.force_encoding(Encoding::UTF_8)
      # A character cut by the read waits for the rest.
      cut = 0
      cut += 1 while cut < 4 && !text.byteslice(0, text.bytesize - cut).valid_encoding?
      cut = 0 unless text.byteslice(0, text.bytesize - cut).valid_encoding?
      scanner = StringScanner.new(text.byteslice(0, text.bytesize - cut).scrub)
      nil while !scanner.eos? && step(scanner, &asked)
      @pending = (scanner.rest + text.byteslice(text.bytesize - cut, cut).to_s).b
    end

    private

    def blank = Array.new(@rows) { Array.new(@cols, " ") }

    # Takes one token, or answers false for one that is not complete yet.
    def step(scanner, &asked)
      if scanner.scan(/\e\[([<>=?]?)([0-9;:]*)([ -\/]*)([@-~])/)
        control(scanner[1], scanner[2], scanner[4], &asked)
      elsif scanner.scan(/\e\](.*?)(?:\a|\e\\)/m)
        @osc << scanner[1]
      elsif scanner.scan(/\eP.*?\e\\/m) || scanner.scan(/\e[ -\/]*[0-OQ-Z\\^-~]/)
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

      @cells.shift
      @cells << Array.new(@cols, " ")
    end

    def put(cluster)
      width = cluster.ascii_only? ? 1 : Ratatui::Span.raw(cluster).width
      return @cells[@y][[@x - 1, 0].max] += cluster if width.zero?

      if @x + width > @cols
        @x = 0
        down
      end
      blank_halves(@cells[@y], width)
      @cells[@y][@x] = cluster
      (1...width).each { |offset| @cells[@y][@x + offset] = "" }
      @x += width
    end

    # As a terminal does, writing over one half of a wide character blanks the
    # other.
    def blank_halves(row, width)
      row[@x - 1] = " " if @x.positive? && row[@x] == ""
      row[@x + width] = " " if @x + width < @cols && row[@x + width] == ""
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
      in ["", "K"] then erase_line(numbers[0].to_i)
      in ["?", "h" | "l"] then numbers.each { |mode| private_mode(mode, final == "h") }
      in [">", "u"] then @keyboard_pushes += 1
      in ["<", "u"] then @keyboard_pushes -= first
      in ["?", "u"] then asked.call("?u")
      in ["", "c"] then asked.call("c")
      else true
      end
    end

    def place(row, col)
      @y = row.clamp(0, @rows - 1)
      @x = col.clamp(0, @cols - 1)
    end

    def erase_screen(part)
      @clears += 1 if part == 2
      return @cells = blank if part >= 2

      rows = part.zero? ? (@y + 1...@rows) : (0...@y)
      rows.each { |row| @cells[row] = Array.new(@cols, " ") }
      erase_line(part)
    end

    def erase_line(part)
      cols = { 0 => (@x...@cols), 1 => (0..@x) }.fetch(part) { (0...@cols) }
      cols.each { |col| @cells[@y][col] = " " }
    end

    def private_mode(mode, on)
      case mode
      when 25 then @cursor_visible = on
      when 2004 then @paste = on
      when 1047, 1049
        return if on == @alternate

        @saved, @cells = on ? [@cells, blank] : [nil, @saved || blank]
        @alternate = on
      end
    end
  end

  attr_reader :pid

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
    @answers = ANSWERS.fetch(terminal)
    @output = +"".b
    @lock = Thread::Mutex.new
    @changed = Thread::ConditionVariable.new
    @writing = Thread::Mutex.new
    @done = false
    command = shell ? ["bash", "--norc", "--noprofile", "-c", shell, "bash", *argv] : argv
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

  def lines = @lock.synchronize { @grid.lines }

  def text = lines.join("\n")

  def output = @lock.synchronize { @output.dup.force_encoding(Encoding::UTF_8) }

  def bytes = @lock.synchronize { @output.bytesize }

  # The column and row of the cursor.
  def cursor = @lock.synchronize { [@grid.x, @grid.y] }

  def cursor_visible? = @lock.synchronize { @grid.cursor_visible }

  def alternate? = @lock.synchronize { @grid.alternate }

  def paste? = @lock.synchronize { @grid.paste }

  def keyboard_pushes = @lock.synchronize { @grid.keyboard_pushes }

  def osc = @lock.synchronize { @grid.osc.dup }

  # Waits until the block is true of this screen and returns the seconds it
  # took. Fails with +message+ and the screen otherwise.
  def wait_until(message, within: WITHIN)
    started = now
    deadline = started + within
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
    rules = all.each_index.select { |row| all[row].start_with?("───") }
    return [] if rules.size < 2

    all[(rules[-2] + 1)...rules[-1]].map(&:rstrip)
  end

  # The process of the command the shell runs.
  def command_pid
    deadline = now + WITHIN
    loop do
      found = processes.find { |process| process[:parent] == @pid }
      return found[:pid] if found
      raise Minitest::Assertion, "the command never started" if now > deadline

      sleep 0.01
    end
  end

  # The terminal is as the command found it: the shell can be used at once.
  def restored?
    settings = output.scan(/^[0-9a-f]+(?::[0-9a-f]+){10,}\r?$/).map(&:strip)
    !alternate? && cursor_visible? && !paste? && keyboard_pushes.zero? && settings.size >= 2 &&
      settings.first == settings.last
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
    deadline = now + WITHIN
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
    @thread.join(2)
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
  # also in sessions of its own, as tlruby starts commands (Linux).
  def processes
    running = Dir.glob(File.join("/proc", "[0-9]*", "stat")).filter_map { |path| process(path) }
    mine, others = running.partition { |one| one[:session] == @pid }
    loop do
      pids = mine.map { |one| one[:pid] }
      started, others = others.partition { |one| pids.include?(one[:parent]) }
      break mine if started.empty?

      mine += started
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
      asked.each { |question| type(@answers[question]) if @answers.key?(question) }
    end
  rescue EOFError, Errno::EIO, IOError
    @lock.synchronize do
      @done = true
      @changed.broadcast
    end
  end
end
