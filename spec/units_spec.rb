# frozen_string_literal: true

require "stringio"
require "tmpdir"

# Everything here runs inside this process, without starting plugins.
RSpec.describe Gienah do
  P = Gienah::Protocol

  def fields(overrides = {})
    {"id" => "example", "name" => "Example", "version" => "1.0.0", "api_version" => 1, "entry" => "main.rb"}.merge(overrides)
  end

  def manifest(overrides = {}) = Gienah::Manifest.from_hash(fields(overrides))
  def frames(*messages) = messages.map { |message| P.frame(message) }.join

  def error_of
    yield
    "nothing raised"
  rescue StandardError => error
    error
  end

  describe Gienah::Protocol do
    def read(text, **options) = described_class.read(StringIO.new(text.b), **options)
    def raw(body, length = body.bytesize) = "Content-Length: #{length}\r\n\r\n#{body}"

    it "writes the length in bytes" do
      message = P.request(1, "é", {"a" => ["日本"]})
      frame = P.frame(message)
      head, body = frame.split("\r\n\r\n", 2)
      expect(head).to eq("Content-Length: #{body.bytesize}")
      expect(frame.encoding).to eq(Encoding::BINARY)
      expect(read(frame)).to eq(message)
      expect(P.frame(message, max_size: body.bytesize)).to eq(frame)
      expect { P.frame(message, max_size: body.bytesize - 1) }.to raise_error(Gienah::ProtocolError, /message exceeds #{body.bytesize - 1} bytes/)
      expect(read(frame, max_size: body.bytesize)).to eq(message)
      expect { read(frame, max_size: body.bytesize - 1) }.to raise_error(Gienah::ProtocolError, /message exceeds #{body.bytesize - 1} bytes/)
    end

    it "reads headers of any case and skips the unknown ones" do
      body = JSON.generate(P.notification("x"))
      expect(read("content-LENGTH:#{body.bytesize}\r\nX-Other: a:b\r\n\r\n#{body}")).to eq(P.notification("x"))
      expect(read("")).to be_nil
    end

    it "explains broken frames" do
      body = JSON.generate(P.notification("x"))
      limit = described_class::MAX_HEADER
      {
        "Content-Length: 5" => /truncated header/, "Content-Length: 5\r\n" => /truncated header/, "Content-Length: 5\n\n" => /truncated header/,
        "X: #{"a" * limit}\r\n\r\n" => /truncated header|oversized header/, "X: #{"a" * (limit - 5)}\r\n" * 2 => /duplicate header|oversized headers/,
        "X: #{"a" * (limit - 10)}\r\nY: aaaaaaaaaa\r\n\r\n" => /oversized headers/, "X: é\r\n\r\n" => /non-ASCII header/, "nothing\r\n\r\n" => /invalid header/,
        ": 5\r\n\r\n" => /invalid header/, "1a: 5\r\n\r\n" => /invalid header/, "a b: 5\r\n\r\n" => /invalid header/, "A: 1\r\na: 2\r\n\r\n" => /duplicate header/,
        "X: 5\r\n\r\n" => /Content-Length/, "Content-Length: x\r\n\r\n" => /Content-Length/, "Content-Length: -5\r\n\r\n" => /Content-Length/,
        "Content-Length: 5 5\r\n\r\n" => /Content-Length/, "\r\n" => /Content-Length/, "Content-Length: 0\r\n\r\n" => /message exceeds/,
        raw(body, body.bytesize + 1) => /truncated body/, raw("\xFF\xFF".b) => /invalid UTF-8/, raw("{a}") => /invalid JSON/
      }.each { |text, message| expect { read(text) }.to raise_error(Gienah::ProtocolError, message), text[0, 60].inspect }
      # Zeros in front do not make the number octal.
      expect(read("Content-Length: 00#{body.bytesize}\r\n\r\n#{body}")).to eq(P.notification("x"))
    end

    it "accepts only requests, notifications and responses" do
      base = {"jsonrpc" => "2.0"}
      good = [{"method" => "a"}, {"method" => "a", "id" => 1, "params" => []}, {"method" => "a", "params" => {}}, {"method" => "a", "params" => nil},
        {"id" => 1, "result" => nil}, {"id" => "a", "result" => 1}, {"id" => 1, "error" => {"message" => "x"}}]
      good.each do |message|
        expect(P.validate_message(base.merge(message))).to eq(base.merge(message))
        symbols = {jsonrpc: "2.0"}.merge(message.transform_keys(&:to_sym))
        expect(P.validate_message(symbols)).to equal(symbols)
      end
      {[] => /must be an object/, {"method" => "a"} => /jsonrpc/, {"jsonrpc" => "1.0", "method" => "a"} => /jsonrpc/, base => /method or id/,
        base.merge("method" => 1) => /nonempty String/, base.merge("method" => "") => /nonempty String/, base.merge("method" => "a", "result" => nil) => /cannot contain/,
        base.merge("method" => "a", "error" => nil) => /cannot contain/, base.merge("method" => "a", "params" => 1) => /params/, base.merge("id" => 1) => /exactly one/,
        base.merge("id" => 1, "result" => 1, "error" => {"message" => "x"}) => /exactly one/, base.merge("id" => 1.5, "result" => 1) => /response id/,
        base.merge("id" => nil, "result" => 1) => /response id/, base.merge("id" => 1, "error" => "x") => /response error/,
        base.merge("id" => 1, "error" => {"message" => 1}) => /response error/}.each do |message, text|
        expect { P.validate_message(message) }.to raise_error(Gienah::ProtocolError, text), message.inspect
      end
    end

    it "builds messages" do
      expect(P.request(1, "a")).to eq("jsonrpc" => "2.0", "id" => 1, "method" => "a", "params" => {})
      expect(P.notification("a", [1])).to eq("jsonrpc" => "2.0", "method" => "a", "params" => [1])
      expect(P.response(1)).to eq("jsonrpc" => "2.0", "id" => 1, "result" => nil)
      expect(P.response(1, result: false)).to eq("jsonrpc" => "2.0", "id" => 1, "result" => false)
      expect(P.response(1, error: {"message" => "x"})).to eq("jsonrpc" => "2.0", "id" => 1, "error" => {"message" => "x"})
      expect { P.response(1, result: false, error: {}) }.to raise_error(ArgumentError)
    end
  end

  describe Gienah::Manifest do
    it "keeps the declared values and cannot be changed" do
      value = manifest("activation" => ["a"], "capabilities" => %w[exec exec net:*.example.com env:A], "contributes" => {"x" => [{"y" => "z"}]}, "limits" => {"memory_mb" => 1.5})
      expect(value.to_h.except(:root)).to eq(id: "example", name: "Example", version: "1.0.0", api_version: 1, entry: "main.rb", activation: ["a"],
        capabilities: %w[exec net:*.example.com env:A], contributes: {"x" => [{"y" => "z"}]}, limits: {"memory_mb" => 1.5})
      expect(value.root).to eq(Dir.pwd)
      inner = value.contributes["x"]
      expect([value, value.activation, value.capabilities, value.contributes, inner, inner[0], inner[0]["y"], value.limits]).to all(be_frozen)
      plain = Gienah::Manifest.from_hash(fields.transform_keys(&:to_sym), root: "a")
      expect([plain.activation, plain.capabilities, plain.contributes, plain.limits, plain.root]).to eq([[], [], {}, {}, File.expand_path("a")])
    end

    it "explains what is wrong" do
      expect { Gienah::Manifest.from_hash([]) }.to raise_error(Gienah::ProtocolError, /must be an object/)
      %w[id name version api_version entry].each do |key|
        expect { Gienah::Manifest.from_hash(fields.reject { |name, _| name == key }) }.to raise_error(Gienah::ProtocolError, "manifest missing #{key}")
      end
      %w[id name version entry].product([nil, "", 1, "a\0"]).each do |key, value|
        expect { manifest(key => value) }.to raise_error(Gienah::ProtocolError, "#{key} must be a nonempty String"), [key, value].inspect
      end
      {"api_version" => [0, -1, "1", 1.0], "activation" => ["a", [1], [""]], "capabilities" => ["exec", [nil], ["net:"], ["execute"], ["xnet:a"], ["Exec"]],
        "contributes" => [[], nil], "limits" => [[], {"other" => 1}, {"memory_mb" => 0}, {"memory_mb" => "1"}, {"memory_mb" => Float::INFINITY}],
        "entry" => ["/main.rb", "../main.rb", "a/../../b.rb", "a\\..\\b.rb"]}.each do |key, values|
        values.each { |value| expect { manifest(key => value) }.to raise_error(Gienah::ProtocolError), [key, value].inspect }
      end
      expect(manifest("entry" => "a..b/..c.rb").entry).to eq("a..b/..c.rb")
      described_class::EXACT_CAPABILITIES.each { |name| expect(manifest("capabilities" => [name]).capabilities).to eq([name]) }
    end

    it "reads comments and trailing commas" do
      Dir.mktmpdir do |directory|
        path = File.join(directory, "plugin.jsonc")
        base = JSON.generate(fields).delete_suffix("}")
        {
          "// a\n%s}" => {}, "%s} // a" => {}, "/* a */%s/* , */}" => {}, "%s, /* \" */ }" => {}, "/**/%s,\n// b \"\n}" => {}, "/* a\n* / **/%s}/***/" => {},
          "%s, \"contributes\": {\"a\": \"// b\", \"c\": \"/* d */\"}}" => {"a" => "// b", "c" => "/* d */"},
          "%s, \"contributes\": {\"a\": \"\\\"// b\", \"c\": \"\\\\\"/* d */,}}" => {"a" => "\"// b", "c" => "\\"},
          "%s, \"contributes\": {\"a\": [1, [2 , ] ,\n], \"b\": \",]\"}}" => {"a" => [1, [2]], "b" => ",]"}
        }.each do |text, contributes|
          File.binwrite(path, text.sub("%s") { base })
          expect(described_class.load(path).contributes).to eq(contributes), text
        end
        ["", "{", "%s,,}", "%s} /", "%s} /* a", "[1,]"].each do |text|
          File.binwrite(path, text.sub("%s") { base })
          result = error_of { described_class.load(path) }
          text == "%s} /* a" ? expect(result).to(be_a(String)) : expect(result).to(be_a(Gienah::ProtocolError), text)
        end
        expect { described_class.load(File.join(directory, "none.json")) }.to raise_error(ArgumentError, /does not exist/)
        expect { described_class.load(directory) }.to raise_error(ArgumentError)
      end
    end
  end

  describe Gienah::Plugin do
    before { described_class.reset! }
    after { described_class.reset! }

    def initialize_message(**params) = P.request(100, "initialize", {"api_version" => 1, "capabilities" => %w[buffer.read]}.merge(params.transform_keys(&:to_s)))

    # Runs the plugin on these messages and returns what it wrote.
    def run(*messages)
      output = StringIO.new
      result = described_class.run(input: StringIO.new(frames(*messages)), output: output)
      expect(result).to be_nil
      expect(described_class.running?).to be(false)
      output.rewind
      [].tap { |written| while (message = P.read(output)) do written << message end }
    end

    it "answers requests until it is told to stop" do
      described_class.export("one") { |params| params["value"] }
      described_class.export("two") { |plugin, params| [plugin == Gienah::Plugin, params] }
      described_class.export("bad") { raise ArgumentError, "no" }
      answers = run(P.request(1, "one", {"value" => 5}), P.request("b", "two", [1]), P.request(3, "none"), P.request(4, "bad"), P.request(5, "shutdown"), P.request(6, "one"))
      expect(answers).to eq([P.response(1, result: 5), P.response("b", result: [true, [1]]),
        P.response(3, error: {"code" => -32601, "message" => "method not found: none"}), P.response(4, error: {"code" => -32000, "message" => "ArgumentError: no"}), P.response(5)])
      expect(run(P.request(1, "none")).length).to eq(1)
    end

    it "learns its capabilities and the size limit" do
      expect(described_class.capability?("buffer.read")).to be(false)
      described_class.export("large") { "x" * 300 }
      answers = run(initialize_message(max_message_bytes: 300), P.request(1, "large"))
      expect(answers.first).to eq(P.response(100, result: {"api_version" => 1}))
      expect(answers.last["error"]).to match("code" => -32_603, "message" => /exceeds 300 bytes/)
      expect([described_class.capability?("buffer.read"), described_class.capability?(:"buffer.read"), described_class.capability?("exec")]).to eq([true, true, false])
    end

    it "passes events to every listener" do
      heard = []
      described_class.on("a") { |params| heard << [1, params] }
      described_class.on("a") { |_| raise "listener" }
      described_class.on("a") { |params| heard << [2, params] }
      described_class.on("b") { |_| heard << :b }
      expect { expect(run(P.notification("a", {"x" => 1}), P.notification("none"))).to be_empty }.to output("a listener failed: RuntimeError: listener\n").to_stderr
      expect(heard).to eq([[1, {"x" => 1}], [2, {"x" => 1}]])
    end

    it "calls the host while it answers a request" do
      described_class.export("ask") { [described_class.call("first", {"a" => 1}), described_class.call("second")] }
      described_class.export("tell") { described_class.notify("news", {"b" => 2}) }
      described_class.export("fail") { described_class.call("third") }
      written = run(P.request(1, "ask"), P.response(1, result: "x"), P.response(2, result: nil), P.request(2, "tell"), P.request(3, "fail"), P.response(3, error: {"message" => "denied"}))
      expect(written).to eq([P.request(1, "first", {"a" => 1}), P.request(2, "second"), P.response(1, result: ["x", nil]), P.notification("news", {"b" => 2}), P.response(2),
        P.request(3, "third"), P.response(3, error: {"code" => -32000, "message" => "Gienah::Error: denied"})])
    end

    it "keeps an answer that arrives while a nested call waits for its own" do
      described_class.export("outer") { described_class.call("slow") }
      described_class.export("inner") { described_class.call("quick") }
      written = run(P.request(7, "outer"), P.request(8, "inner"), P.response(1, result: "slow"), P.response(2, result: "quick"))
      expect(written.last(2)).to eq([P.response(8, result: "quick"), P.response(7, result: "slow")])
    end

    it "notices that the host is gone" do
      described_class.export("ask") { described_class.call("first") }
      expect(run(P.request(1, "ask")).last["error"]["message"]).to eq("Gienah::Error: host closed the connection")
      [-> { described_class.call("x") }, -> { described_class.notify("x") }].each { |use| expect(&use).to raise_error(Gienah::LifecycleError, /not running/) }
    end

    it "checks names and handlers" do
      [nil, "", :a].each do |name|
        expect { described_class.export(name) {} }.to raise_error(ArgumentError, /name/)
        expect { described_class.on(name) {} }.to raise_error(ArgumentError, /event/)
      end
      expect { described_class.export("a") }.to raise_error(ArgumentError, /handler/)
      expect { described_class.on("a") }.to raise_error(ArgumentError, /handler/)
      expect([described_class.export("a") {}, described_class.on("a") {}]).to eq([nil, nil])
    end
  end

  describe Gienah::Future do
    it "passes the outcome to callbacks, early and late" do
      seen = []
      future = described_class.new(5)
      expect([future.id, future.done?]).to eq([5, false])
      expect(future.then { |*values| seen << values }).to equal(future)
      expect(future.fulfill(1)).to equal(future)
      future.fulfill(2)
      future.then { |*values| seen << values }
      expect([future.done?, future.await, seen]).to eq([true, 1, [[1, nil], [1, nil]]])
      expect { future.then }.to raise_error(ArgumentError)
      error = Gienah::Error.new("x")
      expect(error_of { described_class.new(1).fulfill(error: error).await }).to equal(error)
    end

    it "cancels once and tells the other side" do
      cancelled = []
      future = described_class.new(3, on_cancel: ->(id) { cancelled << id; raise "ignored" })
      expect([future.cancel, future.cancel, cancelled]).to eq([true, false, [3]])
      expect { future.await }.to raise_error(Gienah::Error, "request 3 cancelled")
      expect(described_class.new(4).cancel).to be(true)
    end

    it "waits no longer than the timeout" do
      cancelled = []
      future = described_class.new(3, on_cancel: ->(id) { cancelled << id })
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect { future.await(timeout: 0.05) }.to raise_error(Gienah::Timeout, "request 3 timed out")
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be_between(0.05, 5)
      expect(cancelled).to eq([3])
      expect { described_class.new(1).await(timeout: 0) }.to raise_error(Gienah::Timeout)
      expect(described_class.new(1).fulfill(2).await(timeout: 0)).to eq(2)
      [-1, "1", Float::NAN, Float::INFINITY].each { |timeout| expect { described_class.new(1).await(timeout: timeout) }.to raise_error(ArgumentError) }
      late = described_class.new(1)
      Thread.new { sleep(0.02); late.fulfill(:late) }
      expect(late.await(timeout: 10)).to eq(:late)
    end
  end

  describe "a host with fake plugins" do
    def host(fake = Gienah::Testing::FakePlugin.new, **options)
      @transports = []
      factory = ->(plugin, &receive) { fake.transport(plugin, &receive).tap { |transport| @transports << transport } }
      @host = Gienah::Host.new(**{api_version: 1, transport_factory: factory}.merge(options))
    end

    after { @host&.shutdown }

    def ask(instance, method, params = {}, id: 9) = @host.dispatch_request(instance, P.request(id, method, params))

    it "checks its arguments" do
      [nil, 0, -1, "1"].each { |version| expect { Gienah::Host.new(api_version: version) }.to raise_error(ArgumentError) }
      host
      [nil, "", 1].each { |name| expect { @host.expose(name) {} }.to raise_error(ArgumentError, /method/) }
      expect { @host.expose("a") }.to raise_error(ArgumentError, /handler/)
      expect { @host.expose("a", capability: :x) {} }.to raise_error(ArgumentError, /capability/)
      %i[on_contribution on_error on_stderr].each do |name|
        expect { @host.public_send(name) }.to raise_error(ArgumentError)
        expect(@host.public_send(name) {}).to equal(@host)
      end
      expect(@host.expose("a") {}).to equal(@host)
      expect { @host.add({}) }.to raise_error(ArgumentError, /Manifest/)
      expect { @host.add(manifest("api_version" => 2)) }.to raise_error(Gienah::LifecycleError, /version 2/)
      expect { @host.activate("none", reason: "x") }.to raise_error(ArgumentError, /unknown plugin: none/)
    end

    it "activates for the declared reasons" do
      {[] => %w[a], ["a"] => %w[a], ["b"] => [], ["onFile:*"] => %w[onFile: onFile:x], ["x", "a*"] => %w[a ab]}.each do |patterns, reasons|
        %w[a ab b2 onFile: onFile:x].each do |reason|
          host.add(manifest("activation" => patterns))
          wanted = patterns.empty? || reasons.include?(reason)
          expect(!@host.activate(:example, reason: reason.to_sym).nil?).to eq(wanted), [patterns, reason].inspect
          @host.shutdown
        end
      end
    end

    it "keeps one instance until it is deactivated" do
      seen = []
      host.on_contribution { |id, contributes| seen << [id, contributes] }
      expect(@host.add(manifest("contributes" => {"a" => 1}))).to be_a(Gienah::Manifest)
      expect(seen).to eq([["example", {"a" => 1}]])
      first = @host.activate("example", reason: "x")
      expect(@host.activate("example", reason: "y")).to equal(first)
      expect([@host.instances, first.state, first.id]).to eq([[first], :ready, "example"])
      @host.instances.clear
      @host.deactivate(:example)
      expect([@host.instances, first.state, @transports[0].alive?]).to eq([[], :inactive, false])
      expect { first.call("x") }.to raise_error(Gienah::LifecycleError, /example is inactive/)
      expect(@host.activate("example", reason: "x")).not_to equal(first)
      expect([@host.deactivate("none"), @host.disabled?("example")]).to eq([nil, false])
    end

    it "answers what plugins ask" do
      host(dispatch: ->(plugin, method, params) { @heard = [plugin.id, method, params]; raise "listener" if method == "bad" })
      errors = []
      @host.on_error { |error, plugin| errors << [error.message, plugin&.id] }
      @host.expose("one") { |params| params }.expose("two") { |plugin, params| [plugin.id, params] }
      @host.expose("closed", capability: "exec") { 1 }.expose("open", capability: "buffer.read") { 2 }
      @host.expose("denied") { raise Gienah::CapabilityDenied, "not you" }.expose("bad") { raise "broken" }
      @host.add(manifest("capabilities" => ["buffer.read"]))
      plugin = @host.activate("example", reason: "x")
      expect(ask(plugin, "one", [1])).to eq(P.response(9, result: [1]))
      expect(ask(plugin, "two", {"a" => 1})).to eq(P.response(9, result: ["example", {"a" => 1}]))
      expect(ask(plugin, "open")).to eq(P.response(9, result: 2))
      expect(ask(plugin, "closed")).to eq(P.response(9, error: {"code" => -32001, "message" => "capability denied: exec"}))
      expect(ask(plugin, "denied")).to eq(P.response(9, error: {"code" => -32001, "message" => "not you"}))
      expect(ask(plugin, "none")).to eq(P.response(9, error: {"code" => -32601, "message" => "method not found: none"}))
      expect(errors).to be_empty
      expect(ask(plugin, "bad")).to eq(P.response(9, error: {"code" => -32000, "message" => "RuntimeError: broken"}))
      @host.dispatch_notification(plugin, P.notification("news", [2]))
      expect(@heard).to eq(["example", "news", [2]])
      @host.dispatch_notification(plugin, P.notification("bad"))
      expect(errors).to eq([["broken", "example"], ["listener", "example"]])
      # A callback that raises does no harm.
      @host.on_error { raise "again" }
      expect(@host.report_error(Gienah::Error.new("x"))).to be_nil
    end

    it "grants net capabilities by pattern" do
      host.add(manifest("capabilities" => ["net:*.example.com", "net:localhost", "fs.read:net:other"]))
      plugin = @host.activate("example", reason: "x")
      granted = %w[net:a.example.com net:example.com net:localhost net:LOCALHOST net:.example.com net:other exec net:*.example.com].select { |name| plugin.granted?(name) }
      expect(granted).to eq(%w[net:a.example.com net:localhost net:.example.com net:*.example.com])
      expect(plugin.granted?(:"net:localhost")).to be(true)
    end

    it "tells the fake plugin about notifications, and returns its errors" do
      heard = []
      fake = Gienah::Testing::FakePlugin.new.export("bad") { raise "no" }.export("two") { |plugin, params| [plugin.capabilities, params] }
      expect(fake.on_notification { |method, params| heard << [method, params] }).to equal(fake)
      host(fake).add(manifest("capabilities" => ["exec"]))
      plugin = @host.activate("example", reason: "x")
      expect(plugin.notify("news", {"a" => 1})).to be_nil
      expect(heard).to eq([["initialized", {"api_version" => 1}], ["news", {"a" => 1}]])
      expect(plugin.call("two", {"b" => 2}).await).to eq([["exec"], {"b" => 2}])
      expect { plugin.call("bad").await }.to raise_error(Gienah::Error, "RuntimeError: no")
      expect { plugin.call("none").await }.to raise_error(Gienah::Error, "method not found: none")
      transport = @transports.first
      expect([transport.alive?, transport.pid]).to eq([true, Process.pid])
      @host.shutdown
      expect(transport.alive?).to be(false)
      expect { transport.write(P.request(1, "x")) }.to raise_error(Gienah::Error, /closed/)
    end

    it "gives up on a plugin that does not start" do
      fake = Gienah::Testing::FakePlugin.new
      fake.define_singleton_method(:dispatch) { |message| P.response(message["id"], result: 1) if message.key?("id") }
      errors = []
      host(fake).on_error { |error, plugin| errors << [error.message, plugin.state] }
      @host.add(manifest)
      expect { @host.activate("example", reason: "x") }.to raise_error(Gienah::LifecycleError, /initialization failed/)
      expect([errors, @host.instances, @transports[0].alive?]).to eq([[["plugin initialization failed", :failed]], [], false])
      host(transport_factory: ->(*) { raise IOError, "none" }).add(manifest)
      expect { @host.activate("example", reason: "x") }.to raise_error(IOError)
    end

    it "takes limits from the manifest and the host" do
      host(limits: {request_timeout_ms: 500, memory_mb: 100})
      expect(@host.request_timeout(manifest)).to eq(0.5)
      expect(@host.request_timeout(manifest("limits" => {"request_timeout_ms" => 50}))).to eq(0.05)
      expect([nil, 50, 200].map { |value| @host.memory_limit(manifest("limits" => value ? {"memory_mb" => value} : {})) }).to eq([100, 50, 100])
      host
      expect([@host.request_timeout(manifest), @host.memory_limit(manifest)]).to eq([2.0, nil])
      @host.add(manifest)
      plugin = @host.activate("example", reason: "x")
      [0, -1, "1", Float::INFINITY].each { |timeout| expect { plugin.call("x", timeout: timeout) }.to raise_error(ArgumentError, /timeout/) }
      expect([plugin.max_message_size, P::MAX_MESSAGE]).to eq([4_194_304, 4_194_304])
    end

    it "finds manifests below directories and by path" do
      Dir.mktmpdir do |directory|
        {"b/plugin.json" => "b", "a/x/plugin.jsonc" => "a", "a/other.json" => "o"}.each do |name, id|
          path = File.join(directory, name)
          FileUtils.mkdir_p(File.dirname(path))
          File.write(path, JSON.generate(fields("id" => id)))
        end
        expect(host.discover(directory).map(&:id)).to eq(%w[a b])
        expect(host.discover([File.join(directory, "b"), File.join(directory, "a/other.json")]).map(&:id)).to eq(%w[b o])
        expect(host.discover(File.join(directory, "none"))).to eq([])
      end
    end
  end

  describe Gienah::Sandbox do
    it "knows which capabilities need the operating system" do
      dangerous = %w[fs.write:a net:a exec process.exec fs.read:a env:exec ui.panel xexec executor].select { |name| described_class.dangerous?([name]) }
      expect(dangerous).to eq(%w[fs.write:a net:a exec process.exec])
      expect(described_class.dangerous?(nil)).to be(false)
      allow(described_class).to receive(:available?).and_return(false)
      expect { described_class.ensure_safe!(%w[ui.panel exec]) }.to raise_error(Gienah::Error, /unavailable for dangerous/)
      expect(described_class.ensure_safe!(%w[ui.panel fs.read:a])).to be_nil
      allow(described_class).to receive(:available?).and_return(true)
      expect(described_class.ensure_safe!(%w[exec])).to be_nil
    end

    it "translates capabilities into a policy" do
      Dir.mktmpdir do |directory|
        root = File.realpath(directory)
        File.write(File.join(root, "a.txt"), "")
        policy = ->(*capabilities) { described_class.policy_for(capabilities, root: root) }
        library = File.expand_path("../lib", __dir__)
        expect(policy.().then { |value| [value.read_paths, value.write_paths, value.network, value.exec] }).to eq([[root, library], [], false, false])
        expect(policy.("net:example.com").network).to be(true)
        expect(policy.("exec").exec).to be(true)
        expect(policy.("process.exec").exec).to be(true)
        expect(policy.("fs.read:a.txt", "fs.read:a.txt").read_paths).to eq([File.join(root, "a.txt"), root, library])
        expect(policy.("fs.write:a.txt").write_paths).to eq([File.join(root, "a.txt")])
        expect(policy.("fs.write:new/[ab]/c").write_paths).to eq([File.join(root, "new")])
        expect { policy.("fs.write:a.txt/**") }.to raise_error(Gienah::Error, /cannot be created/)
        expect(policy.("fs.read:#{Dir.pwd}").read_paths.first).to eq(Dir.pwd)
      end
    end

    it "passes on common variables and the declared ones" do
      old = ENV.to_h
      ENV["GIENAH_A"] = ENV["GIENAH_B"] = ENV["LC_GIENAH"] = "1"
      names = described_class.environment_names(["env:GIENAH_A", "exec"])
      expect(names).to include("GIENAH_A", "LC_GIENAH", old.keys.find { |name| name.casecmp?("path") })
      expect(names).not_to include("GIENAH_B")
      expect(described_class.environment_names(nil)).not_to include("GIENAH_A")
    ensure
      %w[GIENAH_A GIENAH_B LC_GIENAH].each { |name| ENV.delete(name) }
    end
  end

  describe Gienah::Transport do
    it "checks its arguments and leaves nothing open" do
      expect { described_class.open(["x"]) }.to raise_error(ArgumentError, /receiver/)
      ["x", [], nil].each { |command| expect { described_class.open(command) {} }.to raise_error(ArgumentError, /command/) }
      expect { described_class.open(["/none/program"]) {} }.to raise_error(SystemCallError)
    end
  end
end
