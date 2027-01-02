# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "tmpdir"
require "fileutils"

class PrerendererTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    @public = File.join(@dir, "public")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def build_app
    app = Rutilus::App.new
    yield app
    app
  end

  def effects(**options)
    Rutilus::LocalEffects.new(storage_dir: nil, **options)
  end

  def prerender(app, effects: self.effects, **options)
    Rutilus::Prerenderer.new(app, effects: effects, output_dir: @public, **options).run
  end

  def page_app(*paths)
    build_app do |app|
      app.get("/") { |c| c.html("home") }
      app.get("/*rest") { |c| c.html("page #{c.req.path}") }
      app.prerender(*paths)
    end
  end

  def read(file)
    File.read(File.join(@public, file))
  end

  def output_files
    Dir.glob("**/*", File::FNM_DOTMATCH, base: @public).select { |f| File.file?(File.join(@public, f)) }.sort
  end

  def test_static_block_and_mounted_paths
    docs = build_app do |app|
      app.get("/") { |c| c.html("docs") }
      app.get("/:slug") { |c| c.html("doc #{c.req.param(:slug)}") }
      app.prerender("/") { %w[/intro /effects] }
    end
    app = build_app do |root|
      root.get("/") { |c| c.html("home") }
      root.get("/about") { |c| c.html("about") }
      root.prerender "/", "/about", "/about/"
      root.route("/docs", docs)
    end

    assert app.prerender?
    assert_equal %w[/ /about /docs /docs/intro /docs/effects], app.resolve_prerender_paths
    result = prerender(app)

    assert_equal %w[about/index.html docs/effects/index.html docs/index.html docs/intro/index.html index.html],
                 output_files
    assert_equal "doc intro", read("docs/intro/index.html")
    assert_equal({ route: "/", file: "index.html", bytes: 4, effects: 0, ops: {} }, result.files.first)
    assert_operator result.duration_ms, :>=, 0
  end

  def test_nested_mounts_accumulate_prefixes
    leaf = build_app { |app| app.prerender "/", "/x" }
    middle = build_app { |app| app.route("b", leaf) }
    top = build_app { |app| app.route("/a/", middle) }

    assert_equal %w[/a/b /a/b/x], top.resolve_prerender_paths
    refute build_app { nil }.prerender?
  end

  def test_declaration_rejects_patterns_and_bad_values
    app = Rutilus::App.new

    assert_raises(ArgumentError) { app.prerender }
    assert_raises(ArgumentError) { app.prerender "about" }
    assert_raises(ArgumentError) { app.prerender "/docs/:slug" }
    assert_raises(ArgumentError) { app.prerender "/files/*path" }
    app.prerender { nil }
    assert_raises(Rutilus::PrerenderError) { prerender(app) }
  end

  def test_block_receives_the_read_only_executor
    app = build_app do |a|
      a.get("/posts/:slug") { |c| c.html(c.req.param(:slug)) }
      a.prerender do |fx|
        fx.call(Rutilus::Effect.kv_get(binding: :KV, key: "slugs", format: :json)).map { |s| "/posts/#{s}" }
      end
    end

    prerender(app, effects: effects(kv: { KV: { "slugs" => %w[a b] } }))
    assert_equal %w[posts/a/index.html posts/b/index.html], output_files
  end

  def test_block_writes_are_rejected_even_when_rescued
    app = build_app do |a|
      a.prerender do |fx|
        begin
          fx.call(Rutilus::Effect.kv_put(binding: :KV, key: "k", value: "v"))
        rescue Rutilus::PrerenderError
          nil
        end
        []
      end
    end

    error = assert_raises(Rutilus::PrerenderError) { prerender(app) }
    assert_equal "kv_put", error.op
  end

  def test_url_to_file_mapping
    prerender(page_app("/", "/about", "/docs/intro/", "/sitemap.xml", "/feed.json", "/404.html",
                       "/releases/1.2", "/.well-known/security.txt", "/a%20b", "/caf\u00e9"))

    assert_equal [".well-known/security.txt", "404.html", "a b/index.html", "about/index.html",
                  "caf\u00e9/index.html", "docs/intro/index.html", "feed.json", "index.html",
                  "releases/1.2/index.html", "sitemap.xml"], output_files
    assert_equal "page /a%20b", read("a b/index.html")
  end

  def test_read_only_effects_are_allowed_and_summarized
    app = build_app do |a|
      a.get("/") do |c|
        c.kv_get(:KV, "k")
        c.r2_get(:B, "f")
        c.d1_all(:DB, "-- list\n/* all */ SELECT * FROM t WHERE x = 'DELETE; DROP'")
        c.parallel([Rutilus::Effect.kv_get(binding: :KV, key: "k"),
                    Rutilus::Effect.fetch(url: "https://example.test/", method: "head")])
        c.fetch("https://example.test/")
        c.text("ok")
      end
      a.prerender "/"
    end
    handlers = { fetch: ->(_) { { "status" => 200, "body" => "" } } }

    result = prerender(app, effects: effects(d1: { DB: { /SELECT/ => [] } }), handlers: handlers)

    assert_equal 6, result.files.first[:effects]
    assert_equal({ "kv_get" => 2, "r2_get" => 1, "d1_all" => 1, "fetch" => 2 }, result.files.first[:ops])
  end

  def test_allow_network_lets_get_fetch_through
    app = build_app do |a|
      a.get("/") { |c| c.text(c.fetch("https://example.test/")["body"]) }
      a.prerender "/"
    end
    fetcher = ->(_) { { "status" => 200, "body" => "remote" } }

    assert_raises(Rutilus::PrerenderError) { prerender(app, effects: effects(fetcher: fetcher)) }
    prerender(app, effects: effects(fetcher: fetcher), allow_network: true)
    assert_equal "remote", read("index.html")
  end

  def test_writes_and_unsafe_effects_are_rejected_before_anything_runs
    fx = Rutilus::Effect
    sql = lambda do |statement|
      fx.d1_all(binding: :DB, sql: statement)
    end
    rejected = [
      fx.d1_run(binding: :DB, sql: "SELECT 1"),
      fx.kv_put(binding: :KV, key: "k", value: "v"),
      fx.new(op: "kv_delete", payload: { binding: "KV", key: "k" }),
      fx.r2_put(binding: :B, key: "k", value: "v"),
      fx.new(op: "r2_delete", payload: { binding: "B", key: "k" }),
      fx.new(op: "queue_send", payload: {}),
      fx.fetch(url: "https://example.test/", method: "post"),
      fx.fetch(url: "https://example.test/"),
      fx.d1_first(binding: :DB, sql: "  -- x\n /* y */ DELETE FROM t"),
      sql.call("insert into t values (1)"),
      sql.call("UPDATE t SET a = 1"),
      sql.call("DROP TABLE t"),
      sql.call("ALTER TABLE t ADD b"),
      sql.call("CREATE TABLE t (a)"),
      sql.call("REPLACE INTO t VALUES (1)"),
      sql.call("ATTACH 'x' AS y"),
      sql.call("DETACH y"),
      sql.call("VACUUM"),
      sql.call("PRAGMA user_version = 2"),
      sql.call("PRAGMA journal_mode(WAL)"),
      sql.call("SELECT ''; DELETE FROM t"),
      sql.call("WITH x AS (SELECT 1) DELETE FROM t"),
      fx.parallel({ a: fx.parallel([fx.kv_put(binding: :KV, key: "k", value: "v")]) })
    ]

    rejected.each do |effect|
      executed = []
      spy = Object.new
      spy.define_singleton_method(:call) { |step| executed << step }
      app = build_app do |a|
        a.get("/x") do |c|
          c.parallel([fx.kv_get(binding: :KV, key: "k"), effect])
          c.text("ok")
        end
        a.prerender "/x"
      end

      error = assert_raises(Rutilus::PrerenderError, effect.to_h.inspect) { prerender(app, effects: spy) }
      assert_equal "/x", error.path
      assert_includes error.message, "'#{error.op}'"
      assert_empty executed
      refute Dir.exist?(@public)
    end
  end

  def test_read_statements_are_accepted
    statements = ["select 1", "(SELECT 1)", "VALUES (1)", "EXPLAIN QUERY PLAN SELECT 1", "PRAGMA table_info(t)",
                  "WITH x AS (SELECT replace('a', 'a', 'b')) SELECT * FROM x", "SELECT 1;"]
    app = build_app do |a|
      a.get("/") do |c|
        statements.each { |statement| c.d1_all(:DB, statement) }
        c.text("ok")
      end
      a.prerender "/"
    end

    assert_equal statements.size, prerender(app, effects: effects(d1: { DB: { // => [] } })).files.first[:effects]
  end

  def test_non_200_and_r2_stream_responses_are_rejected
    handlers = {
      404 => ->(c) { c.not_found },
      302 => ->(c) { c.redirect("/elsewhere") },
      500 => ->(_) { raise "boom" }
    }
    handlers.each do |status, handler|
      app = build_app do |a|
        a.get("/") { |c| c.text("fine") }
        a.get("/bad", &handler)
        a.prerender "/", "/bad"
      end

      error = nil
      capture_io { error = assert_raises(Rutilus::PrerenderError) { prerender(app) } }
      assert_equal [status, "/bad"], [error.status, error.path]
      refute Dir.exist?(@public), "nothing may be written when a page fails"
    end

    stream = build_app do |a|
      a.get("/") { |c| c.r2_stream(:B, "k") }
      a.prerender "/"
    end
    error = assert_raises(Rutilus::PrerenderError) { prerender(stream, effects: effects(r2: { B: { "k" => "v" } })) }
    assert_equal "r2_stream", error.op
  end

  def test_executor_failures_include_the_cause
    app = build_app do |a|
      a.get("/") { |c| c.text(c.d1_first(:DB, "SELECT 1").to_s) }
      a.prerender "/"
    end

    error = assert_raises(Rutilus::PrerenderError) { prerender(app) }
    assert_includes error.message, "No local D1 database"
  end

  def test_unsafe_paths_are_rejected
    ["/../x", "/a/../b", "/%2e%2e/x", "/a%2Fb", "/a\\b", "/a%5Cb", "/a\0b", "/a%00b", "/a?q=1", "/a#f", "/a%3F",
     "//a", "/./a"].each do |path|
      assert_raises(Rutilus::PrerenderError, path.inspect) { prerender(page_app(path)) }
    end
    refute Dir.exist?(@public)
  end

  def test_conflicting_output_files_are_rejected
    assert_raises(Rutilus::PrerenderError) { prerender(page_app("/about", "/about/index.html")) }
    assert_raises(Rutilus::PrerenderError) { prerender(page_app("/a.html", "/a.html/b")) }
  end

  def test_symlinks_cannot_redirect_writes
    outside = File.join(@dir, "outside")
    Dir.mkdir(outside)
    File.write(File.join(outside, "index.html"), "precious")
    Dir.mkdir(@public)
    File.symlink(outside, File.join(@public, "about"))
    File.symlink(File.join(outside, "index.html"), File.join(@public, "index.html"))

    ["/about", "/about/deeper", "/"].each do |path|
      error = assert_raises(Rutilus::PrerenderError) { prerender(page_app(path), overwrite: true) }
      assert_includes error.message, "symlink"
    end
    assert_equal ["index.html"], Dir.children(outside)
    assert_equal "precious", File.read(File.join(outside, "index.html"))
  end

  def test_manifest_updates_and_prunes_only_owned_files
    Dir.mkdir(@public)
    File.write(File.join(@public, "robots.txt"), "hand made")
    prerender(page_app("/", "/docs/old"))
    manifest = JSON.parse(File.read(File.join(@dir, ".rutilus", "prerender-manifest.json")))
    assert_equal %w[docs/old/index.html index.html], manifest["outputs"]["../public"].keys

    app = build_app do |a|
      a.get("/") { |c| c.html("home v2") }
      a.prerender "/"
    end
    result = prerender(app)

    assert_equal ["docs/old/index.html"], result.removed
    assert_equal %w[index.html robots.txt], output_files
    assert_equal "home v2", read("index.html")
    refute Dir.exist?(File.join(@public, "docs"))
    assert_equal "hand made", read("robots.txt")
  end

  def test_unowned_and_edited_files_are_protected
    Dir.mkdir(@public)
    File.write(File.join(@public, "index.html"), "mine")

    error = assert_raises(Rutilus::PrerenderError) { prerender(page_app("/new", "/")) }
    assert_includes error.message, "--overwrite"
    assert_equal ["index.html"], output_files

    prerender(page_app("/", "/gone"), overwrite: true)
    File.write(File.join(@public, "index.html"), "edited")
    File.write(File.join(@public, "gone", "index.html"), "edited")

    assert_raises(Rutilus::PrerenderError) { prerender(page_app("/")) }
    result = prerender(page_app("/other"))
    assert_equal ["gone/index.html", "index.html"], result.kept
    assert_empty result.removed
    assert_equal "edited", read("index.html")
  end

  def test_other_output_directories_do_not_share_ownership
    prerender(page_app("/"))
    other = File.join(@dir, "dist")
    Dir.mkdir(other)
    File.write(File.join(other, "index.html"), "home")

    assert_raises(Rutilus::PrerenderError) do
      Rutilus::Prerenderer.new(page_app("/"), effects: effects, output_dir: other).run
    end
  end

  def test_corrupt_manifest_and_tampered_entries_are_safe
    manifest = File.join(@dir, ".rutilus", "prerender-manifest.json")
    FileUtils.mkdir_p(File.dirname(manifest))
    File.write(manifest, "{")
    assert_raises(Rutilus::PrerenderError) { prerender(page_app("/")) }

    victim = File.join(@dir, "victim")
    File.write(victim, "keep")
    digest = Digest::SHA256.hexdigest("keep")
    File.write(manifest, JSON.generate(version: 1, outputs: { "../public" => { "../victim" => [digest] } }))
    prerender(page_app("/"))
    assert_equal "keep", File.read(victim)
  end
end
