# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "net/http"
require "rbconfig"
require "socket"
require "stringio"
require "tmpdir"

class LocalServerTest < Minitest::Test
  APP_SOURCE = <<~RUBY
    require "rutilus"
    require_relative "app/greeting"
    APP = Rutilus::App.new(views: "views")
    APP.get("/") { |c| c.text(Greeting::TEXT) }
    APP.get("/view") { |c| c.erb(:page) }
    APP.post("/echo") { |c| c.text(c.req.body.to_s) }
    APP.get("/cookie") { |c| c.text(c.req.cookie("sid").to_s, headers: { "set-cookie" => "sid=2" }) }
    APP.get("/count") do |c|
      value = c.kv_get(:KV, "n").to_i + 1
      c.kv_put(:KV, "n", value)
      c.text(value.to_s)
    end
    APP.itself
  RUBY

  def setup
    Object.send(:remove_const, :APP) if Object.const_defined?(:APP, false)
    @dir = Dir.mktmpdir
    write("app.rb", APP_SOURCE)
    write("app/greeting.rb", "module Greeting\n  TEXT = \"one\"\nend\n")
    write("views/page.erb", "first view")
    write("public/robots.txt", "robots")
    @out = StringIO.new
    @err = StringIO.new
  end

  def teardown
    stop_server
    FileUtils.remove_entry(@dir)
  end

  def write(name, content)
    path = File.join(@dir, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end

  def start_server(**options)
    options = { app_path: File.join(@dir, "app.rb"), port: 0, stdout: @out, stderr: @err }.merge(options)
    @server = Rutilus::LocalServer.new(**options).bind
    @thread = Thread.new { @server.run }
  end

  def stop_server
    return unless @server

    @server.stop
    assert @thread.join(5), "server did not stop"
    @server = nil
  end

  def http
    Net::HTTP.start("127.0.0.1", @server.port) { |connection| yield connection }
  end

  def get(path, headers = {})
    http { |c| c.get(path, headers) }
  end

  def raw(request)
    TCPSocket.open("127.0.0.1", @server.port) do |socket|
      socket.write(request)
      socket.read
    end
  end

  def test_serves_routes_bodies_cookies_head_and_public_files
    start_server

    assert_equal "one", get("/").body
    assert_equal "first view", get("/view").body
    assert_equal "robots", get("/robots.txt").body
    assert_equal "data\u00e9", http { |c| c.post("/echo", "data\u00e9", "content-type" => "text/plain") }.body.force_encoding("UTF-8")
    response = get("/cookie", "cookie" => "sid=1")
    assert_equal ["1", ["sid=2"]], [response.body, response.get_fields("set-cookie")]
    head = raw("HEAD /robots.txt HTTP/1.1\r\nHost: x\r\n\r\n")
    assert_includes head, "content-length: 6\r\n"
    assert head.end_with?("\r\n\r\n")
    assert_equal "404", get("/missing").code
    assert_includes @out.string, "listening on http://127.0.0.1:#{@server.port}"
    assert_match(%r{^GET /missing 404 \d+\.\dms$}, @out.string)
  end

  def test_writes_repeated_headers_as_separate_lines
    app = Object.new
    def app.start_json(_)
      JSON.generate(type: "response", status: 200, headers: { "set-cookie" => %w[a=1 b=2] }, body: "ok")
    end
    start_server(app_path: nil, app: app)

    assert_equal %w[a=1 b=2], get("/").get_fields("set-cookie")
  end

  def test_chunked_bodies_and_malformed_requests
    start_server(max_body_bytes: 8)
    chunked = "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n"

    assert raw("#{chunked}3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n").end_with?("\r\n\r\nabcde")
    assert_includes raw("#{chunked}9\r\n123456789\r\n0\r\n\r\n"), " 413 "
    assert_includes raw("#{chunked}zz\r\n"), " 400 "
    assert_includes raw("POST /echo HTTP/1.1\r\nContent-Length: 100\r\n\r\n#{"x" * 100}"), " 413 "
    assert_includes raw("POST /echo HTTP/1.1\r\nContent-Length: -1\r\n\r\n"), " 400 "
    assert_includes raw("POST /echo HTTP/1.1\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n"), " 400 "
    assert_includes raw("garbage\r\n\r\n"), " 400 "
    assert_includes raw("GET / HTTP/2.0\r\n\r\n"), " 505 "
    assert_includes raw("GET /#{"a" * 9000} HTTP/1.1\r\n\r\n"), " 400 "
    assert_includes raw("GET / HTTP/1.1\r\nX: #{"a" * 9000}\r\n\r\n"), " 431 "
    assert_equal "one", get("/").body
  end

  def test_reloads_changed_code_and_views_without_leaking_state
    warnings = capture_io do
      start_server
      assert_equal "one", get("/").body
      assert_equal "1", get("/count").body

      write("app/greeting.rb", "module Greeting\n  TEXT = \"second\"\nend\n")
      assert_equal "second", get("/").body
      write("views/page.erb", "second view")
      assert_equal "second view", get("/view").body
      assert_equal "2", get("/count").body, "effects state survives a reload"
      assert_equal 5, Object.const_get(:APP).routes.size
    end

    assert_empty warnings.last
    assert_includes @out.string, "Reloaded"
    stop_server
    refute Object.const_defined?(:APP, false)
    refute Object.const_defined?(:Greeting, false)
  end

  def test_recovers_from_a_broken_reload
    start_server
    write("app.rb", "APP = (")
    assert_equal "500", get("/").code
    assert_includes @err.string, "Reload failed"

    write("app.rb", APP_SOURCE + "# fixed\n")
    assert_equal "one", get("/").body
  end

  def test_reloads_and_recovers_helpers_outside_app
    write("lib/helper.rb", "module Helper\n  TEXT = \"one\"\nend\n")
    write("app.rb", <<~RUBY)
      require_relative "lib/helper"
      APP = Rutilus::App.new
      APP.get("/") { |c| c.text(Helper::TEXT) }
      APP.get("/lazy") do |c|
        require_relative "lib/lazy"
        c.text(Lazy::TEXT)
      end
      APP.itself
    RUBY
    write("lib/lazy.rb", "module Lazy\n  TEXT = \"lazy\"\nend\n")
    start_server
    assert_equal "one", get("/").body

    write("lib/helper.rb", "module Helper\n  TEXT = \"second\"\nend\n")
    assert_equal "second", get("/").body

    write("lib/helper.rb", "module Helper\n  TEXT = (\n")
    assert_equal "500", get("/").code
    assert_equal "500", get("/").code
    write("lib/helper.rb", "module Helper\n  TEXT = \"fixed\"\nend\n")
    assert_equal "fixed", get("/").body

    assert_equal "lazy", get("/lazy").body
    write("lib/lazy.rb", "module Lazy\n  TEXT = \"lazier\"\nend\n")
    assert_equal "lazier", get("/lazy").body
  end

  def test_recovers_when_a_new_dependency_is_broken_or_missing
    start_server
    source = APP_SOURCE.sub("APP =", "require_relative \"lib/extra\"\nAPP =")

    write("app.rb", source)
    assert_equal "500", get("/").code
    write("lib/extra.rb", "def (\n")
    assert_equal "500", get("/").code
    write("lib/extra.rb", "# fixed\n")
    assert_equal "one", get("/").body
  end

  def test_loads_apps_that_require_from_the_app_root
    write("app.rb", APP_SOURCE.sub('require_relative "app/greeting"', 'require "app/greeting"'))
    load_path = $LOAD_PATH.dup
    start_server

    assert_equal "one", get("/").body
    write("app/greeting.rb", "module Greeting\n  TEXT = \"second\"\nend\n")
    assert_equal "second", get("/").body
    assert_equal load_path, $LOAD_PATH
  end

  def test_no_reload_keeps_the_loaded_app
    start_server(reload: false)
    write("app/greeting.rb", "module Greeting\n  TEXT = \"second\"\nend\n")

    assert_equal "one", get("/").body
  end

  def test_command_shuts_down_cleanly_on_signals
    root = File.expand_path("..", __dir__)
    %w[INT TERM].each do |signal|
      IO.popen([RbConfig.ruby, "-w", "-I#{root}/lib", "#{root}/exe/rutilus", "server", "-p", "0"],
               chdir: @dir, err: [:child, :out]) do |io|
        banner = io.gets
        assert_includes banner, "listening on"
        io.gets
        Process.kill(signal, io.pid)
        assert_equal "", io.read
      end
      assert_equal 0, $?.exitstatus
    end
  end
end
