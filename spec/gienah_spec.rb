# frozen_string_literal: true

require "stringio"
require "tmpdir"

RSpec.describe Gienah do
  def manifest(overrides = {})
    Gienah::Manifest.from_hash({
      "id" => "example", "name" => "Example", "version" => "1.0.0", "api_version" => 1,
      "entry" => "lib/example.rb", "activation" => ["onStartup"], "capabilities" => ["buffer.read"],
      "contributes" => {"commands" => []}, "limits" => {}
    }.merge(overrides))
  end

  describe Gienah::Protocol do
    it "frames and reads adjacent messages" do
      first = described_class.frame(described_class.request(1, "one"))
      second = described_class.frame(described_class.notification("two"))
      io = StringIO.new(first + second)
      expect(described_class.read(io)).to eq(JSON.parse(first.split("\r\n\r\n", 2).last))
      expect(described_class.read(io)).to eq(JSON.parse(second.split("\r\n\r\n", 2).last))
    end

    it "rejects truncated and oversized bodies" do
      expect { described_class.read(StringIO.new("Content-Length: 5\r\n\r\n{}")) }.to raise_error(Gienah::ProtocolError)
      message = {"jsonrpc" => "2.0", "id" => 1, "result" => "x" * 10}
      expect { described_class.frame(message, max_size: 4) }.to raise_error(Gienah::ProtocolError)
    end
  end

  describe Gienah::Manifest do
    it "loads JSONC and rejects unknown capabilities" do
      Dir.mktmpdir do |directory|
        path = File.join(directory, "plugin.jsonc")
        File.write(path, <<~JSONC)
          {
            // static metadata
            "id": "example", "name": "Example", "version": "1.0.0", "api_version": 1,
            "entry": "main.rb", "capabilities": ["fs.read:${workspaceFolder}/**",],
          }
        JSONC
        expect(described_class.load(path).root).to eq(directory)
        expect { described_class.from_hash({"id" => "x", "name" => "x", "version" => "1", "api_version" => 1, "entry" => "x", "capabilities" => ["made.up"]}) }
          .to raise_error(Gienah::ProtocolError, /unknown capability/)
      end
    end

    it "keeps commas in strings and accepts a byte order mark" do
      Dir.mktmpdir do |directory|
        folder = File.join(directory, "[work]")
        Dir.mkdir(folder)
        File.binwrite(File.join(folder, "plugin.json"), "\uFEFF" + <<~JSON)
          {"id": "example", "name": "a, ] \u65e5\u672c", "version": "1", "api_version": 1, "entry": "main.rb", "activation": ["x" , ],}
        JSON
        found = Gienah::Host.new(api_version: 1).discover(folder)
        expect(found.map(&:name)).to eq(["a, ] \u65e5\u672c"])
      end
    end

    it "rejects an entry that leaves the plugin directory with backslashes" do
      expect { manifest("entry" => "..\\other.rb") }.to raise_error(Gienah::ProtocolError, /entry/)
    end
  end

  describe Gienah::Host do
    it "activates a fake plugin only for a matching reason" do
      fake = Gienah::Testing::FakePlugin.new.export("echo") { |params| params["value"] }
      host = described_class.new(api_version: 1, sandbox: false,
        transport_factory: ->(manifest, &receive) { fake.transport(manifest, &receive) })
      host.add(manifest)
      expect(host.activate("example", reason: "onCommand:other")).to be_nil
      instance = host.activate("example", reason: "onStartup")
      expect(instance.state).to eq(:ready)
      expect(instance.call("echo", {"value" => 42}).await).to eq(42)
      host.shutdown
    end

    it "discovers the usable plugins next to broken ones" do
      Dir.mktmpdir do |directory|
        write = ->(name, text) { FileUtils.mkdir_p(File.join(directory, name)); File.write(File.join(directory, name, "plugin.json"), text) }
        valid = {"id" => "good", "name" => "Good", "version" => "1", "api_version" => 1, "entry" => "main.rb"}
        write.call("a", "{broken")
        write.call("b", JSON.generate(valid.merge("id" => "old", "api_version" => 9)))
        write.call("c", JSON.generate(valid))
        host = described_class.new(api_version: 1)
        expect { host.discover(directory) }.to raise_error(Gienah::ProtocolError, %r{a/plugin.json: invalid manifest})
        errors = []
        host.on_error { |error, instance| errors << [error.message, instance] }
        expect(host.discover(directory).map(&:id)).to eq(["good"])
        expect(errors).to match([[%r{a/plugin.json: invalid}, nil], [%r{b/plugin.json: unsupported plugin api version 9}, nil]])
      end
    end

    it "denies an exposed method without its capability" do
      fake = Gienah::Testing::FakePlugin.new
      host = described_class.new(api_version: 1, sandbox: false,
        transport_factory: ->(manifest, &receive) { fake.transport(manifest, &receive) })
      host.expose("buffer/text", capability: "buffer.read") { "ok" }
      host.add(manifest("capabilities" => []))
      instance = host.activate("example", reason: "onStartup")
      response = host.dispatch_request(instance, Gienah::Protocol.request(1, "buffer/text"))
      expect(response.fetch("error").fetch("code")).to eq(-32001)
      host.shutdown
    end

    it "round trips with the real plugin SDK" do
      Dir.mktmpdir do |directory|
        File.write(File.join(directory, "main.rb"), <<~RUBY)
          require "gienah"
          Gienah::Plugin.export("echo") { |params| params["value"] }
          Gienah::Plugin.run
        RUBY
        plugin = manifest("entry" => "main.rb")
        plugin = Gienah::Manifest.from_hash(plugin.to_h, root: directory)
        host = described_class.new(api_version: 1, sandbox: false)
        host.add(plugin)
        instance = host.activate("example", reason: "onStartup")
        expect(instance.call("echo", {"value" => "ok"}).await).to eq("ok")
        host.shutdown
      end
    end
  end

  describe "a plugin process" do
    around do |example|
      Dir.mktmpdir { |directory| @directory = directory; example.run }
    end

    after { @host&.shutdown }

    attr_reader :errors

    def start(code, limits: {}, host_limits: {}, capabilities: [], **options, &configure)
      File.write(File.join(@directory, "main.rb"), "require \"gienah\"\n#{code}\nGienah::Plugin.run\n")
      plugin = Gienah::Manifest.from_hash(manifest("entry" => "main.rb", "limits" => limits, "capabilities" => capabilities).to_h, root: @directory)
      @errors = Queue.new
      @host = Gienah::Host.new(api_version: 1, limits: host_limits, **{sandbox: false}.merge(options))
      @host.on_error { |error, _instance| errors << error.message }
      configure&.call(@host)
      @host.add(plugin)
      @host.activate("example", reason: "onStartup")
    end

    def eventually(limit = 20)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + limit
      until (value = yield)
        raise "condition was not met within #{limit} seconds" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

        sleep(0.01)
      end
      value
    end

    it "runs with the operating system sandbox where there is one" do
      instance = start('Gienah::Plugin.export("ok") { 1 }', limits: {"startup_timeout_ms" => 20_000}, sandbox: true)
      expect(instance.call("ok", timeout: 10).await).to eq(1)
    end

    describe "file capabilities" do
      def paths(*capabilities)
        policy = Gienah::Sandbox.policy_for(capabilities, root: @directory)
        [policy.read_paths, policy.write_paths].map do |list|
          list.filter_map { |path| path.delete_prefix(@directory) if path.start_with?(@directory) }
        end
      end

      it "grants only the directory above the first wildcard, and creates it to write" do
        expect(paths("fs.write:out/**").last).to eq(["/out"])
        expect(paths("fs.write:${workspaceFolder}/logs/a*.txt").last).to eq(["/logs"])
        expect(paths("fs.write:deep/*/x").last).to eq(["/deep"])
        expect(Dir.children(@directory)).to contain_exactly("out", "logs", "deep")
      end

      it "refuses a link that leads out of the plugin directory" do
        skip "links need privileges on Windows" if Gem.win_platform?
        Dir.mktmpdir do |outside|
          File.symlink(outside, File.join(@directory, "out"))
          %w[fs.write:out/** fs.write:out/new/** fs.read:out].each do |capability|
            expect { paths(capability) }.to raise_error(Gienah::Error, /leads out of the plugin directory/)
          end
          expect(Dir.children(outside)).to be_empty
        end
      end

      it "ignores a missing path to read and explains a missing file to write" do
        expect(paths("fs.read:gone.txt", "fs.read:gone/**").first).to eq([""])
        expect { paths("fs.write:gone.txt") }.to raise_error(Gienah::Error, /does not exist/)
      end
    end

    [true, false].each do |available|
      it "hides undeclared environment variables #{available ? "with" : "without"} an operating system sandbox" do
        ENV["GIENAH_SECRET"], ENV["GIENAH_DECLARED"] = "secret", "declared"
        allow(Gienah::Sandbox).to receive(:available?).and_return(false) unless available
        code = 'Gienah::Plugin.export("env") { ENV.values_at("GIENAH_SECRET", "GIENAH_DECLARED", "RUBYOPT") + [ENV.key?("PATH")] }'
        instance = start(code, capabilities: ["env:GIENAH_DECLARED"], limits: {"startup_timeout_ms" => 20_000}, sandbox: true)
        expect(instance.call("env", timeout: 10).await).to eq([nil, "declared", nil, true])
      ensure
        %w[GIENAH_SECRET GIENAH_DECLARED].each { |name| ENV.delete(name) }
      end
    end

    it "times out and shuts down while a stuck plugin leaves large requests unread" do
      instance = start('Gienah::Plugin.export("hang") { sleep }')
      instance.call("hang", timeout: 30)
      finished = Thread.new do
        begin
          instance.call("echo", {"text" => "x" * 1_000_000}, timeout: 0.2).await
        rescue Gienah::Timeout => error
          @host.shutdown
          error
        end
      end
      expect(finished.join(20)&.value).to be_a(Gienah::Timeout)
    end

    it "refuses more input than a plugin that does not read may queue" do
      instance = start('Gienah::Plugin.export("hang") { sleep }')
      instance.call("hang", timeout: 30)
      calls = Array.new(6) { instance.call("echo", {"text" => "x" * 4_000_000}, timeout: 30) }
      expect { calls.last.await(timeout: 5) }.to raise_error(Gienah::Error, /not reading its input/)
    end

    it "collects the process and its pipes after each crash" do
      instance = start('Gienah::Plugin.export("die") { exit!(1) }', restart: {attempts: 10, backoff: [0]})
      open_files = -> { GC.start; ObjectSpace.each_object(IO).count { |io| !io.closed? } }
      before = open_files.call
      pids = Array.new(3) do
        pid = instance.instance_variable_get(:@transport).pid
        expect { instance.call("die", timeout: 10).await }.to raise_error(Gienah::Error)
        eventually { instance.state == :ready }
        pid
      end
      pids.each { |pid| expect { Process.wait(pid) }.to raise_error(Errno::ECHILD) }
      expect(open_files.call).to be <= before
    end

    it "retries a restart that times out" do
      instance = start(<<~RUBY, limits: {"startup_timeout_ms" => 4_000}, restart: {attempts: 5, backoff: [0]})
        path = File.join(__dir__, "starts")
        starts = File.exist?(path) ? File.read(path).to_i : 0
        File.write(path, starts + 1)
        sleep if starts == 1
        Gienah::Plugin.export("die") { exit!(1) }
        Gienah::Plugin.export("echo") { |params| params["value"] }
      RUBY
      expect { instance.call("die", timeout: 10).await }.to raise_error(Gienah::Error)
      eventually { instance.state == :ready }
      expect(instance.call("echo", {"value" => 1}, timeout: 10).await).to eq(1)
    end

    it "disables a crashing plugin and starts it again after the host adds it back" do
      instance = start('Gienah::Plugin.export("die") { exit!(1) }', restart: {attempts: 1, backoff: [0]})
      2.times do
        eventually { instance.state == :ready }
        expect { instance.call("die", timeout: 10).await }.to raise_error(Gienah::Error)
      end
      eventually { @host.disabled?("example") }
      expect { @host.activate("example", reason: "onStartup") }.to raise_error(Gienah::LifecycleError, /disabled/)
      @host.add(instance.manifest)
      expect(@host.activate("example", reason: "onStartup").state).to eq(:ready)
    end

    it "reports the exit status and standard error of a plugin that cannot start" do
      expect { start('$stderr.puts "no config"; exit!(3)') }
        .to raise_error(Gienah::Error, /exited with status 3: no config/)
    end

    it "forgets a request that timed out" do
      instance = start('Gienah::Plugin.export("slow") { sleep(0.3); "done" }', limits: {"max_concurrent_requests" => 1})
      expect { instance.call("slow", timeout: 0.05).await }.to raise_error(Gienah::Timeout)
      expect(instance.call("slow", timeout: 10).await).to eq("done")
    end

    it "limits the requests in flight" do
      instance = start('Gienah::Plugin.export("slow") { sleep(0.3); "done" }', limits: {"max_concurrent_requests" => 2})
      calls = Array.new(2) { instance.call("slow", timeout: 10) }
      expect { instance.call("slow") }.to raise_error(Gienah::Error, /2 requests in flight/)
      expect(calls.map(&:await)).to eq(%w[done done])
      expect(instance.call("slow", timeout: 10).await).to eq("done")
    end

    it "kills a plugin that uses more memory than its limit" do
      skip "no memory limit on Windows" if Gienah::Transport.windows?

      code = 'Gienah::Plugin.export("ok") { 1 }; Gienah::Plugin.export("grow") { $data = "x" * 200_000_000; sleep }'
      instance = start(code, limits: {"memory_mb" => 1_000}, host_limits: {memory_mb: 150}, restart: {attempts: 5, backoff: [0]})
      sleep(1.2)
      expect(instance.call("ok", timeout: 10).await).to eq(1)
      expect { instance.call("grow", timeout: 30).await }.to raise_error(Gienah::Error, /memory, more than its limit of 150 MB/)
      eventually { instance.state == :ready }
      expect(instance.call("ok", timeout: 10).await).to eq(1)
    end

    it "sends printed output to the host instead of the protocol" do
      output = Queue.new
      instance = start('Gienah::Plugin.export("print") { puts "debug"; system(RbConfig.ruby, "-e", "puts :child"); 1 }') do |host|
        host.on_stderr { |text, plugin| output << [plugin.id, text] }
      end
      expect(instance.call("print", timeout: 20).await).to eq(1)
      text = +""
      eventually { text << output.pop.last until output.empty?; text.include?("debug") && text.include?("child") }
    end

    it "answers a request whose result cannot be sent" do
      instance = start(<<~RUBY, limits: {"max_message_bytes" => 10_000}) { |host| host.expose("bad") { Float::NAN } }
        Gienah::Plugin.export("nan") { Float::NAN }
        Gienah::Plugin.export("deep") { 200.times.inject([]) { |value, _| [value] } }
        Gienah::Plugin.export("large") { "x" * 20_000 }
        Gienah::Plugin.export("ask") { Gienah::Plugin.call("bad") }
        Gienah::Plugin.export("ok") { 1 }
      RUBY
      %w[nan deep ask].each do |name|
        expect { instance.call(name, timeout: 10).await }.to raise_error(Gienah::Error, /invalid JSON/)
      end
      expect { instance.call("large", timeout: 10).await }.to raise_error(Gienah::Error, /exceeds 10000 bytes/)
      expect(instance.call("ok", timeout: 10).await).to eq(1)
    end

    it "survives a listener that raises" do
      instance = start('Gienah::Plugin.on("event") { raise "boom" }; Gienah::Plugin.export("ok") { 1 }')
      instance.notify("event")
      expect(instance.call("ok", timeout: 10).await).to eq(1)
    end

    it "does not count a requested stop as a crash" do
      start(<<~RUBY)
        handle = Gienah::Plugin.method(:handle_request)
        Gienah::Plugin.define_singleton_method(:handle_request) do |message|
          message["method"] == "shutdown" ? exit!(0) : handle.call(message)
        end
      RUBY
      @host.deactivate("example")
      expect(@host.activate("example", reason: "onStartup").state).to eq(:ready)
      expect(errors).to be_empty
    end
  end

  describe Gienah::Future do
    it "supports callbacks and cancellation" do
      cancelled = []
      future = described_class.new(1, on_cancel: ->(id) { cancelled << id })
      values = []
      future.then { |value, error| values << [value, error] }
      future.fulfill("done")
      expect(future.await).to eq("done")
      expect(values).to eq([["done", nil]])
      expect(future.cancel).to be(false)
      expect(cancelled).to be_empty
    end
  end
end
