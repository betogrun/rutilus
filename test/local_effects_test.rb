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
      assert(files.all? { |f| f.match?(%r{\A[bh]-[\w-]+/\h{64}(\.\h{16}\.bin|\.json)\z}) })
      assert_raises(Rutilus::Error) { effects.call(E.r2_put(binding: :FILES, key: "", value: "x")) }
    end
  end

  def test_plain_and_hashed_binding_names_never_collide
    digest = Digest::SHA256.hexdigest("ab.cd")[0, 24]
    bindings = ["ab.cd", "binding-#{digest}", "h-#{digest}", "b-ab"]
    names = bindings.map { |binding| Rutilus::LocalEffects.safe_name(binding) }
    assert_equal bindings.size, names.uniq.size

    Dir.mktmpdir do |dir|
      effects = Rutilus::LocalEffects.new(storage_dir: dir)
      bindings.each { |binding| effects.call(E.r2_put(binding: binding, key: "k", value: binding)) }
      bindings.each { |binding| assert_equal binding, effects.call(E.r2_get(binding: binding, key: "k")) }
    end
  end

  def test_failed_storage_commit_keeps_the_previous_snapshot
    Dir.mktmpdir do |dir|
      effects = Rutilus::LocalEffects.new(storage_dir: dir)
      effects.call(E.r2_put(binding: :F, key: "k", value: "old", content_type: "text/old"))
      before = Dir.glob("**/*", base: dir).sort

      original = File.method(:rename)
      verbose, $VERBOSE = $VERBOSE, nil
      begin
        File.define_singleton_method(:rename) { |*| raise Errno::EIO }
        assert_raises(Errno::EIO) do
          effects.call(E.r2_put(binding: :F, key: "k", value: "new", content_type: "text/new"))
        end
      ensure
        File.define_singleton_method(:rename, original)
        $VERBOSE = verbose
      end

      assert_equal before, Dir.glob("**/*", base: dir).sort
      assert_snapshot effects, "old", "text/old"
    end
  end

  def test_concurrent_readers_see_matching_bytes_and_metadata
    Dir.mktmpdir do |dir|
      writer = Rutilus::LocalEffects.new(storage_dir: dir)
      reader = Rutilus::LocalEffects.new(storage_dir: dir)
      writer.call(E.r2_put(binding: :F, key: "k", value: "0", content_type: "v/0"))
      thread = Thread.new do
        1.upto(200) { |i| writer.call(E.r2_put(binding: :F, key: "k", value: i.to_s * i, content_type: "v/#{i}")) }
      end

      while thread.alive?
        object = reader.r2_stream(:F, "k")
        body = object.io.read
        object.io.close
        version = object.http_metadata["contentType"].delete_prefix("v/").to_i

        assert_equal version.zero? ? "0" : version.to_s * version, body
        assert_equal Digest::MD5.hexdigest(body), object.etag
      end
      thread.join

      assert_equal 1, Dir.glob("**/*.bin", base: dir).size, "superseded data files are removed"
      refute reader.call(effect("r2_head", binding: "F", key: "k")).key?("data")
    end
  end

  def assert_snapshot(effects, body, content_type)
    object = effects.r2_stream(:F, "k")
    assert_equal [body, content_type, Digest::MD5.hexdigest(body)],
                 [object.io.read, object.http_metadata["contentType"], object.etag]
  ensure
    object&.io&.close
  end
  private :assert_snapshot

  def test_storage_seed_in_memory
    effects = memory(r2: { FILES: { "k" => { body: "v", http_metadata: { content_type: "a/b" } } } })

    assert_equal "v", effects.call(E.r2_get(binding: :FILES, key: "k"))
    assert_equal "a/b", effects.r2_stream(:FILES, "k").http_metadata["contentType"]
  end

  def test_fetch_sends_real_requests
    reply = "HTTP/1.1 201 Created\r\nX-Reply: yes\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
    with_http(reply) do |url, requests|
      result = memory.call(E.fetch(url: "#{url}/p?q=1", method: :post, headers: { "X-Test" => "1" }, body: "data"))

      assert_equal [201, "ok"], result.values_at("status", "body")
      assert_equal "yes", result["headers"]["x-reply"]
      assert_equal %w[status headers body], result.keys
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

      assert_equal [404, "nope"], result.values_at("status", "body")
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
    assert_equal({ "status" => 202, "headers" => {}, "body" => "http://x.test" }, result)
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
