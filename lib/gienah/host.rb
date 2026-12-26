# frozen_string_literal: true

module Gienah
  class Host
    Definition = Value.define(:method, :capability, :handler)
    DEFAULT_RESTART = {attempts: 3, window: 60, backoff: [1, 5, 30]}.freeze

    attr_reader :api_version

    def initialize(api_version:, dispatch: nil, sandbox: true, restart: {}, limits: {}, transport_factory: nil)
      raise ArgumentError, "api_version must be positive" unless api_version.is_a?(Integer) && api_version.positive?

      @api_version = api_version
      @dispatch = dispatch
      @sandbox = sandbox
      @restart = restart || {}
      @limits = limits || {}
      @transport_factory = transport_factory
      @manifests = {}
      @instances = {}
      @definitions = {}
      @contribution_handlers = []
      @error_handlers = []
      @stderr_handlers = []
      @lock = Mutex.new
      @restart_history = Hash.new { |hash, key| hash[key] = [] }
      @disabled = {}
      @shutting_down = false
    end

    def expose(method, capability: nil, &handler)
      raise ArgumentError, "method must be a nonempty String" unless method.is_a?(String) && !method.empty?
      raise ArgumentError, "handler required" unless handler
      raise ArgumentError, "capability must be a String" unless capability.nil? || capability.is_a?(String)

      @definitions[method] = Definition.new(method, capability, handler)
      self
    end

    def discover(directories)
      manifests = Array(directories).flat_map do |directory|
        path = File.expand_path(directory.to_s)
        candidates = if File.file?(path)
          [path]
        else
          Dir.glob("**/plugin.{json,jsonc}", base: path).map { |name| File.join(path, name) }
        end
        candidates.sort.map { |manifest| load_manifest(manifest) }
      end
      # Without a handler for the errors, one unusable plugin stops the discovery before any is added.
      raise manifests.grep(Error).first if @error_handlers.empty? && manifests.grep(Error).any?

      manifests.filter_map do |manifest|
        manifest.is_a?(Error) ? (report_error(manifest); nil) : add(manifest)
      end
    end

    def add(manifest)
      raise ArgumentError, "expected Gienah::Manifest" unless manifest.is_a?(Manifest)
      check_api_version(manifest)
      @lock.synchronize do
        @manifests[manifest.id] = manifest
        @disabled.delete(manifest.id)
        @restart_history.delete(manifest.id)
      end
      @contribution_handlers.each { |handler| handler.call(manifest.id, manifest.contributes) }
      manifest
    end

    def activate(id, reason:)
      instance = @lock.synchronize do
        manifest = @manifests.fetch(id.to_s) { raise ArgumentError, "unknown plugin: #{id}" }
        raise LifecycleError, "plugin #{id} is disabled" if @disabled.key?(manifest.id)
        return @instances[manifest.id] if @instances.key?(manifest.id)
        return nil unless activation_matches?(manifest.activation, reason.to_s)

        @instances[manifest.id] = Instance.new(self, manifest)
      end
      begin
        instance.start
      rescue StandardError
        @lock.synchronize { @instances.delete(instance.id) if @instances[instance.id].equal?(instance) }
        raise
      end
      instance
    end

    def deactivate(id)
      instance = @lock.synchronize { @instances.delete(id.to_s) }
      instance&.shutdown
    end

    def instances
      @lock.synchronize { @instances.values.dup }
    end

    def disabled?(id)
      @lock.synchronize { @disabled.key?(id.to_s) }
    end

    def on_contribution(&block)
      raise ArgumentError, "callback required" unless block

      @contribution_handlers << block
      self
    end

    def on_error(&block)
      raise ArgumentError, "callback required" unless block

      @error_handlers << block
      self
    end

    # Receive what plugins write to standard error, including output they print while serving a request.
    def on_stderr(&block)
      raise ArgumentError, "callback required" unless block

      @stderr_handlers << block
      self
    end

    def shutdown
      @shutting_down = true
      instances.each(&:shutdown)
      @lock.synchronize { @instances.clear }
      nil
    end

    def dispatch_request(instance, message)
      method = message["method"]
      definition = @definitions[method]
      unless definition
        return Protocol.response(message["id"], error: {"code" => -32601, "message" => "method not found: #{method}"})
      end
      if definition.capability && !instance.granted?(definition.capability)
        return Protocol.response(message["id"], error: {"code" => -32001, "message" => "capability denied: #{definition.capability}"})
      end

      params = message.fetch("params", {})
      result = if definition.handler.arity == 1
        definition.handler.call(params)
      else
        definition.handler.call(instance, params)
      end
      Protocol.response(message["id"], result: result)
    rescue CapabilityDenied => error
      Protocol.response(message["id"], error: {"code" => -32001, "message" => error.message})
    rescue StandardError => error
      report_error(error, instance)
      Protocol.response(message["id"], error: {"code" => -32000, "message" => "#{error.class}: #{error.message}"})
    end

    def dispatch_notification(instance, message)
      @dispatch&.call(instance, message["method"], message.fetch("params", {}))
    rescue StandardError => error
      report_error(error, instance)
    end

    def report_error(error, instance = nil)
      @error_handlers.each { |handler| handler.call(error, instance) }
    rescue StandardError
      nil
    end

    def instance_failed(instance, error)
      report_error(error, instance)
      schedule_restart(instance)
    end

    def transport_for(instance, &receive)
      if @transport_factory
        @transport_factory.call(instance.manifest, &receive)
      else
        Sandbox.ensure_safe!(instance.manifest.capabilities) if @sandbox
        entry = File.expand_path(instance.manifest.entry, instance.manifest.root)
        raise Error, "plugin entry does not exist: #{entry}" unless File.file?(entry)
        command = [RbConfig.ruby, "-I", File.expand_path("..", __dir__), entry]
        policy = @sandbox && Sandbox.available? ? Sandbox.policy_for(instance.manifest.capabilities, root: instance.manifest.root) : nil
        # Without an OS sandbox the plugin would inherit every variable.
        hidden = @sandbox && !policy ? ENV.keys - Sandbox.environment_names(instance.manifest.capabilities) : []
        on_stderr = ->(text) { @stderr_handlers.each { |handler| handler.call(text, instance) } }
        Transport.open(command, cwd: instance.manifest.root, env: hidden.to_h { |name| [name, nil] }, policy: policy,
          max_size: [instance.max_message_size, Protocol::MAX_MESSAGE].min,
          memory_mb: memory_limit(instance.manifest), on_stderr: on_stderr, &receive)
      end
    end

    def request_timeout(manifest)
      value = manifest.limits.fetch("request_timeout_ms", @limits.fetch(:request_timeout_ms, 2_000))
      value.to_f / 1_000
    end

    # The host's limit applies to every plugin. A manifest can only lower it.
    def memory_limit(manifest)
      [manifest.limits["memory_mb"], @limits[:memory_mb]].compact.min
    end

    private

    def load_manifest(path)
      Manifest.load(path).tap { |manifest| check_api_version(manifest) }
    rescue Error => error
      error.class.new("#{path}: #{error.message}")
    end

    def check_api_version(manifest)
      return if manifest.api_version == @api_version

      raise LifecycleError, "unsupported plugin api version #{manifest.api_version}"
    end

    def schedule_restart(instance)
      config = DEFAULT_RESTART.merge(@restart.transform_keys(&:to_sym))
      attempts = config.fetch(:attempts).to_i
      return if @shutting_down
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      disabled = false
      history = @lock.synchronize do
        return unless @instances[instance.id].equal?(instance)

        @restart_history[instance.id].reject! { |started| now - started >= config.fetch(:window).to_f }
        next @restart_history[instance.id] << now if @restart_history[instance.id].length < attempts

        # A failed instance cannot serve calls. Forgetting it lets a later activation start a new one.
        @instances.delete(instance.id)
        disabled = @disabled[instance.id] = true if attempts.positive?
        nil
      end
      unless history
        return unless disabled

        report_error(LifecycleError.new("plugin #{instance.id} disabled after repeated failures"), instance)
        return
      end

      index = history.length - 1
      backoff = Array(config.fetch(:backoff))
      delay = backoff[index] || backoff.last || 0
      Thread.new do
        sleep(delay.to_f) if delay.to_f.positive?
        next unless instance.state == :failed && current?(instance)

        begin
          instance.restart
        rescue StandardError
          schedule_restart(instance) # Instance#start reported the error
        else
          instance.shutdown unless current?(instance)
        end
      rescue StandardError => restart_error
        report_error(restart_error, instance)
      end
    end

    def current?(instance)
      @lock.synchronize { !@shutting_down && @instances[instance.id].equal?(instance) }
    end

    def activation_matches?(patterns, reason)
      patterns.empty? || patterns.any? do |pattern|
        pattern == reason || (pattern.end_with?("*") && reason.start_with?(pattern.delete_suffix("*")))
      end
    end
  end

  class Instance
    STATES = %i[inactive starting ready stopping failed].freeze

    attr_reader :id, :manifest, :state

    def initialize(host, manifest)
      @host = host
      @manifest = manifest
      @id = manifest.id
      @state = :inactive
      @lock = Mutex.new
      @pending = {}
      @deadlines = {}
      @deadline_added = ConditionVariable.new
      @next_id = 0
    end

    def start
      transition(:starting, from: :inactive)
      @transport = @host.transport_for(self) { |message, error| receive(message, error) }
      startup_timeout = @manifest.limits.fetch("startup_timeout_ms", 5_000).to_f / 1_000
      response = request("initialize", {
        "api_version" => @host.api_version,
        "capabilities" => @manifest.capabilities,
        "host" => {"name" => "gienah", "version" => Gienah::VERSION},
        "max_message_bytes" => max_message_size
      }, timeout: startup_timeout).await(timeout: startup_timeout)
      raise LifecycleError, "plugin initialization failed" unless response.is_a?(Hash)

      transition(:ready, from: :starting)
      notify("initialized", {"api_version" => @host.api_version})
      self
    rescue StandardError => error
      @lock.synchronize { @state = :failed unless @state == :inactive }
      @host.report_error(error, self)
      close_transport
      raise
    end

    def call(method, params = {}, timeout: nil)
      ensure_ready!
      request(method, params, timeout: timeout, limit: @manifest.limits["max_concurrent_requests"])
    end

    def notify(method, params = {})
      ensure_ready!
      transport = @transport or raise Error, "transport is closed"
      transport.write(Protocol.notification(method, params), max_size: max_message_size)
      nil
    end

    def granted?(capability)
      requested = capability.to_s
      return true if @manifest.capabilities.include?(requested)

      # Reserved host-pattern capabilities are intentionally matched here so
      # applications can expose one generic method and still keep the gate
      # fail-closed for every other host.
      if requested.start_with?("net:")
        host = requested.delete_prefix("net:")
        return @manifest.capabilities.any? do |entry|
          next false unless entry.start_with?("net:")

          pattern = entry.delete_prefix("net:")
          File.fnmatch?(pattern, host, File::FNM_DOTMATCH)
        end
      end
      false
    end

    def kill
      @lock.synchronize { @state = :inactive }
      fail_pending(Error.new("plugin terminated"))
      close_transport
      nil
    end

    def restart
      @lock.synchronize { @state = :inactive if @state == :failed }
      start
    end

    def max_message_size
      @manifest.limits.fetch("max_message_bytes", Protocol::MAX_MESSAGE)
    end

    def shutdown
      current = @lock.synchronize { @state }
      return if current == :inactive

      if current == :ready
        @lock.synchronize { @state = :stopping }
        begin
          request("shutdown", {}).await(timeout: 0.5)
        rescue StandardError
          nil
        end
      end
      kill
    end

    private

    def request(method, params, timeout: nil, limit: nil)
      id = @lock.synchronize do
        @next_id += 1
        @next_id
      end
      future = Future.new(id, on_cancel: ->(request_id) {
        @transport&.write(Protocol.notification("$/cancel", {"id" => request_id}), max_size: max_message_size)
      })
      future.then { @lock.synchronize { @pending.delete(id); @deadlines.delete(id) } }
      deadline = timeout || @host.request_timeout(@manifest)
      unless deadline.is_a?(Numeric) && deadline.finite? && deadline.positive?
        raise ArgumentError, "timeout must be finite and positive"
      end
      @lock.synchronize do
        raise Error, "plugin #{@id} already has #{limit} requests in flight" if limit && @pending.length >= limit

        @pending[id] = future
        @deadlines[id] = Process.clock_gettime(Process::CLOCK_MONOTONIC) + deadline
        @watcher ||= Thread.new { watch_deadlines }
        @deadline_added.signal if @wake_at.nil? || @deadlines[id] < @wake_at
      end
      begin
        transport = @transport or raise Error, "transport is closed"
        transport.write(Protocol.request(id, method, params), max_size: max_message_size)
      rescue StandardError => error
        future.fulfill(error: error)
      end
      future
    end

    # One thread serves every request, because a thread per request dominates the cost of a short call.
    def watch_deadlines
      @lock.synchronize do
        until @pending.empty? && %i[inactive failed].include?(@state)
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          @deadlines.select { |_id, at| at <= now }.each_key do |id|
            @deadlines.delete(id)
            future = @pending[id]
            Thread.new { expire(future) } # callbacks may block or start other requests
          end
          @wake_at = @deadlines.each_value.min
          @deadline_added.wait(@lock, @wake_at && [@wake_at - now, 0.001].max)
        end
        @watcher = @wake_at = nil
      end
    end

    def expire(future)
      future.fulfill(error: Timeout.new("request #{future.id} timed out"))
      @transport&.write(Protocol.notification("$/cancel", {"id" => future.id}), max_size: max_message_size)
    rescue StandardError => error
      @host.report_error(error, self)
    end

    def receive(message, error)
      if error
        previous = @lock.synchronize do
          @state.tap { @state = :failed unless %i[inactive stopping].include?(@state) }
        end
        fail_pending(error)
        # #start handles a failure before the plugin is ready, and an expected exit is no failure.
        if previous == :ready
          close_transport
          @host.instance_failed(self, error)
        end
        return
      end
      return unless message
      if message.key?("method")
        response = if message.key?("id")
          @host.dispatch_request(self, message)
        else
          @host.dispatch_notification(self, message)
          nil
        end
        respond(response) if response
      else
        future = @lock.synchronize { @pending[message["id"]] }
        return unless future
        message.key?("error") ? future.fulfill(error: Error.new(message["error"]["message"].to_s)) : future.fulfill(message["result"])
      end
    rescue StandardError => dispatch_error
      @host.report_error(dispatch_error, self)
    end

    def respond(response)
      @transport&.write(response, max_size: max_message_size)
    rescue ProtocolError => error
      # The plugin is waiting for this id, so an unsendable result still needs an answer.
      @host.report_error(error, self)
      @transport&.write(Protocol.response(response["id"], error: {"code" => -32_603, "message" => error.message}),
        max_size: max_message_size)
    end

    def ensure_ready!
      raise LifecycleError, "plugin #{@id} is #{@state}" unless @lock.synchronize { @state == :ready }
    end

    def transition(target, from:)
      @lock.synchronize do
        raise LifecycleError, "cannot transition #{@state} to #{target}" unless @state == from
        @state = target
      end
    end

    def fail_pending(error)
      futures = @lock.synchronize { @pending.values }
      futures.each { |future| future.fulfill(error: error) }
      @lock.synchronize { @deadline_added.signal }
    end

    def close_transport
      transport, @transport = @transport, nil
      transport&.close
    end
  end
end
