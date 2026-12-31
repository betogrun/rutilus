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
end
