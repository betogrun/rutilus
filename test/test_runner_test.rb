# frozen_string_literal: true

require_relative "test_helper"

class TestRunnerTest < Minitest::Test
  include Rutilus::TestAssertions

  # Build a runner around a single GET "/" route.
  def runner_for(**options, &handler)
    app = Rutilus::App.new
    app.get("/", &handler)
    Rutilus::TestRunner.new(app, **options)
  end

  def json_for(**options, &handler)
    JSON.parse(runner_for(**options, &handler).get("/")[:body])
  end

  # Effects that Rutilus::Context has no helper for.
  def raw_effect(op, binding, key)
    Rutilus::Effect.new(op: op, payload: { binding: binding.to_s, key: key })
  end

  # --- KV --------------------------------------------------------------------

  def test_kv_reads_text_and_json
    seed = { plain: "hello", "doc" => '{"a":[1]}', "seeded" => { b: :c } }
    result = json_for(kv: { CACHE: seed }) do |c|
      c.json([
        c.kv_get(:CACHE, "plain"),
        c.kv_get(:CACHE, "doc"),
        c.kv_get(:CACHE, "doc", format: :json),
        c.kv_get(:CACHE, "seeded", format: :json),
        c.kv_get(:CACHE, "seeded"),
        c.kv_get(:CACHE, "missing"),
        c.kv_get(:CACHE, "missing", format: :json)
      ])
    end

    assert_equal ["hello", '{"a":[1]}', { "a" => [1] }, { "b" => "c" }, '{"b":"c"}', nil, nil], result
  end

  def test_kv_writes_persist_and_coerce_like_the_worker
    runner = runner_for(kv: { CACHE: { "old" => "x" } }) do |c|
      results = [
        c.kv_put(:CACHE, :new, "value", ttl: 60),
        c.kv_put(:CACHE, "int", 7),
        c.kv_put(:CACHE, "float", 2.0),
        c.kv_put(:CACHE, "nil", nil),
        c.kv_put(:CACHE, "list", [1, nil, "a"]),
        c.kv_put(:CACHE, "hash", { a: 1 }),
        c.perform(raw_effect("kv_delete", :CACHE, "old"))
      ]
      c.json(results)
    end

    assert_equal [true] * 7, JSON.parse(runner.get("/")[:body])
    kv = runner.kv(:CACHE)
    expected = {
      "new" => "value", "int" => "7", "float" => "2", "nil" => "null",
      "list" => "1,,a", "hash" => "[object Object]"
    }
    assert_equal expected, kv.store
    assert kv.key?(:new)
    refute kv.key?("old")
  end

  def test_kv_invalid_json_raises_and_releases_the_fiber
    app = Rutilus::App.new
    app.get("/") { |c| c.json(c.kv_get(:CACHE, "bad", format: :json)) }
    runner = Rutilus::TestRunner.new(app, kv: { CACHE: { "bad" => "nope" } })

    error = assert_raises(Rutilus::Error) { runner.get("/") }
    assert_match(/does not hold valid JSON/, error.message)
    assert_equal 0, app.active_fibers_count
  end

  # --- R2 --------------------------------------------------------------------

  def test_r2_get_put_head_and_delete
    seed = { "a.txt" => "héllo", "b.css" => { body: "p{}", http_metadata: { content_type: "text/css" } } }
    runner = runner_for(r2: { ASSETS: seed }) do |c|
      c.r2_put(:ASSETS, "c.json", "{}", content_type: "application/json")
      c.r2_put(:ASSETS, "d.txt", "d", content_type: "")
      c.json([
        c.r2_get(:ASSETS, "a.txt"),
        c.r2_get(:ASSETS, "missing"),
        c.perform(raw_effect("r2_head", :ASSETS, "a.txt")),
        c.perform(raw_effect("r2_head", :ASSETS, "b.css")),
        c.perform(raw_effect("r2_head", :ASSETS, "missing")),
        c.perform(raw_effect("r2_delete", :ASSETS, "a.txt"))
      ])
    end

    assert_equal(
      [
        "héllo",
        nil,
        { "key" => "a.txt", "size" => 6, "httpMetadata" => {} },
        { "key" => "b.css", "size" => 3, "httpMetadata" => { "contentType" => "text/css" } },
        nil,
        true
      ],
      JSON.parse(runner.get("/")[:body])
    )

    bucket = runner.r2("ASSETS")
    assert_nil bucket.get("a.txt")
    assert_equal "{}", bucket.get("c.json")
    assert_equal({ "contentType" => "application/json" }, bucket.head("c.json")["httpMetadata"])
    assert_empty bucket.head("d.txt")["httpMetadata"]
    assert_equal %w[b.css c.json d.txt], bucket.store.keys
  end

  def test_r2_rejects_a_malformed_seed
    assert_raises(ArgumentError) { Rutilus::TestFakes::R2.new("a" => { content: "x" }) }
  end

  # --- D1 --------------------------------------------------------------------

  def test_d1_pattern_stubs_shape_results_per_op
    stubs = {
      /FROM posts/i => [{ slug: "one" }, { slug: "two" }],
      "SELECT * FROM users WHERE id = ?" => ->(_sql, params) { { id: params.first } },
      "FROM tags" => { name: "ruby" },
      "UPDATE posts" => { "success" => true, "meta" => { "changes" => 3 } }
    }
    runner = runner_for(d1: { DB: stubs }) do |c|
      c.json([
        c.d1_all(:DB, "SELECT * FROM posts"),
        c.d1_first(:DB, "SELECT * FROM posts"),
        c.d1_first(:DB, "SELECT *\n  FROM users\n  WHERE id = ?", [9]),
        c.d1_all(:DB, "SELECT * FROM tags"),
        c.d1_run(:DB, "UPDATE posts SET x = 1"),
        c.d1_run(:DB, "SELECT * FROM posts"),
        c.d1_run(:DB, "DELETE FROM sessions")
      ])
    end

    default_run = { "success" => true, "meta" => { "changes" => 0 } }
    assert_equal(
      [
        [{ "slug" => "one" }, { "slug" => "two" }],
        { "slug" => "one" },
        { "id" => 9 },
        [{ "name" => "ruby" }],
        { "success" => true, "meta" => { "changes" => 3 } },
        default_run,
        default_run
      ],
      JSON.parse(runner.get("/")[:body])
    )
  end

  def test_d1_records_queries_and_exact_match_wins
    stubs = { "FROM posts" => [{ "n" => 1 }], "SELECT * FROM posts" => [{ "n" => 2 }] }
    runner = runner_for(d1: { DB: stubs }) { |c| c.json(c.d1_all(:DB, "SELECT * FROM posts", [:draft])) }

    assert_equal [{ "n" => 2 }], JSON.parse(runner.get("/")[:body])
    assert_equal [{ op: "d1_all", sql: "SELECT * FROM posts", params: ["draft"] }], runner.d1(:DB).queries
  end

  def test_d1_accepts_callables_with_either_signature
    three = ->(op, sql, params) { [{ op: op, sql: sql, params: params }] }
    two = ->(sql, params) { { sql: sql, params: params } }

    result = json_for(d1: { A: three, B: two }) do |c|
      c.json([c.d1_first(:A, "one", [1]), c.d1_first(:B, "two", [2])])
    end

    assert_equal(
      [{ "op" => "d1_first", "sql" => "one", "params" => [1] }, { "sql" => "two", "params" => [2] }],
      result
    )
  end

  def test_d1_preserves_quoted_whitespace_for_stub_matching
    stubs = {
      "SELECT 'a b'" => [{ "v" => 1 }],
      "SELECT 'a  b'" => [{ "v" => 2 }]
    }
    result = json_for(d1: { DB: stubs }) do |c|
      c.json([
        c.d1_first(:DB, "SELECT 'a b'"),
        c.d1_first(:DB, "SELECT 'a  b'"),
        c.d1_first(:DB, "SELECT\n  'a  b'")
      ])
    end

    assert_equal [{ "v" => 1 }, { "v" => 2 }, { "v" => 2 }], result
  end

  def test_d1_unmatched_read_raises
    runner = runner_for(d1: { DB: {} }) { |c| c.json(c.d1_all(:DB, "SELECT 1")) }

    error = assert_raises(Rutilus::Error) { runner.get("/") }
    assert_match(/No D1 stub matches d1_all.*SELECT 1/, error.message)
  end

  def test_fakes_reject_unusable_configuration
    assert_raises(ArgumentError) { Rutilus::TestFakes::D1.new("rows") }
    assert_raises(ArgumentError) { Rutilus::TestFakes::D1.new(posts: []) }
    assert_raises(ArgumentError) { Rutilus::TestFakes::Fetch.new(nil) }
    # Forgetting the binding level must not silently define bindings.
    assert_raises(ArgumentError) { Rutilus::TestRunner.new(Rutilus::App.new, d1: { /posts/ => [] }) }
  end

  # --- Fetch -----------------------------------------------------------------

  def test_fetch_stubs_fill_defaults_and_match_urls
    stubs = {
      "https://api.test/ping" => { body: "pong" },
      %r{/users/\d+} => ->(p) { { status: 201, headers: { "X-Method" => p[:method] }, body: { id: 1 } } },
      "https://api.test/empty" => {}
    }
    result = json_for(fetch: stubs) do |c|
      c.json([
        c.fetch("https://api.test/ping"),
        c.fetch("https://api.test/users/4", method: :post),
        c.fetch("https://api.test/empty")
      ])
    end

    assert_equal(
      [
        { "status" => 200, "headers" => {}, "body" => "pong" },
        { "status" => 201, "headers" => { "x-method" => "POST" }, "body" => '{"id":1}' },
        { "status" => 200, "headers" => {}, "body" => "" }
      ],
      result
    )
  end

  def test_fetch_callable_receives_wire_payload
    responder = ->(p) { { body: "#{p[:method]} #{p[:headers]["x-a"]} #{p[:body]}" } }
    runner = runner_for(fetch: responder) do |c|
      c.text(c.fetch("https://api.test/", method: "put", headers: { "x-a": "1" }, body: "b")["body"])
    end

    assert_equal "PUT 1 b", runner.get("/")[:body]
    assert_instance_of Rutilus::TestFakes::Fetch, runner.fetch_fake
  end

  def test_fetch_without_a_matching_stub_raises
    runner = runner_for(fetch: { "https://api.test/a" => {} }) { |c| c.json(c.fetch("https://api.test/b")) }

    error = assert_raises(Rutilus::Error) { runner.get("/") }
    assert_match(%r{No fetch stub matches GET "https://api.test/b"}, error.message)
  end

  def test_fetch_stub_with_unknown_keys_raises
    runner = runner_for(fetch: { "https://api.test/" => { stauts: 500 } }) { |c| c.fetch("https://api.test/") }

    error = assert_raises(Rutilus::Error) { runner.get("/") }
    assert_match(/Unknown keys.*stauts/, error.message)
  end

  # --- Runner integration ----------------------------------------------------

  def test_handlers_take_precedence_over_fakes
    runner = runner_for(kv: { CACHE: { "k" => "fake" } }, handlers: { kv_get: ->(_) { "handler" } }) do |c|
      c.kv_put(:CACHE, "other", "stored")
      c.text(c.kv_get(:CACHE, "k"))
    end

    assert_equal "handler", runner.get("/")[:body]
    assert_equal "stored", runner.kv(:CACHE).get("other")
  end

  def test_accepts_prebuilt_fakes_shared_between_runners
    kv = Rutilus::TestFakes::KV.new
    fetch = Rutilus::TestFakes::Fetch.new
    runner = runner_for(kv: { CACHE: kv }, fetch: fetch) { |c| c.kv_put(:CACHE, "k", "v") }
    runner.get("/")

    assert_same kv, runner.kv(:CACHE)
    assert_same fetch, runner.fetch_fake
    assert_equal "v", kv.get("k")
  end

  def test_missing_bindings_and_handlers_raise
    runner = runner_for(kv: { CACHE: {} }) { |c| c.kv_get(:OTHER, "k") }
    assert_equal "Missing KV binding: OTHER", assert_raises(Rutilus::Error) { runner.get("/") }.message
    assert_raises(Rutilus::Error) { runner.kv(:OTHER) }

    bare = runner_for { |c| c.kv_get(:CACHE, "k") }
    error = assert_raises(Rutilus::Error) { bare.get("/") }
    assert_equal "No TestRunner handler registered for effect 'kv_get'", error.message
    assert_nil bare.fetch_fake
  end

  # --- Telemetry -------------------------------------------------------------

  def test_leaf_effects_flatten_parallel_batches
    runner = runner_for(kv: { CACHE: {} }) do |c|
      c.kv_get(:CACHE, "first")
      c.parallel([
        Rutilus::Effect.kv_get(binding: :CACHE, key: "a"),
        Rutilus::Effect.parallel(b: Rutilus::Effect.kv_get(binding: :CACHE, key: "b"))
      ])
      c.parallel(c: Rutilus::Effect.kv_get(binding: :CACHE, key: "c"))
      c.text("ok")
    end
    runner.get("/")

    assert_equal %w[kv_get parallel parallel], runner.effects.map { |e| e[:op] }
    leaves = runner.leaf_effects
    assert_equal %w[first a b c], leaves.map { |e| e[:payload][:key] }
    assert_equal [false, true, true, true], leaves.map { |e| e[:parallel] }
    assert_equal [nil, 0, 0, 1], leaves.map { |e| e[:batch_index] }
    assert_equal %i[op payload parallel batch_index], leaves.first.keys

    runner.reset_effects!
    assert_empty runner.effects
    assert_empty runner.leaf_effects
    runner.get("/")
    assert_equal [nil, 0, 0, 1], runner.leaf_effects.map { |e| e[:batch_index] }
  end

  # --- Budgets ---------------------------------------------------------------

  def test_max_counts_leaf_effects_and_explains_failures
    runner = runner_for(kv: { CACHE: {} }) do |c|
      c.kv_put(:CACHE, "big", "x" * 500)
      c.parallel([Rutilus::Effect.kv_get(binding: :CACHE, key: "a")])
      c.text("ok")
    end
    runner.get("/")

    assert runner.assert_effects!(max: 2)
    error = assert_raises(Rutilus::EffectBudgetError) { runner.assert_effects!(max: 1) }
    assert_kind_of Rutilus::Error, error
    assert_includes error.message, "2 effects, max 1 (kv_put: 1, kv_get: 1)"
    assert_includes error.message, "kv_get [parallel #0]"
    assert_includes error.message, "..."
    refute_includes error.message, "x" * 300
  end

  def test_allowed_ops_accepts_symbols_and_strings
    runner = runner_for(kv: { CACHE: {} }) { |c| c.kv_put(:CACHE, "k", c.kv_get(:CACHE, "k").to_s) }
    runner.get("/")

    assert runner.assert_effects!(allowed_ops: [:kv_get, "kv_put"])
    error = assert_raises(Rutilus::EffectBudgetError) { runner.assert_effects!(allowed_ops: [:kv_get]) }
    assert_match(/Disallowed effects.*\n.*kv_put/, error.message)
  end

  def test_n_plus_one_detects_repeated_d1_queries_despite_whitespace
    runner = runner_for(d1: { DB: { /users/ => {} } }) do |c|
      c.d1_first(:DB, "SELECT * FROM users WHERE id = ?", [1])
      c.d1_first(:DB, "SELECT * FROM users\n  WHERE id = ?", [2])
      c.d1_first(:DB, "  SELECT *  FROM users WHERE id = ? ", [3])
      c.text("ok")
    end
    runner.get("/")

    error = assert_raises(Rutilus::EffectBudgetError) { runner.assert_effects!(no_n_plus_one: true) }
    assert_includes error.message, "d1_first ran 3 times sequentially (DB, SELECT * FROM users WHERE id = ?)"
    assert runner.assert_effects!(no_n_plus_one: true, n_plus_one_threshold: 4)
    assert runner.assert_effects!
    assert_raises(ArgumentError) { runner.assert_effects!(no_n_plus_one: true, n_plus_one_threshold: 1) }
  end

  def test_n_plus_one_ignores_distinct_queries_writes_and_parallel_batches
    runner = runner_for(kv: { CACHE: {} }, d1: { DB: { /SELECT/ => [] } }) do |c|
      3.times { |i| c.kv_put(:CACHE, "k#{i}", "v") }
      3.times { |i| c.d1_run(:DB, "INSERT INTO logs VALUES (?)", [i]) }
      %w[a b c].each { |t| c.d1_all(:DB, "SELECT * FROM #{t}") }
      c.parallel((1..5).map { |i| Rutilus::Effect.kv_get(binding: :CACHE, key: "k#{i}") })
      c.text("ok")
    end
    runner.get("/")

    assert runner.assert_effects!(no_n_plus_one: true)
  end

  def test_leaf_effects_snapshot_mutable_payloads
    runner = runner_for(d1: { DB: { /SELECT/ => [] } }) do |c|
      sql = +"SELECT 1"
      3.times do |i|
        c.d1_first(:DB, sql)
        sql.replace("SELECT #{i + 2}")
      end
      c.text("ok")
    end
    runner.get("/")

    assert_equal ["SELECT 1", "SELECT 2", "SELECT 3"], runner.leaf_effects.map { |e| e[:payload][:sql] }
    assert runner.assert_effects!(no_n_plus_one: true)
  end

  def test_n_plus_one_groups_binding_reads_per_request
    app = Rutilus::App.new
    app.get("/one") { |c| c.text(c.kv_get(:CACHE, "k").to_s) }
    app.get("/loop") { |c| c.text((1..3).map { |i| c.r2_get(:ASSETS, "#{i}") }.join) }
    runner = Rutilus::TestRunner.new(app, kv: { CACHE: {} }, r2: { ASSETS: {} })

    3.times { runner.get("/one") }
    assert runner.assert_effects!(no_n_plus_one: true)

    runner.get("/loop")
    error = assert_raises(Rutilus::EffectBudgetError) { runner.assert_effects!(no_n_plus_one: true) }
    assert_includes error.message, "r2_get ran 3 times sequentially (ASSETS)"
  end

  def test_n_plus_one_groups_fetches_by_url_pattern
    app = Rutilus::App.new
    app.get("/ids") do |c|
      [1, 2, 3].each { |i| c.fetch("https://api.test/users/#{i}?v=#{i}") }
      c.text("ok")
    end
    app.get("/endpoints") do |c|
      %w[a b c].each { |p| c.fetch("https://api.test/#{p}") }
      c.text("ok")
    end
    runner = Rutilus::TestRunner.new(app, fetch: ->(_) { {} })

    runner.get("/endpoints")
    assert runner.assert_effects!(no_n_plus_one: true)

    runner.get("/ids")
    error = assert_raises(Rutilus::EffectBudgetError) { runner.assert_effects!(no_n_plus_one: true) }
    assert_includes error.message, "fetch ran 3 times sequentially (https://api.test/users/:id)"
  end

  # --- Assertion mixin -------------------------------------------------------

  def test_assert_effects_flunks_inside_minitest
    runner = runner_for(kv: { CACHE: {} }) { |c| c.kv_get(:CACHE, "k") }
    runner.get("/")

    assert_effects(runner, max: 1, allowed_ops: [:kv_get], no_n_plus_one: true)
    error = assert_raises(Minitest::Assertion) { assert_effects(runner, max: 0) }
    assert_includes error.message, "Effect budget exceeded"
  end

  def test_assert_effects_raises_outside_minitest
    runner = runner_for(kv: { CACHE: {} }) { |c| c.kv_get(:CACHE, "k") }
    runner.get("/")
    checker = Object.new.extend(Rutilus::TestAssertions)

    assert checker.assert_effects(runner, max: 1)
    assert_raises(Rutilus::EffectBudgetError) { checker.assert_effects(runner, max: 0) }
  end
end
