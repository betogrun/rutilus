# frozen_string_literal: true

require "uri"
require_relative "test_helper"

class SecurityTest < Minitest::Test
  def test_default_error_handler_does_not_leak_exception_message
    app = Rutilus::App.new
    app.get("/secret-boom") { |_c| raise "SQLITE_ERROR: table secret_tokens missing" }

    runner = Rutilus::TestRunner.new(app)
    res = nil
    _out, log = capture_io { res = runner.get("/secret-boom") }

    # Operators still see the full error in the logs.
    assert_includes log, "secret_tokens"
    assert_equal 500, res[:status]
    assert_equal "Internal Server Error", res[:body]
    refute_includes res[:body], "secret_tokens"
  end

  def test_cancel_releases_suspended_fiber
    app = Rutilus::App.new
    app.get("/kv") do |c|
      c.kv_get(:CACHE, "k")
      c.text("done")
    end

    step = app.start(method: "GET", path: "/kv")
    assert_equal "effect", step[:type]
    assert_equal 1, app.active_fibers_count

    assert_equal true, app.cancel(step[:fiber_id])
    assert_equal 0, app.active_fibers_count
    assert_equal false, app.cancel(step[:fiber_id])

    assert_raises(Rutilus::Error) { app.resume(step[:fiber_id], "late") }
  end

  def test_cancel_json_and_runner_cleanup_on_effect_failure
    app = Rutilus::App.new
    app.get("/fail-effect") do |c|
      c.kv_get(:CACHE, "missing-handler")
      c.text("unreachable")
    end

    # Test cancel_json directly for the JS/WASM bridge.
    step = JSON.parse(app.start_json(JSON.generate({ method: "GET", path: "/fail-effect" })))
    assert_equal 1, app.active_fibers_count
    cancelled = JSON.parse(app.cancel_json(step["fiber_id"]))
    assert_equal({ "cancelled" => true }, cancelled)
    assert_equal 0, app.active_fibers_count

    # TestRunner must release the Fiber when an effect handler raises.
    runner = Rutilus::TestRunner.new(app)
    assert_raises(Rutilus::Error) { runner.get("/fail-effect") }
    assert_equal 0, app.active_fibers_count
  end

  def test_effect_limit_prevents_infinite_effect_loops
    app = Rutilus::App.new
    app.get("/loop") do |c|
      loop { c.kv_get(:CACHE, "spin") }
    end

    runner = Rutilus::TestRunner.new(app, handlers: { kv_get: ->(_) { "ok" } }, max_effects: 5)
    err = assert_raises(Rutilus::Error) { runner.get("/loop") }

    assert_includes err.message, "Effect limit exceeded"
    assert_equal 0, app.active_fibers_count
  end

  def test_response_rejects_crlf_and_nul_header_injection
    assert_raises(ArgumentError) do
      Rutilus::Response.new(headers: { "location" => "https://example.com\r\nSet-Cookie: evil=1" })
    end

    assert_raises(ArgumentError) do
      Rutilus::Response.new(headers: { "x-bad\nname" => "ok" })
    end

    assert_raises(ArgumentError) do
      Rutilus::Response.new.with_header("x-test", "value\0null")
    end
  end

  def test_safe_path_blocks_traversal_and_preserves_valid_paths
    assert_equal "public/assets/app.css", Rutilus::Security.safe_path("public", "assets/app.css")
    assert_equal "public/assets/c++.svg", Rutilus::Security.safe_path("public", "assets/c++.svg")
    assert_equal "public", Rutilus::Security.safe_path("public/", "")

    assert_nil Rutilus::Security.safe_path("public", "../secrets.json")
    assert_nil Rutilus::Security.safe_path("public", "assets/../../secrets.json")
    assert_nil Rutilus::Security.safe_path("public", "%2e%2e/secrets.json")
    assert_nil Rutilus::Security.safe_path("public", "assets\\..\\secrets.json")
    assert_nil Rutilus::Security.safe_path("public", "assets/file.txt\0.png")
    assert_nil Rutilus::Security.safe_path("public", "./index.html")
  end

  def test_context_safe_path_helper
    app = Rutilus::App.new
    app.get("/files/*path") do |c|
      key = c.safe_path("public", c.req.param(:path))
      next c.not_found unless key

      c.r2_stream(:ASSETS, key)
    end

    runner = Rutilus::TestRunner.new(app)

    ok = runner.get("/files/images/logo.png")
    assert_equal "r2_stream", ok[:type]
    assert_equal "public/images/logo.png", ok[:key]

    blocked = runner.get("/files/../../etc/passwd")
    assert_equal 404, blocked[:status]
  end

  def test_secure_headers_middleware_sets_defaults_without_overwriting
    app = Rutilus::App.new
    app.use(&Rutilus::Middleware.secure_headers(csp: "default-src 'self'"))

    app.get("/default") { |c| c.text("ok") }
    app.get("/custom") { |c| c.text("ok").with_header("x-frame-options", "SAMEORIGIN") }

    runner = Rutilus::TestRunner.new(app)

    default_res = runner.get("/default")
    assert_equal "nosniff", default_res[:headers]["x-content-type-options"]
    assert_equal "DENY", default_res[:headers]["x-frame-options"]
    assert_equal "strict-origin-when-cross-origin", default_res[:headers]["referrer-policy"]
    assert_equal "default-src 'self'", default_res[:headers]["content-security-policy"]

    custom_res = runner.get("/custom")
    assert_equal "SAMEORIGIN", custom_res[:headers]["x-frame-options"]
    assert_equal "nosniff", custom_res[:headers]["x-content-type-options"]
  end

  def test_serialization_failure_releases_the_suspended_fiber
    app = Rutilus::App.new
    app.get("/start") { |c| c.d1_all(:DB, "SELECT ?", [Float::NAN]) }
    app.get("/resume") do |c|
      c.kv_get(:CACHE, "ok")
      c.kv_put(:CACHE, "k", "\xFF")
    end

    assert_raises(JSON::GeneratorError) { app.start_json(JSON.generate({ path: "/start" })) }
    assert_equal 0, app.active_fibers_count

    step = JSON.parse(app.start_json(JSON.generate({ path: "/resume" })))
    assert_equal 1, app.active_fibers_count
    assert_raises(JSON::GeneratorError) { app.resume_json(step["fiber_id"], "null") }
    assert_equal 0, app.active_fibers_count
  end

  def test_script_errors_are_handled_and_release_the_fiber
    app = Rutilus::App.new
    app.get("/syntax") { |c| c.erb(inline: "<% if %>") }
    app.get("/not-implemented") { |_c| raise NotImplementedError, "todo" }
    app.on_error { |err, c| c.text(err.class.name, status: 500) }

    runner = Rutilus::TestRunner.new(app)
    assert_equal "SyntaxError", runner.get("/syntax")[:body]
    assert_equal "NotImplementedError", runner.get("/not-implemented")[:body]
    assert_equal 0, app.active_fibers_count
  end

  def test_fatal_exceptions_propagate_but_release_the_fiber
    app = Rutilus::App.new
    app.get("/overflow") do |c|
      c.kv_get(:CACHE, "k")
      raise SystemStackError, "stack level too deep"
    end

    step = app.start(method: "GET", path: "/overflow")
    assert_raises(SystemStackError) { app.resume(step[:fiber_id], nil) }
    assert_equal 0, app.active_fibers_count
  end

  def test_secure_headers_apply_to_string_results_and_error_pages
    app = Rutilus::App.new
    app.use(&Rutilus::Middleware.secure_headers)
    app.get("/") { "hi" }
    app.get("/boom") { |_c| raise "kaboom" }

    runner = Rutilus::TestRunner.new(app)

    ok = runner.get("/")
    assert_equal 200, ok[:status]
    assert_equal "hi", ok[:body]
    assert_equal "nosniff", ok[:headers]["x-content-type-options"]

    boom = nil
    capture_io { boom = runner.get("/boom") }
    assert_equal 500, boom[:status]
    assert_equal "Internal Server Error", boom[:body]
    assert_equal "DENY", boom[:headers]["x-frame-options"]
  end

  def test_parallel_effects_count_against_the_effect_limit
    kv = Rutilus::Effect.kv_get(binding: :CACHE, key: "k")
    app = Rutilus::App.new
    app.get("/within") { |c| c.json(c.parallel([kv, Rutilus::Effect.parallel({ a: kv, b: kv })])) }
    app.get("/over") { |c| c.json(c.parallel([kv, Rutilus::Effect.parallel([kv, kv, kv])])) }
    app.get("/empty-loop") { |c| loop { c.parallel([]) } }

    calls = 0
    runner = Rutilus::TestRunner.new(app, handlers: { kv_get: ->(_) { calls += 1 } }, max_effects: 3)

    assert_equal 200, runner.get("/within")[:status]
    assert_equal 3, calls

    # The batch is rejected before any of its effects run.
    assert_raises(Rutilus::Error) { runner.get("/over") }
    assert_equal 3, calls

    assert_raises(Rutilus::Error) { runner.get("/empty-loop") }
    assert_equal 0, app.active_fibers_count
  end

  def test_response_requires_rfc9110_header_names_and_freezes_headers
    ["", "x bad", "x:bad", "x(bad)", "caf\u00E9"].each do |name|
      assert_raises(ArgumentError, "Expected #{name.inspect} to be rejected") do
        Rutilus::Response.new(headers: { name => "ok" })
      end
    end

    res = Rutilus::Response.new(headers: { "X-Custom_1.~" => "ok" })
    assert_equal "ok", res.header("x-custom_1.~")
    assert_predicate res.headers, :frozen?
    assert_predicate res.with_header("x-other", "1").headers, :frozen?
  end

  def test_erb_never_evaluates_an_untrusted_template_name
    app = Rutilus::App.new(views: { "home" => "home" })
    app.get("/") { |c| c.erb(c.req.query_param("page"), layout: c.req.query_param("layout")) }
    app.on_error { |err, c| c.text(err.message, status: 500) }

    runner = Rutilus::TestRunner.new(app)
    assert_equal "home", runner.get("/?page=home")[:body]

    ["page=<%25=7*6%25>", "page=home&layout=<%25=7*6%25>"].each do |query|
      res = runner.get("/?#{query}")
      assert_equal 500, res[:status]
      assert_equal 'Template not found: "<%=7*6%>"', res[:body]
    end
  end

  def test_response_rejects_unicode_header_names_before_downcasing
    assert_raises(ArgumentError) { Rutilus::Response.new(headers: { "X-\u212A" => "1" }) }
    assert_raises(ArgumentError) { Rutilus::Response.new.with_header("X-\u212A", "1") }
  end

  def test_safe_path_percent_decoding
    safe = ->(path) { Rutilus::Security.safe_path("p", path) }

    assert_equal "p/café/€", safe.call("caf%C3%A9/%e2%82%AC")
    assert_equal "p/a/b", safe.call("a%2Fb")
    assert_equal "p/a+b c", safe.call("a+b%20c")
    assert_equal "p/%2e%2e", safe.call("%252e%252e")
    ["%2e%2e", "a%2F%2E%2E%2Fb", "a%00b", "a%5Cb", "%ZZ", "%2", "100%", "%%41", "%FF", "%C3", "a%FF/b", "\xFF"].each do |path|
      assert_nil safe.call(path), path.inspect
    end
  end

  # `URI.decode_uri_component` is the reference for the dependency-free decoder.
  def test_percent_decoder_matches_uri
    random = Random.new(1234)
    alphabet = ["a", "+", "%", "2", "e", "F", "Z", "0", "5", "/", ".", "é", "%C3", "%A9", "%FF", "%00"]

    2_000.times do
      input = Array.new(random.rand(0..8)) { alphabet.sample(random: random) }.join
      expected = outcome { URI.decode_uri_component(input) }
      actual = outcome { Rutilus::Security.send(:decode_percent_encoding, input) }

      assert_equal expected, actual, input.inspect
    end
  end

  def outcome
    value = yield
    [value.bytes, value.encoding]
  rescue ArgumentError => e
    e.class
  end
  private :outcome
end
