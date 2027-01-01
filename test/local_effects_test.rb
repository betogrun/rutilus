# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "socket"
require "tmpdir"

class LocalEffectsTest < Minitest::Test
  E = Rutilus::Effect

  def effect(op, **payload)
    E.new(op: op, payload: payload)
  end

  def memory(**options)
    Rutilus::LocalEffects.new(storage_dir: nil, **options)
  end

  # Serve canned HTTP responses on an ephemeral port, recording requests.
  def with_http(*responses)
    server = TCPServer.new("127.0.0.1", 0)
    requests = []
    thread = Thread.new do
      responses.each do |response|
        client = server.accept
        head = +""
        head << client.gets until head.end_with?("\r\n\r\n")
        length = head[/^content-length: (\d+)/i, 1].to_i
        requests << head + (length.positive? ? client.read(length) : "")
        client.write(response)
        client.close
      end
    end
    yield "http://127.0.0.1:#{server.addr[1]}", requests
  ensure
    thread&.kill
    server&.close
  end

  def test_kv_get_put_delete_and_seeds
    effects = memory(kv: { CACHE: { "seed" => { a: 1 }, "plain" => "text" } })

    assert_equal "text", effects.call(E.kv_get(binding: :CACHE, key: "plain"))
    assert_equal({ "a" => 1 }, effects.call(E.kv_get(binding: :CACHE, key: "seed", format: :json)))
    assert_equal true, effects.call(E.kv_put(binding: :CACHE, key: "n", value: 2.0))
    assert_equal "2", effects.resolve(E.kv_get(binding: :CACHE, key: "n"))
    effects.call(effect("kv_delete", binding: "CACHE", key: "n"))
    assert_nil effects.call(E.kv_get(binding: :CACHE, key: "n"))
    assert_raises(Rutilus::Error) { effects.call(E.kv_get(binding: :CACHE, key: "plain", format: :json)) }
  end

  def test_kv_ttl_expiration_and_list_pagination
    now = 1000.0
    effects = memory(clock: -> { now })
    %w[b a c other].each { |key| effects.call(E.kv_put(binding: :KV, key: key, value: key)) }
    effects.call(E.kv_put(binding: :KV, key: "temp", value: "x", ttl: 60))

    page = effects.call(effect("kv_list", binding: "KV", limit: 2))
    assert_equal [{ "name" => "a" }, { "name" => "b" }], page["keys"]
    refute page["list_complete"]
    rest = effects.call(effect("kv_list", binding: "KV", cursor: page["cursor"]))
    assert_equal %w[c other temp], rest["keys"].map { |k| k["name"] }
    assert_equal 1060, rest["keys"].last["expiration"]
    assert_equal [{ "name" => "c" }], effects.call(effect("kv_list", binding: "KV", prefix: "c"))["keys"]

    now = 1061.0
    assert_nil effects.call(E.kv_get(binding: :KV, key: "temp"))
    assert_equal 4, effects.call(effect("kv_list", binding: "KV"))["keys"].size
  end

  def test_storage_persists_objects_and_metadata_on_disk
    Dir.mktmpdir do |dir|
      Rutilus::LocalEffects.new(storage_dir: dir)
                           .call(E.r2_put(binding: :FILES, key: "a/b.txt", value: "héllo", content_type: "text/plain"))
      effects = Rutilus::LocalEffects.new(storage_dir: dir)

      assert_equal "héllo", effects.call(E.r2_get(binding: :FILES, key: "a/b.txt"))
      head = effects.call(effect("r2_head", binding: "FILES", key: "a/b.txt"))
      assert_equal 6, head["size"]
      assert_equal Digest::MD5.hexdigest("héllo"), head["etag"]
      assert_equal({ "contentType" => "text/plain" }, head["httpMetadata"])

      object = effects.r2_stream(:FILES, "a/b.txt")
      assert_equal "héllo".b, object.io.read
      object.io.close

      effects.call(E.r2_put(binding: :FILES, key: "a", value: "parent"))
      listing = effects.call(effect("r2_list", binding: "FILES", prefix: "a"))
      assert_equal ["a", "a/b.txt"], listing["objects"].map { |o| o["key"] }
      refute listing["truncated"]

      effects.call(effect("r2_delete", binding: "FILES", key: "a"))
      assert_nil effects.call(E.r2_get(binding: :FILES, key: "a"))
      assert_nil effects.r2_stream(:FILES, "a")
    end
  end

  def test_storage_keys_and_bindings_cannot_escape_the_directory
    Dir.mktmpdir do |dir|
      root = File.join(dir, "store")
      effects = Rutilus::LocalEffects.new(storage_dir: root)
      keys = ["../../escape", "/etc/passwd", "a\0b", "..", "x" * 2000]

      ["FILES", "../..", "/tmp/evil", "..", "a\0b"].each do |binding|
        keys.each do |key|
          effects.call(E.r2_put(binding: binding, key: key, value: key))
          assert_equal key, effects.call(E.r2_get(binding: binding, key: key))
        end
      end

      assert_equal ["store"], Dir.children(dir)
      files = Dir.glob("**/*", base: root).select { |f| File.file?(File.join(root, f)) }
      assert(files.all? { |f| f.match?(%r{\A[\w-]+/\h{64}\.(bin|json)\z}) })
      assert_raises(Rutilus::Error) { effects.call(E.r2_put(binding: :FILES, key: "", value: "x")) }
    end
  end

  def test_storage_seed_in_memory
    effects = memory(r2: { FILES: { "k" => { body: "v", http_metadata: { content_type: "a/b" } } } })

    assert_equal "v", effects.call(E.r2_get(binding: :FILES, key: "k"))
    assert_equal "a/b", effects.r2_stream(:FILES, "k").http_metadata["contentType"]
  end

  def test_fetch_sends_real_requests
    reply = "HTTP/1.1 201 Created\r\nX-Reply: yes\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
    with_http(reply) do |url, requests|
      result = memory.call(E.fetch(url: "#{url}/p?q=1", method: :post, headers: { "X-Test" => "1" }, body: "data"))

      assert_equal [true, 201, "ok"], result.values_at("ok", "status", "body")
      assert_equal "yes", result["headers"]["x-reply"]
      assert requests.first.start_with?("POST /p?q=1 HTTP/1.1")
      assert_match(/^x-test: 1\r$/i, requests.first)
      assert requests.first.end_with?("data")
    end
  end

  def test_fetch_follows_redirects_and_supports_head
    redirect = "HTTP/1.1 303 See Other\r\nLocation: /next\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    missing = "HTTP/1.1 404 Not Found\r\nContent-Length: 4\r\nConnection: close\r\n\r\nnope"
    with_http(redirect, missing) do |url, requests|
      result = memory.call(E.fetch(url: url, method: "POST", body: "x"))

      assert_equal [false, 404, "nope"], result.values_at("ok", "status", "body")
      assert requests.last.start_with?("GET /next ")
    end

    head = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\nConnection: close\r\n\r\n"
    with_http(head) do |url, _|
      assert_equal "", memory.call(E.fetch(url: url, method: "HEAD"))["body"]
    end
  end

  def test_fetch_can_be_disabled_or_injected
    assert_raises(Rutilus::Error) { memory(fetcher: false).call(E.fetch(url: "http://x.test")) }
    assert_raises(Rutilus::Error) { memory.call(E.fetch(url: "file:///etc/passwd")) }

    effects = memory(fetcher: ->(payload) { { status: 202, body: payload[:url] } })
    result = effects.call(E.fetch(url: "http://x.test"))
    assert_equal({ "ok" => true, "status" => 202, "headers" => {}, "body" => "http://x.test" }, result)
  end

  def test_d1_uses_stubs_and_reports_unconfigured_bindings
    effects = memory(d1: { DB: { "SELECT 1" => [{ n: 1 }] } })

    assert_equal [{ "n" => 1 }], effects.call(E.d1_all(binding: :DB, sql: "SELECT 1"))
    assert_equal({ "n" => 1 }, effects.call(E.d1_first(binding: :DB, sql: "SELECT 1")))
    assert_equal true, effects.call(E.d1_run(binding: :DB, sql: "DELETE FROM t"))["success"]
    error = assert_raises(Rutilus::Error) { effects.call(E.d1_run(binding: :OTHER, sql: "SELECT 1")) }
    assert_includes error.message, "No local D1 database"
  end

  def test_parallel_handles_nesting_and_handler_overrides
    effects = memory(handlers: { d1_all: ->(payload) { [{ sql: payload[:sql] }] } })
    batch = E.parallel({
      rows: E.d1_all(binding: :DB, sql: "Q"),
      nested: E.parallel([E.kv_put(binding: :KV, key: "k", value: "v"), E.kv_get(binding: :KV, key: "k")])
    })

    assert_equal({ "rows" => [{ "sql" => "Q" }], "nested" => [true, "v"] }, effects.call(batch))
    assert_equal "override", effects.call(E.kv_get(binding: :KV, key: "k"), handlers: { kv_get: ->(_) { "override" } })
    assert_equal 3, Rutilus::LocalEffects.count(batch.op, batch.payload)
    assert_equal 1, Rutilus::LocalEffects.count("parallel", { "effects" => [] })
  end

  def test_unknown_effect_raises
    assert_raises(Rutilus::Error) { memory.call(effect("nope", binding: "X")) }
  end
end
