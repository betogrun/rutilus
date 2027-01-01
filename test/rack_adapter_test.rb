# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "stringio"
require "tmpdir"

class RackAdapterTest < Minitest::Test
  def adapter(effects: Rutilus::LocalEffects.new(storage_dir: nil), **options, &routes)
    app = Rutilus::App.new
    routes&.call(app)
    Rutilus::RackAdapter.new(app, effects: effects, **options)
  end

  def env(method, target, body: nil, headers: {})
    path, _, query = target.partition("?")
    {
      "REQUEST_METHOD" => method, "PATH_INFO" => path, "QUERY_STRING" => query, "SCRIPT_NAME" => "",
      "SERVER_NAME" => "localhost", "SERVER_PORT" => "3000", "rack.url_scheme" => "http",
      "rack.input" => StringIO.new(body.to_s.b), "rack.errors" => StringIO.new
    }.merge(headers)
  end

  def request(rack, method, target, **options)
    status, headers, body = rack.call(env(method, target, **options))
    text = +"".b
    body.each { |chunk| text << chunk.b }
    body.close if body.respond_to?(:close)
    [status, headers, text.force_encoding(Encoding::UTF_8)]
  end

  def test_converts_the_request
    rack = adapter do |app|
      app.post("/items/:id") do |c|
        c.json([c.req.url, c.req.param(:id), c.req.query_param(:q), c.req.header("x-a"),
                c.req.form_param(:name), c.req.cookie(:sid)])
      end
    end

    status, headers, body = request(
      rack, "POST", "/items/7?q=z", body: "name=Ol%C3%A1",
      headers: { "HTTP_X_A" => "1", "HTTP_COOKIE" => "sid=abc", "CONTENT_TYPE" => "application/x-www-form-urlencoded" }
    )

    assert_equal 200, status
    assert_equal body.bytesize.to_s, headers["content-length"]
    assert_equal ["http://localhost:3000/items/7?q=z", "7", "z", "1", "Olá", "abc"], JSON.parse(body)
  end

  def test_head_has_no_body
    rack = adapter { |app| app.get("/") { |c| c.text("hi", headers: { "x-a" => "b" }) } }
    status, headers, body = request(rack, "HEAD", "/")

    assert_equal [200, "b", ""], [status, headers["x-a"], body]
    refute headers.key?("content-length")
  end

  def test_errors_not_found_and_method_not_allowed_match_the_app
    rack = adapter do |app|
      app.get("/boom") { |_c| raise "boom" }
      app.on_error { |error, c| c.text("handled #{error.message}", status: 500) }
      app.not_found { |c| c.text("custom", status: 404) }
    end

    assert_equal [500, "handled boom"], request(rack, "GET", "/boom").values_at(0, 2)
    assert_equal [404, "custom"], request(rack, "GET", "/nope").values_at(0, 2)
    status, headers, = request(rack, "DELETE", "/boom")
    assert_equal [405, "GET, HEAD"], [status, headers["allow"]]
  end

  def test_passes_set_cookie_through
    rack = adapter { |app| app.get("/") { |c| c.text("x", headers: { "Set-Cookie" => "a=1; Path=/" }) } }

    assert_equal "a=1; Path=/", request(rack, "GET", "/")[1]["set-cookie"]
  end

  def test_keeps_repeated_set_cookie_as_an_array
    app = Object.new
    def app.start_json(_)
      JSON.generate(type: "response", status: 200, headers: { "set-cookie" => %w[a=1 b=2] }, body: "")
    end
    rack = Rutilus::RackAdapter.new(app, effects: Rutilus::LocalEffects.new(storage_dir: nil))

    assert_equal %w[a=1 b=2], request(rack, "GET", "/")[1]["set-cookie"]
  end

  def test_erb_and_portable_aliases
    effects = Rutilus::LocalEffects.new(storage_dir: nil, d1: { DB: { "SELECT" => [{ n: 1 }] } })
    rack = adapter(effects: effects) do |app|
      app.get("/erb") { |c| c.erb(inline: "<p><%= v %></p>", locals: { v: "<" }) }
      app.get("/all") do |c|
        c.storage_put(:F, "k", "body", content_type: "text/plain")
        c.kv_put(:KV, "k", "v")
        before = [
          c.db_all(:DB, "SELECT"), c.db_first(:DB, "SELECT"), c.db_run(:DB, "SELECT")["success"],
          c.storage_get(:F, "k"), c.kv_get(:KV, "k")
        ]
        c.json(before)
      end
    end

    assert_equal "<p>&lt;</p>", request(rack, "GET", "/erb")[2]
    expected = [[{ "n" => 1 }], { "n" => 1 }, true, "body", "v"]
    assert_equal expected, JSON.parse(request(rack, "GET", "/all")[2])
  end

  def test_storage_stream_serves_the_object_or_404
    effects = Rutilus::LocalEffects.new(
      storage_dir: nil, r2: { F: { "a" => { body: "\xFF\x00".b, http_metadata: { content_type: "image/png" } } } }
    )
    rack = adapter(effects: effects) do |app|
      app.get("/:key") { |c| c.storage_stream(:F, c.req.param(:key), headers: { "x-a" => "1" }) }
    end

    status, headers, body = request(rack, "GET", "/a")
    assert_equal [200, "image/png", "2", "1"], [status, headers["content-type"], headers["content-length"], headers["x-a"]]
    assert_match(/\A"\h{32}"\z/, headers["etag"])
    assert_equal "\xFF\x00".b, body.b

    status, headers, body = request(rack, "HEAD", "/a")
    assert_equal [200, "2", ""], [status, headers["content-length"], body]
    assert_equal [404, "Not Found"], request(rack, "GET", "/zzz").values_at(0, 2)
  end

  def test_context_exposes_only_effects_the_worker_implements
    context = Rutilus::Context.new(nil)

    %i[kv_delete kv_list r2_delete r2_head r2_list storage_delete storage_head storage_list].each do |name|
      refute_respond_to context, name
    end
  end

  def test_storage_stream_rejects_unsafe_metadata_and_closes_the_io
    ["text/plain\r\nx-evil: 1", "text/\nplain", "text/\0plain", "text/\x01plain"].each do |content_type|
      io = StringIO.new("data")
      object = Rutilus::LocalEffects::StoredObject.new(
        io: io, size: 4, etag: "abc", http_metadata: { "contentType" => content_type }
      )
      effects = Rutilus::LocalEffects.new(storage_dir: nil)
      effects.define_singleton_method(:r2_stream) { |*| object }
      rack = adapter(effects: effects) { |app| app.get("/") { |c| c.storage_stream(:F, "k") } }

      %w[GET HEAD].each do |method|
        io = StringIO.new("data")
        object = object.with(io: io)
        status, headers, = request(rack, method, "/")

        assert_equal 500, status, content_type.inspect
        assert_equal "text/plain; charset=utf-8", headers["content-type"]
        assert io.closed?, "IO left open"
      end
    end
  end

  def test_effect_limit_returns_500_and_releases_the_fiber
    app = Rutilus::App.new
    app.get("/") { |c| loop { c.kv_get(:KV, "k") } }
    rack = Rutilus::RackAdapter.new(app, effects: Rutilus::LocalEffects.new(storage_dir: nil), max_effects: 3)
    environment = env("GET", "/")

    assert_equal 500, rack.call(environment).first
    assert_includes environment["rack.errors"].string, "Effect limit exceeded"
    assert_equal 0, app.active_fibers_count
  end

  def test_failing_handler_returns_500_and_releases_the_fiber
    app = Rutilus::App.new
    app.get("/") { |c| c.text(c.kv_get(:KV, "k")) }
    rack = Rutilus::RackAdapter.new(app, handlers: { kv_get: ->(_) { raise "down" } },
                                         effects: Rutilus::LocalEffects.new(storage_dir: nil))

    assert_equal 500, request(rack, "GET", "/").first
    assert_equal 0, app.active_fibers_count
  end

  def test_rejects_large_bodies
    rack = adapter(max_body_bytes: 4) { |app| app.post("/") { |c| c.text(c.req.body) } }

    assert_equal 200, request(rack, "POST", "/", body: "1234").first
    assert_equal 413, request(rack, "POST", "/", body: "12345").first
  end

  def test_serves_public_files_without_traversal
    Dir.mktmpdir do |dir|
      public_dir = File.join(dir, "public")
      Dir.mkdir(public_dir)
      File.write(File.join(public_dir, "index.html"), "<h1>home</h1>")
      File.write(File.join(public_dir, "app.css"), "body{}")
      File.write(File.join(dir, "secret.txt"), "secret")
      File.symlink(File.join(dir, "secret.txt"), File.join(public_dir, "link.txt"))
      rack = adapter(public_dir: public_dir) { |app| app.post("/app.css") { |c| c.text("routed") } }

      status, headers, body = request(rack, "GET", "/app.css")
      assert_equal [200, "text/css; charset=utf-8", "6", "body{}"],
                   [status, headers["content-type"], headers["content-length"], body]
      assert_equal "<h1>home</h1>", request(rack, "GET", "/")[2]
      assert_equal "", request(rack, "HEAD", "/app.css")[2]
      assert_equal "routed", request(rack, "POST", "/app.css")[2]

      %w[/../secret.txt /%2e%2e/secret.txt /..%2fsecret.txt /%2e%2e%2fsecret.txt /link.txt /%00 /%ff].each do |path|
        status, _, body = request(rack, "GET", path)
        assert_equal 404, status, path
        refute_includes body, "secret"
      end
    end
  end
end
