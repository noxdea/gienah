# frozen_string_literal: true

module Gienah
  class Transport
    MAX_QUEUED_BYTES = 4 * Protocol::MAX_MESSAGE
    STDERR_TAIL_BYTES = 4_096
    MEMORY_CHECK_INTERVAL = 0.5
    private_constant :MAX_QUEUED_BYTES, :STDERR_TAIL_BYTES, :MEMORY_CHECK_INTERVAL

    attr_reader :pid

    def self.windows?
      /mswin|mingw/.match?(RbConfig::CONFIG.fetch("host_os"))
    end

    def self.open(command, cwd: nil, env: {}, policy: nil, max_size: Protocol::MAX_MESSAGE, memory_mb: nil, on_stderr: nil, &receive)
      raise ArgumentError, "receiver required" unless receive
      raise ArgumentError, "command must be a nonempty Array" unless command.is_a?(Array) && !command.empty?

      input_read, input_write = IO.pipe
      output_read, output_write = IO.pipe
      error_read, error_write = IO.pipe
      [input_read, input_write, output_read, output_write, error_read, error_write].each(&:binmode)
      options = {in: input_read, out: output_write, err: error_write, close_others: true}
      options[:chdir] = cwd if cwd
      options[:new_pgroup] = true if windows?
      pid = if policy
        require "saiph"
        Saiph.spawn(command, policy: policy, **options, env: env)
      else
        Process.spawn(env, *command, **options)
      end
      [input_read, output_write, error_write].each(&:close)
      new(input_write, output_read, error_read, pid, receive, max_size: max_size, memory_mb: memory_mb, on_stderr: on_stderr)
    rescue Exception
      [input_read, input_write, output_read, output_write, error_read, error_write].compact.each do |io|
        io.close unless io.closed?
      end
      Process.kill("KILL", pid) if pid
      Process.wait(pid) if pid
      raise
    end

    def initialize(input, output, error, pid, receive, max_size: Protocol::MAX_MESSAGE, memory_mb: nil, on_stderr: nil)
      @input = input
      @output = output
      @error = error
      @pid = pid
      @receive = receive
      @max_size = max_size
      @on_stderr = on_stderr
      @lock = Mutex.new
      @reap_lock = Mutex.new
      @queue = Thread::Queue.new
      @queued_bytes = 0
      @stderr_tail = +"".b
      @closed = false
      @stderr_reader = start_thread { drain_stderr }
      @writer = start_thread { write_loop }
      @reader = start_thread { read_loop }
      start_thread { watch_memory(memory_mb) } if memory_mb && pid && !windows?
    end

    # Queue a message without waiting for the plugin, which may be busy or stuck and leave its input unread.
    def write(message, max_size: Protocol::MAX_MESSAGE)
      frame = Protocol.frame(message, max_size: max_size)
      @lock.synchronize do
        raise Error, "transport is closed" if closed?
        if @queued_bytes.positive? && @queued_bytes + frame.bytesize > MAX_QUEUED_BYTES
          raise Error, "plugin is not reading its input"
        end

        frame = write_now(frame) if @queued_bytes.zero?
        @queued_bytes += frame.bytesize
        @queue << frame unless frame.empty?
      end
      nil
    end

    def alive?
      !closed? && (@pid.nil? || process_alive?)
    end

    def close(grace: 0.5)
      @lock.synchronize do
        @closed = true
        @queue.close
      end
      stop_thread(@writer, grace)
      @input.close unless @input.closed?
      stop_thread(@reader, grace)
      @stderr_reader.join(grace) unless @stderr_reader == Thread.current
      [@output, @error].each { |io| io.close unless io.closed? }
      return true if @pid.nil? || reap(0)

      terminate("TERM")
      unless reap(grace)
        terminate("KILL")
        reap(nil)
      end
      true
    rescue IOError
      true
    end

    private

    def start_thread(&block)
      Thread.new(&block).tap { |thread| thread.report_on_exception = false }
    end

    # A descendant can keep the pipe open after the plugin is gone, so the last wait is bounded too.
    def stop_thread(thread, grace)
      return if thread == Thread.current || thread.join(grace)

      %w[TERM KILL].each do |signal|
        terminate(signal)
        break if thread.join(grace)
      end
    end

    # Write what the pipe accepts and return the rest. Windows pipes have no nonblocking writes.
    def write_now(frame)
      return frame if windows?

      written = @input.write_nonblock(frame, exception: false)
      written == :wait_writable ? frame : frame.byteslice(written..)
    rescue IOError, SystemCallError
      frame # the writer thread meets the same error and reports it
    end

    def write_loop
      while (frame = @queue.pop)
        @input.write(frame)
        @input.flush
        @lock.synchronize { @queued_bytes -= frame.bytesize }
      end
    rescue IOError, SystemCallError => error
      # The reader knows why a plugin exited, so let it report first.
      @reader.join(0.5)
      fail_once(Error.new("transport write failed: #{error.message}"))
    end

    def read_loop
      while (message = Protocol.read(@output, max_size: @max_size))
        @receive.call(message, nil)
      end
      fail_once(exit_error)
    rescue StandardError => error
      fail_once(error)
    end

    def fail_once(error)
      first = @lock.synchronize { !@closed && (@closed = true) }
      return unless first

      yield if block_given?
      @receive.call(nil, error)
    end

    # The operating system's own limits count reserved address space, or are ignored on macOS, so measure what is in use.
    def watch_memory(limit)
      until closed?
        used = resident_kilobytes / 1_024.0
        if used > limit
          error = Error.new("plugin used #{used.round} MB of memory, more than its limit of #{limit} MB")
          return fail_once(error) { terminate("KILL") }
        end
        sleep(MEMORY_CHECK_INTERVAL)
      end
    end

    def resident_kilobytes
      status = "/proc/#{@pid}/status"
      return File.read(status)[/^VmRSS:\s+(\d+)/, 1].to_i if File.exist?(status)

      IO.popen(["ps", "-o", "rss=", "-p", @pid.to_s], err: File::NULL, &:read).to_i
    rescue SystemCallError
      0 # the plugin just exited, or the measurement is unavailable
    end

    def exit_error
      status = reap(0.5) unless @pid.nil?
      reason = if status.nil? || status == :unknown
        "plugin closed its output"
      elsif status.signaled?
        "plugin was killed by signal #{status.termsig}"
      else
        "plugin exited with status #{status.exitstatus}"
      end
      @stderr_reader.join(0.2)
      tail = @lock.synchronize { @stderr_tail.dup }.force_encoding(Encoding::UTF_8).scrub
      # Indented lines are the rest of a backtrace. Hosts show the message, so keep it to one plain line.
      detail = tail.lines.grep(/\A\S/).last.to_s.gsub(/[[:cntrl:]]/, "")[0, 500]
      Error.new(["transport closed", reason, detail].reject(&:empty?).join(": "))
    end

    def drain_stderr
      loop do
        chunk = @error.readpartial(8_192)
        @lock.synchronize { @stderr_tail = (@stderr_tail + chunk).byteslice(-STDERR_TAIL_BYTES..) || @stderr_tail + chunk }
        begin
          @on_stderr&.call(chunk.force_encoding(Encoding::UTF_8).scrub)
        rescue StandardError
          nil
        end
      end
    rescue IOError
      nil
    end

    def closed?
      @closed
    end

    def process_alive?
      reap(0).nil?
    end

    # Collect the exit status within the time limit. Without a limit, wait until the process exits.
    def reap(limit)
      deadline = limit && Process.clock_gettime(Process::CLOCK_MONOTONIC) + limit
      loop do
        status = @reap_lock.synchronize do
          @status ||= begin
            Process.waitpid2(@pid, Process::WNOHANG)&.last
          rescue Errno::ECHILD
            :unknown # another part of the host already collected it
          end
        end
        return status if status
        return if deadline && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep(0.005)
      end
    end

    def terminate(signal)
      @reap_lock.synchronize { Process.kill(windows? ? "KILL" : signal, @pid) unless @pid.nil? || @status }
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end

    def windows?
      self.class.windows?
    end
  end
end
