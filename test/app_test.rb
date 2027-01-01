# frozen_string_literal: true

require_relative "test_helper"

class AppTest < Minitest::Test
  def test_basic_routes_and_json_response
    app = Rutilus::App.new
    app.get("/") { |c| c.text("Hello Rutilus") }
    app.get("/posts/:slug") { |c| c.json({ slug: c.req.param(:slug), page: c.req.query_param(:page) }) }

    runner = Rutilus::TestRunner.new(app)

    root = runner.get("/")
    assert_equal "response", root[:type]
    assert_equal 200, root[:status]
    assert_equal "Hello Rutilus", root[:body]
    assert_equal "text/plain; charset=utf-8", root[:headers]["content-type"]

    post = runner.get("/posts/hello-world", url: "https://rutilus.dev/posts/hello-world?page=2")
    assert_equal 200, post[:status]
    assert_equal({ "slug" => "hello-world", "page" => "2" }, JSON.parse(post[:body]))
  end

  def test_onion_middleware_and_context_store
    app = Rutilus::App.new
    order = []

    app.use do |c, nxt|
      order << :before_auth
      c.set(:user, c.req.header("x-user-email") || "anonymous")
      res = nxt.call
      order << :after_auth
      res.with_header("x-powered-by", "Rutilus")
    end

    app.use do |_c, nxt|
      order << :before_inner
      res = nxt.call
      order << :after_inner
      res
    end

    app.get("/me") do |c|
      order << :handler
      c.text("hello #{c.get(:user)}")
    end

    runner = Rutilus::TestRunner.new(app)
    res = runner.get("/me", headers: { "X-User-Email" => "alice@example.com" })

    assert_equal 200, res[:status]
    assert_equal "hello alice@example.com", res[:body]
    assert_equal "Rutilus", res[:headers]["x-powered-by"]
    assert_equal %i[before_auth before_inner handler after_inner after_auth], order
  end

  def test_sans_io_fiber_effects_d1_kv_and_fetch
    app = Rutilus::App.new

    app.get("/posts/:slug") do |c|
      slug = c.req.param(:slug)
      post = c.d1_first(:DB, "SELECT * FROM posts WHERE slug = ?", [slug])
      views = c.kv_get(:CACHE, "views:#{slug}", format: :json)
      c.json({ post: post, views: views })
    end

    runner = Rutilus::TestRunner.new(
      app,
      handlers: {
        d1_first: ->(p) { { "slug" => p[:params].first, "title" => "Hello Rutilus" } },
        kv_get: ->(p) { { "key" => p[:key], "count" => 42 } }
      }
    )

    res = runner.get("/posts/hello-world")
    assert_equal 200, res[:status]

    parsed = JSON.parse(res[:body])
    assert_equal "Hello Rutilus", parsed.dig("post", "title")
    assert_equal 42, parsed.dig("views", "count")
    assert_equal %w[d1_first kv_get], runner.effects.map { |e| e[:op] }
  end

  def test_parallel_effects
    app = Rutilus::App.new

    app.get("/feed") do |c|
      results = c.parallel(
        upstream: Rutilus::Effect.fetch(url: "https://api.example.com/posts"),
        config: Rutilus::Effect.r2_get(binding: :ASSETS, key: "config/site.json")
      )
      c.json(results)
    end

    runner = Rutilus::TestRunner.new(
      app,
      handlers: {
        fetch: ->(p) { { "status" => 200, "url" => p[:url] } },
        r2_get: ->(p) { { "key" => p[:key], "theme" => "rutilus" } }
      }
    )

    res = runner.get("/feed")
    assert_equal 200, res[:status]
    parsed = JSON.parse(res[:body])
    assert_equal 200, parsed.dig("upstream", "status")
    assert_equal "rutilus", parsed.dig("config", "theme")
    assert_equal ["parallel"], runner.effects.map { |e| e[:op] }
  end

  def test_zero_copy_r2_stream_directive
    app = Rutilus::App.new

    app.get("/files/*path") do |c|
      path = c.req.param(:path)
      path = "index.html" if path.empty?

      c.r2_stream(:ASSETS, "public/#{path}", headers: { "cache-control" => "public, max-age=60" })
    end

    runner = Rutilus::TestRunner.new(app)
    res = runner.get("/files/")

    assert_equal "r2_stream", res[:type]
    assert_equal "ASSETS", res[:binding]
    assert_equal "public/index.html", res[:key]
    assert_equal 200, res[:status]
    assert_equal "public, max-age=60", res[:headers]["cache-control"]
  end

  def test_sub_app_mounting_and_error_handling
    sub = Rutilus::App.new
    sub.get("/") { |c| c.text("posts index") }
    sub.get("/boom") { |_c| raise "kaboom" }

    app = Rutilus::App.new
    app.route("/posts", sub)
    app.not_found { |c| c.json({ error: "missing", path: c.req.path }, status: 404) }
    app.on_error { |err, c| c.json({ error: err.message }, status: 500) }

    runner = Rutilus::TestRunner.new(app)

    assert_equal "posts index", runner.get("/posts")[:body]

    missing = runner.get("/unknown")
    assert_equal 404, missing[:status]
    assert_equal "/unknown", JSON.parse(missing[:body])["path"]

    boom = runner.get("/posts/boom")
    assert_equal 500, boom[:status]
    assert_equal "kaboom", JSON.parse(boom[:body])["error"]
  end

  def test_json_bridge_roundtrip
    app = Rutilus::App.new
    app.get("/kv/:key") do |c|
      val = c.kv_get(:CACHE, c.req.param(:key))
      c.text("value=#{val}")
    end

    step1 = JSON.parse(app.start_json(JSON.generate({ method: "GET", path: "/kv/hello" })))
    assert_equal "effect", step1["type"]
    assert_equal "kv_get", step1["op"]
    assert_equal "hello", step1.dig("payload", "key")

    step2 = JSON.parse(app.resume_json(step1["fiber_id"], JSON.generate("world")))
    assert_equal "response", step2["type"]
    assert_equal 200, step2["status"]
    assert_equal "value=world", step2["body"]
  end

  def test_mounted_sub_app_enforces_its_auth_middleware
    handler_calls = 0
    admin = Rutilus::App.new
    admin.use do |c, nxt|
      c.req.header("authorization") == "secret" ? nxt.call : c.text("Forbidden", status: 403)
    end
    admin.get("/users") do |c|
      handler_calls += 1
      c.text("users for #{c.get(:tenant)}")
    end

    app = Rutilus::App.new
    app.use do |c, nxt|
      c.set(:tenant, "acme")
      nxt.call.with_header("x-parent", "yes")
    end
    app.route("/admin", admin)
    app.get("/public") { |c| c.text("public") }

    runner = Rutilus::TestRunner.new(app)

    denied = runner.get("/admin/users")
    assert_equal 403, denied[:status]
    assert_equal "Forbidden", denied[:body]
    assert_equal "yes", denied[:headers]["x-parent"]
    assert_equal 0, handler_calls

    allowed = runner.get("/admin/users", headers: { "authorization" => "secret" })
    assert_equal 200, allowed[:status]
    assert_equal "users for acme", allowed[:body]

    # The sub-app middleware must not leak into the parent's own routes.
    assert_equal 200, runner.get("/public")[:status]
  end

  def test_mounted_sub_app_middleware_registered_after_mounting_still_applies
    admin = Rutilus::App.new
    admin.get("/") { |c| c.text("secret") }

    app = Rutilus::App.new
    app.route("/admin", admin)
    admin.use { |c, _nxt| c.text("Forbidden", status: 403) }

    assert_equal 403, Rutilus::TestRunner.new(app).get("/admin")[:status]
  end

  def test_deeply_mounted_sub_apps_run_every_middleware_chain
    order = []
    inner = Rutilus::App.new
    inner.use { |_c, nxt| order << :inner; nxt.call }
    inner.get("/leaf") { |c| c.text(c.kv_get(:CACHE, "leaf")) }

    middle = Rutilus::App.new
    middle.use { |_c, nxt| order << :middle; nxt.call }
    middle.route("/inner", inner)

    outer = Rutilus::App.new
    outer.use { |_c, nxt| order << :outer; nxt.call }
    outer.route("/middle", middle)

    res = Rutilus::TestRunner.new(outer, handlers: { kv_get: ->(_) { "value" } }).get("/middle/inner/leaf")
    assert_equal "value", res[:body]
    assert_equal %i[outer middle inner], order
  end

  def test_mounted_sub_app_views_take_precedence_over_parent_views
    sub = Rutilus::App.new(views: { "page.html.erb" => "sub page", "layout.html.erb" => "[sub <%= yield %>]" })
    sub.get("/page") { |c| c.erb(:page, layout: :layout) }
    sub.get("/shared") { |c| c.erb(:shared) }

    app = Rutilus::App.new(views: { "page.html.erb" => "parent page", "shared.html.erb" => "parent shared" })
    app.route("/sub", sub)
    app.get("/page") { |c| c.erb(:page) }

    runner = Rutilus::TestRunner.new(app)
    assert_equal "[sub sub page]", runner.get("/sub/page")[:body]
    assert_equal "parent shared", runner.get("/sub/shared")[:body]
    assert_equal "parent page", runner.get("/page")[:body]
  end

  def test_mounted_sub_app_error_handler_runs_inside_parent_middleware
    sub = Rutilus::App.new(views: { "error.html.erb" => "sub error: <%= message %>" })
    sub.get("/boom") { |_c| raise "kaboom" }
    sub.on_error { |err, c| c.erb(:error, locals: { message: err.message }, status: 502) }

    app = Rutilus::App.new
    app.use(&Rutilus::Middleware.secure_headers)
    app.on_error { |_err, c| c.text("parent error", status: 500) }
    app.route("/sub", sub)
    app.get("/boom") { |_c| raise "kaboom" }

    runner = Rutilus::TestRunner.new(app)

    mounted = runner.get("/sub/boom")
    assert_equal 502, mounted[:status]
    assert_equal "sub error: kaboom", mounted[:body]
    assert_equal "nosniff", mounted[:headers]["x-content-type-options"]

    assert_equal "parent error", runner.get("/boom")[:body]
  end

  def test_failing_sub_app_error_handler_falls_back_to_parent_handler
    sub = Rutilus::App.new
    sub.get("/boom") { |_c| raise "original" }
    sub.on_error { |_err, _c| raise "handler failed" }

    app = Rutilus::App.new
    app.on_error { |err, c| c.text("#{err.message} <- #{err.cause.message}", status: 500) }
    app.route("/sub", sub)

    assert_equal "handler failed <- original", Rutilus::TestRunner.new(app).get("/sub/boom")[:body]
  end

  def test_string_results_are_normalized_before_reaching_middleware
    app = Rutilus::App.new
    app.use(&Rutilus::Middleware.secure_headers)
    app.use { |_c, nxt| nxt.call.status == 200 ? "wrapped" : nxt.call }
    app.get("/") { "hi" }

    res = Rutilus::TestRunner.new(app).get("/")
    assert_equal 200, res[:status]
    assert_equal "wrapped", res[:body]
    assert_equal "nosniff", res[:headers]["x-content-type-options"]
  end

  def test_host_views_are_used_when_views_directory_does_not_exist
    $rutilus_views = { "index.html.erb" => "host view" }

    [nil, "missing/views"].each do |views|
      app = Rutilus::App.new(views: views)
      app.get("/") { |c| c.erb(:index) }
      assert_equal "host view", Rutilus::TestRunner.new(app).get("/")[:body]
    end

    # Explicit templates always win over the ones injected by the host.
    explicit = Rutilus::App.new(views: { "index" => "explicit view" })
    explicit.get("/") { |c| c.erb(:index) }
    assert_equal "explicit view", Rutilus::TestRunner.new(explicit).get("/")[:body]
  ensure
    $rutilus_views = nil
  end

  def test_missing_views_directory_raises_without_host_views
    assert_raises(Rutilus::Error) { Rutilus::App.new(views: "missing/views") }
  end

  def test_head_requests_fall_back_to_get_and_suppress_the_body
    app = Rutilus::App.new
    app.get("/page") { |c| c.text("content", headers: { "etag" => "abc" }) }
    app.get("/file") { |c| c.r2_stream(:ASSETS, "file.txt") }

    runner = Rutilus::TestRunner.new(app)
    res = runner.head("/page")
    assert_equal 200, res[:status]
    assert_equal "", res[:body]
    assert_equal "abc", res[:headers]["etag"]

    # The bridge used by the Worker host suppresses the body too.
    step = JSON.parse(app.start_json(JSON.generate({ method: "HEAD", path: "/page" })))
    assert_equal "", step["body"]

    # Directives are preserved so the host can look up the object metadata.
    assert_equal "r2_stream", runner.head("/file")[:type]
    assert_equal 404, runner.head("/missing")[:status]
  end

  def test_null_body_statuses_have_no_body_in_test_runner
    app = Rutilus::App.new
    app.get("/status/:code") { |c| c.text("ignored", status: c.req.param(:code)) }

    runner = Rutilus::TestRunner.new(app)
    [204, 205, 304].each { |code| assert_equal "", runner.get("/status/#{code}")[:body] }
    assert_equal "ignored", runner.get("/status/200")[:body]
  end

  def test_request_parsing_tolerates_malformed_urls_and_queries
    app = Rutilus::App.new
    app.get("/*path") { |c| c.json({ path: c.req.path, query: c.req.query }) }
    runner = Rutilus::TestRunner.new(app)

    parse = ->(target, **opts) { JSON.parse(runner.get(target, **opts)[:body]) }

    assert_equal({ "path" => "/100%", "query" => {} }, parse.call("/100%"))
    assert_equal({ "path" => "/a|b", "query" => {} }, parse.call("/a|b"))
    assert_equal({ "path" => "/posts", "query" => { "page" => "2" } }, parse.call("/posts?page=2"))
    assert_equal({ "path" => "/", "query" => { "q" => "x" } }, parse.call("?q=x"))
    assert_equal(
      { "path" => "/s", "query" => { "q" => "100% a b&c", "flag" => "", "u" => "a=b" } },
      parse.call("/s?q=100%+a%20b%26c&flag&&u=a=b#fragment")
    )
    assert_equal({ "q" => "\uFFFD" }, parse.call("/s?q=%ff")["query"])
    assert_equal({ "a" => "1" }, parse.call("/s", url: "https://example.test/s|x?a=1")["query"])
  end

  def test_request_derives_path_from_url_when_path_is_missing
    req = Rutilus::Request.from_h({ url: "https://example.test:8080/a|b?x=1#top" })
    assert_equal "/a|b", req.path
    assert_equal({ "x" => "1" }, req.query)

    assert_equal "/", Rutilus::Request.from_h({ url: "https://example.test" }).path
    assert_equal "/", Rutilus::Request.from_h({}).path
  end

  def test_runner_round_trips_effect_results_through_json
    app = Rutilus::App.new
    app.get("/") do |c|
      batch = c.parallel(a: Rutilus::Effect.kv_get(binding: :CACHE, key: "a"))
      missing = c.kv_get(:CACHE, "nil")
      c.json({ string: batch["a"]["name"], symbol: batch[:a], missing: missing })
    end

    handler = ->(p) { p[:key] == "nil" ? nil : { name: :rutilus } }
    res = Rutilus::TestRunner.new(app, handlers: { kv_get: handler }).get("/")
    assert_equal({ "string" => "rutilus", "symbol" => nil, "missing" => nil }, JSON.parse(res[:body]))
  end

  def test_hello_example_runs_under_test_runner
    path = File.expand_path("../examples/hello/app.rb", __dir__)
    app = Module.new.module_eval(File.read(path), path)
    runner = Rutilus::TestRunner.new(app, handlers: { fetch: ->(_) { { status: 200 } } })

    hello = runner.get("/hello/<b>")
    assert_equal 200, hello[:status]
    assert_includes hello[:body], "<h1>Hello, &lt;b&gt;!</h1>"

    parallel = runner.get("/effect/parallel")
    assert_equal 200, parallel[:status]
    assert_equal 200, JSON.parse(parallel[:body])["home_status"]
  end

  def test_nested_sub_app_mounts_inherit_outer_views
    leaf = Rutilus::App.new
    leaf.get("/page") { |c| c.erb(:shared, locals: { label: "leaf" }) }

    middle = Rutilus::App.new
    middle.route("/inner", leaf)

    outer = Rutilus::App.new(views: { "shared" => "<p><%= label %></p>" })
    outer.route("/outer", middle)

    res = Rutilus::TestRunner.new(outer).get("/outer/inner/page")
    assert_equal 200, res[:status]
    assert_equal "<p>leaf</p>", res[:body]
  end

  def test_request_parses_scheme_relative_urls_and_preserves_explicit_paths
    scheme_relative = Rutilus::Request.from_h(url: "//cdn.example.com/posts?x=1")
    assert_equal "/posts", scheme_relative.path
    assert_equal "1", scheme_relative.query_param("x")

    explicit_double_slash = Rutilus::Request.from_h(path: "//raw/path")
    assert_equal "//raw/path", explicit_double_slash.path
  end

  # Middleware that records its label before continuing.
  def trace(log, label)
    lambda do |_c, nxt|
      log << label
      nxt.call
    end
  end

  def test_middleware_scoped_by_path_and_method
    log = []
    app = Rutilus::App.new
    app.use(&trace(log, :all))
    app.use("/admin/*", &trace(log, :admin))
    app.use("/api/*", method: :post, &trace(log, :api_post))
    app.use(method: %i[post put], &trace(log, :writes))
    app.use("/users/:id", &trace(log, :user))
    app.get("/*path") { |c| c.text("ok") }
    app.post("/*path") { |c| c.text("ok") }

    runner = Rutilus::TestRunner.new(app)
    seen = lambda do |verb, path|
      log.clear
      runner.request(verb, path)
      log.dup
    end

    ["/admin", "/admin/", "/admin/users", "/%61dmin/users"].each do |path|
      assert_equal %i[all admin], seen.call("GET", path), path
    end
    assert_equal %i[all], seen.call("GET", "/api/x")
    assert_equal %i[all api_post writes], seen.call("POST", "/api/x")
    assert_equal %i[all writes], seen.call("POST", "/other")
    assert_equal %i[all user], seen.call("GET", "/users/42")
  end

  def test_get_scoped_middleware_covers_head
    app = Rutilus::App.new
    app.use(method: :get) { |c, _nxt| c.text("Forbidden", status: 403) }
    app.get("/private") { |c| c.text("secret") }

    assert_equal 403, Rutilus::TestRunner.new(app).head("/private")[:status]
  end

  def test_use_rejects_invalid_arguments
    app = Rutilus::App.new

    assert_raises(ArgumentError) { app.use("/x") }
    assert_raises(ArgumentError) { app.use(method: []) { nil } }
    assert_raises(ArgumentError) { app.use("/*rest/x") { nil } }
  end

  def test_sub_app_scoped_middleware_uses_relative_paths_when_nested
    log = []
    leaf = Rutilus::App.new
    leaf.use("/admin/*") do |c, nxt|
      log << c.req.path
      nxt.call
    end
    leaf.get("/") { |c| c.text("root") }
    leaf.get("/admin/users") { |c| c.text("users") }

    middle = Rutilus::App.new
    middle.use("/leaf/*", &trace(log, :middle))
    middle.route("/leaf", leaf)

    app = Rutilus::App.new
    app.use("/t/:tenant/v1/*", &trace(log, :full))
    app.route("/t/:tenant/v1/", middle)

    runner = Rutilus::TestRunner.new(app)
    assert_equal "users", runner.get("/t/acme/v1/leaf/admin/users")[:body]
    assert_equal [:full, :middle, "/t/acme/v1/leaf/admin/users"], log

    log.clear
    assert_equal "root", runner.get("/t/acme/v1/leaf")[:body]
    assert_equal %i[full middle], log
  end

  def test_method_not_allowed_with_allow_header_and_middleware
    app = Rutilus::App.new
    app.use(&Rutilus::Middleware.secure_headers)
    app.get("/posts") { |c| c.text("list") }
    app.post("/posts") { |c| c.text("create") }
    app.post("/submit") { |c| c.text("sent") }

    runner = Rutilus::TestRunner.new(app)
    res = runner.delete("/posts")
    assert_equal 405, res[:status]
    assert_equal "Method Not Allowed", res[:body]
    assert_equal "GET, HEAD, POST", res[:headers]["allow"]
    assert_equal "nosniff", res[:headers]["x-content-type-options"]

    head = runner.head("/submit")
    assert_equal 405, head[:status]
    assert_equal "POST", head[:headers]["allow"]
    assert_equal "", head[:body]

    assert_equal 200, runner.head("/posts")[:status]
    assert_equal 404, runner.delete("/missing")[:status]
  end

  def test_method_not_allowed_hook_signatures
    hooks = [
      proc { |c| c.text("custom", status: 405) },
      proc { |c, allowed| c.text("custom #{allowed.join}", status: 405) },
      ->(c) { c.text("custom", status: 405) },
      ->(c, _allowed) { c.text("custom", status: 405) }
    ]

    hooks.each do |hook|
      app = Rutilus::App.new
      app.post("/x") { "ok" }
      app.method_not_allowed(&hook)

      res = Rutilus::TestRunner.new(app).get("/x")
      assert_equal 405, res[:status]
      assert_includes res[:body], "custom"
      assert_equal "POST", res[:headers]["allow"]
    end
  end

  def test_halt_still_runs_outer_middleware
    order = []
    reached = false
    app = Rutilus::App.new
    app.use(&Rutilus::Middleware.secure_headers)
    app.use do |c, nxt|
      res = nxt.call
      order << res.status
      res
    end
    app.use("/guarded") { |c, _nxt| c.halt("Nope", status: 401, headers: { "x-reason" => "auth" }) }
    app.get("/guarded") { reached = true }
    app.get("/handler") do |c|
      c.kv_get(:CACHE, "k")
      begin
        c.halt(c.json({ stop: true }, status: 418))
      rescue StandardError
        reached = true
      end
      reached = true
    end

    runner = Rutilus::TestRunner.new(app, handlers: { kv_get: ->(_) { "v" } })

    guarded = runner.get("/guarded")
    assert_equal 401, guarded[:status]
    assert_equal "Nope", guarded[:body]
    assert_equal "auth", guarded[:headers]["x-reason"]
    assert_equal "DENY", guarded[:headers]["x-frame-options"]

    handled = runner.get("/handler")
    assert_equal 418, handled[:status]
    assert_equal '{"stop":true}', handled[:body]
    assert_equal "nosniff", handled[:headers]["x-content-type-options"]

    assert_equal [401, 418], order
    refute reached
    assert_equal 0, app.active_fibers_count
  end

  def test_halt_in_sub_app_and_hooks
    sub = Rutilus::App.new
    sub.get("/stop") { |c| c.halt("stopped", status: 202) }
    sub.get("/boom") { raise "kaboom" }

    app = Rutilus::App.new
    app.use { |_c, nxt| nxt.call.with_header("x-outer", "1") }
    app.on_error { |_err, c| c.halt("from error handler", status: 503) }
    app.not_found { |c| c.halt("gone", status: 410) }
    app.route("/sub", sub)

    runner = Rutilus::TestRunner.new(app)
    { "/sub/stop" => 202, "/sub/boom" => 503, "/none" => 410 }.each do |path, status|
      res = runner.get(path)
      assert_equal status, res[:status], path
      assert_equal "1", res[:headers]["x-outer"], path
    end
    assert_equal 0, app.active_fibers_count
  end

  def test_mounted_scoped_middleware_normalizes_relative_request_paths
    sub = Rutilus::App.new
    sub.use("/private/*") { |c, _nxt| c.text("denied", status: 403) }
    sub.get("/private/test") { |c| c.text("secret") }

    app = Rutilus::App.new
    app.route("/api", sub)

    step = app.start({ method: "GET", path: "api/private/test" })
    assert_equal 403, step[:status]
    assert_equal "denied", step[:body]
  end

  def test_halted_custom_method_not_allowed_preserves_allow_header
    app = Rutilus::App.new
    app.post("/items") { |c| c.text("created", status: 201) }
    app.method_not_allowed { |c, _allowed| c.halt("custom", status: 405) }

    res = Rutilus::TestRunner.new(app).get("/items")
    assert_equal 405, res[:status]
    assert_equal "custom", res[:body]
    assert_equal "POST", res[:headers]["allow"]
  end

  def test_routes_include_mounted_sub_apps
    sub = Rutilus::App.new
    sub.get("/") { "index" }
    sub.post("/:id") { "update" }

    app = Rutilus::App.new
    app.all("/ping") { "pong" }
    app.route("/posts", sub)

    assert_equal(
      [
        { method: "ALL", pattern: "/ping" },
        { method: "GET", pattern: "/posts" },
        { method: "POST", pattern: "/posts/:id" }
      ],
      app.routes
    )
  end
end
