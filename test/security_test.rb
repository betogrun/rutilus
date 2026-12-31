# frozen_string_literal: true

require_relative "test_helper"

class SecurityTest < Minitest::Test
  def test_default_error_handler_does_not_leak_exception_message
    app = Rutilus::App.new
    app.get("/secret-boom") { |_c| raise "SQLITE_ERROR: table secret_tokens missing" }

    runner = Rutilus::TestRunner.new(app)
    res = runner.get("/secret-boom")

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
end
