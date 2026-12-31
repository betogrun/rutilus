# frozen_string_literal: true

require_relative "test_helper"

class AppTest < Minitest::Test
  def test_basic_routes_and_json_response
    app = Rutilus::App.new
    app.get("/") { |c| c.text("Hello Rutilus") }
    app.get("/games/:slug") { |c| c.json({ slug: c.req.param(:slug), tab: c.req.query_param(:tab) }) }

    runner = Rutilus::TestRunner.new(app)

    root = runner.get("/")
    assert_equal "response", root[:type]
    assert_equal 200, root[:status]
    assert_equal "Hello Rutilus", root[:body]
    assert_equal "text/plain; charset=utf-8", root[:headers]["content-type"]

    game = runner.get("/games/mat3td", url: "https://rutilus.dev/games/mat3td?tab=health")
    assert_equal 200, game[:status]
    assert_equal({ "slug" => "mat3td", "tab" => "health" }, JSON.parse(game[:body]))
  end

  def test_onion_middleware_and_context_store
    app = Rutilus::App.new
    order = []

    app.use do |c, nxt|
      order << :before_auth
      c.set(:user, c.req.header("cf-access-authenticated-user-email") || "anonymous")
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
    res = runner.get("/me", headers: { "Cf-Access-Authenticated-User-Email" => "alberto@whiskersanvil.com" })

    assert_equal 200, res[:status]
    assert_equal "hello alberto@whiskersanvil.com", res[:body]
    assert_equal "Rutilus", res[:headers]["x-powered-by"]
    assert_equal %i[before_auth before_inner handler after_inner after_auth], order
  end

  def test_sans_io_fiber_effects_d1_kv_and_fetch
    app = Rutilus::App.new

    app.get("/games/:slug") do |c|
      slug = c.req.param(:slug)
      game = c.d1_first(:DB, "SELECT * FROM games WHERE slug = ?", [slug])
      cached_ci = c.kv_get(:CACHE, "ci:#{slug}", format: :json)
      c.json({ game: game, ci: cached_ci })
    end

    runner = Rutilus::TestRunner.new(
      app,
      handlers: {
        d1_first: ->(p) { { "slug" => p[:params].first, "name" => "Mat3 TD" } },
        kv_get: ->(p) { { "key" => p[:key], "status" => "passing" } }
      }
    )

    res = runner.get("/games/mat3td")
    assert_equal 200, res[:status]

    parsed = JSON.parse(res[:body])
    assert_equal "Mat3 TD", parsed.dig("game", "name")
    assert_equal "passing", parsed.dig("ci", "status")
    assert_equal %w[d1_first kv_get], runner.effects.map { |e| e[:op] }
  end

  def test_parallel_effects
    app = Rutilus::App.new

    app.get("/dashboard") do |c|
      results = c.parallel(
        ci: Rutilus::Effect.fetch(url: "https://api.github.com/repos/whiskersanvil/mat3td"),
        metrics: Rutilus::Effect.r2_get(binding: :ARTIFACTS, key: "games/mat3td/health/metrics.json")
      )
      c.json(results)
    end

    runner = Rutilus::TestRunner.new(
      app,
      handlers: {
        fetch: ->(p) { { "status" => 200, "url" => p[:url] } },
        r2_get: ->(p) { { "key" => p[:key], "hotspots" => 3 } }
      }
    )

    res = runner.get("/dashboard")
    assert_equal 200, res[:status]
    parsed = JSON.parse(res[:body])
    assert_equal 200, parsed.dig("ci", "status")
    assert_equal 3, parsed.dig("metrics", "hotspots")
    assert_equal ["parallel"], runner.effects.map { |e| e[:op] }
  end

  def test_zero_copy_r2_stream_directive
    app = Rutilus::App.new

    app.get("/games/:slug/health/*path") do |c|
      slug = c.req.param(:slug)
      path = c.req.param(:path)
      path = "index.html" if path.empty?

      c.r2_stream(:ARTIFACTS, "games/#{slug}/health/#{path}", headers: { "cache-control" => "private, max-age=60" })
    end

    runner = Rutilus::TestRunner.new(app)
    res = runner.get("/games/mat3td/health/")

    assert_equal "r2_stream", res[:type]
    assert_equal "ARTIFACTS", res[:binding]
    assert_equal "games/mat3td/health/index.html", res[:key]
    assert_equal 200, res[:status]
    assert_equal "private, max-age=60", res[:headers]["cache-control"]
  end

  def test_sub_app_mounting_and_error_handling
    sub = Rutilus::App.new
    sub.get("/") { |c| c.text("games index") }
    sub.get("/boom") { |_c| raise "kaboom" }

    app = Rutilus::App.new
    app.route("/games", sub)
    app.not_found { |c| c.json({ error: "missing", path: c.req.path }, status: 404) }
    app.on_error { |err, c| c.json({ error: err.message }, status: 500) }

    runner = Rutilus::TestRunner.new(app)

    assert_equal "games index", runner.get("/games")[:body]

    missing = runner.get("/unknown")
    assert_equal 404, missing[:status]
    assert_equal "/unknown", JSON.parse(missing[:body])["path"]

    boom = runner.get("/games/boom")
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
