# frozen_string_literal: true

require "digest"
require "json"
require "securerandom"
require "stringio"
require "uri"
require_relative "error"
require_relative "test_fakes"

module Rutilus
  # Thread-safe, pure-Ruby executor for Sans-I/O effects in native CRuby.
  # Results use the JSON wire shapes of `worker.ts` (String keys).
  #
  # Unlike the Worker host, bindings need no declaration: KV namespaces and
  # storage buckets are created on first use. D1 has no SQL engine of its own, so
  # it needs `d1:` stubs, a `handlers:` override, or SQLite (`sqlite:`/`db_dir:`).
  class LocalEffects
    DEFAULT_STORAGE_DIR = File.join(".rutilus", "local-storage")
    LIST_LIMIT = 1000
    MAX_REDIRECTS = 20

    # Count leaf effects so a `parallel` batch cannot bypass the effect limit.
    # An empty batch counts as one, like in `worker.ts`.
    def self.count(op, payload)
      return 1 unless op.to_s == "parallel"

      effects = payload["effects"] || payload[:effects]
      effects = effects.values if effects.is_a?(Hash)
      [effects.sum { |e| count(e["op"] || e[:op], e["payload"] || e[:payload]) }, 1].max
    end

    # Directory or file name for a binding that can never leave its parent.
    # Plain names ("b-") and hashed names ("h-") live in disjoint namespaces.
    def self.safe_name(binding)
      name = binding.to_s
      return "b-#{name}" if name.match?(/\A[A-Za-z0-9_-]{1,64}\z/)

      "h-#{Digest::SHA256.hexdigest(name)[0, 24]}"
    end

    # In-memory object storage, used when `storage_dir:` is nil.
    class MemoryStore
      def initialize
        @buckets = Hash.new { |hash, name| hash[name] = {} }
      end

      def write(bucket, key, body, meta)
        @buckets[bucket][key] = [body.b.freeze, meta]
      end

      def meta(bucket, key)
        @buckets[bucket][key]&.last
      end

      def open(bucket, key)
        body, meta = @buckets[bucket][key]
        body && [meta, StringIO.new(body.dup)]
      end

      def delete(bucket, key)
        @buckets[bucket].delete(key)
      end

      def list(bucket)
        @buckets[bucket].values.map(&:last)
      end
    end

    # Disk object storage. File names are digests of the object key, so no key
    # ("../..", absolute paths, NUL bytes) can escape the bucket directory, and
    # keys such as "a" and "a/b" can coexist.
    #
    # Each write stores the bytes in a new immutable data file, then renames a
    # JSON manifest naming that file into place. That rename is the only commit
    # point, so readers always see matching bytes and metadata.
    class DiskStore
      def initialize(root)
        @root = File.expand_path(root)
      end

      def write(bucket, key, body, meta)
        require "fileutils"
        FileUtils.mkdir_p(directory(bucket))
        target = manifest(bucket, key)
        previous = read_meta(target)
        data = "#{Digest::SHA256.hexdigest(key)}.#{SecureRandom.hex(8)}.bin"
        temporary = "#{target}.#{SecureRandom.hex(6)}.tmp"
        committed = false

        begin
          File.binwrite(File.join(directory(bucket), data), body.b)
          File.binwrite(temporary, JSON.generate(meta.merge("data" => data)))
          File.rename(temporary, target)
          committed = true
        ensure
          if committed
            discard_data(bucket, previous)
          else
            discard(temporary)
            discard(File.join(directory(bucket), data))
          end
        end
      end

      def meta(bucket, key)
        stored_meta(manifest(bucket, key))
      end

      # `[meta, io]` from one consistent snapshot, or nil.
      def open(bucket, key)
        snapshot(manifest(bucket, key)) { |meta, data| [meta, File.open(data, "rb")] }
      end

      def delete(bucket, key)
        previous = read_meta(manifest(bucket, key))
        discard(manifest(bucket, key))
        discard_data(bucket, previous)
      end

      def list(bucket)
        return [] unless Dir.exist?(directory(bucket))

        Dir.children(directory(bucket)).grep(/\.json\z/).filter_map do |name|
          stored_meta(File.join(directory(bucket), name))
        end
      end

      private

      def directory(bucket)
        File.join(@root, LocalEffects.safe_name(bucket))
      end

      def manifest(bucket, key)
        File.join(directory(bucket), "#{Digest::SHA256.hexdigest(key)}.json")
      end

      def stored_meta(file)
        snapshot(file) do |meta, data|
          File.stat(data)
          meta
        end
      end

      # Yield the metadata and data path of a manifest. A concurrent writer may
      # remove the data file after the manifest was read, so read it again until
      # it stops changing.
      def snapshot(file)
        missing = nil

        loop do
          meta = read_meta(file)
          data = meta && meta["data"]
          return nil if data.nil? || data == missing

          begin
            return yield(meta.except("data"), File.join(File.dirname(file), File.basename(data)))
          rescue Errno::ENOENT
            missing = data
          end
        end
      end

      def discard_data(bucket, meta)
        discard(File.join(directory(bucket), File.basename(meta["data"]))) if meta && meta["data"]
      end

      # Best effort: a leftover file is never referenced again.
      def discard(file)
        File.delete(file)
      rescue SystemCallError
        nil
      end

      def read_meta(file)
        JSON.parse(File.read(file, encoding: "UTF-8"))
      rescue Errno::ENOENT, JSON::ParserError
        nil
      end
    end
    private_constant :MemoryStore, :DiskStore

    # A stored object opened for streaming. The caller must close `io`.
    StoredObject = Data.define(:io, :size, :etag, :http_metadata)

    # kv:       { binding => { key => value } } seed
    # r2:       { binding => { key => body or { body:, http_metadata: } } } seed
    # d1:       { binding => stubs }, as accepted by TestFakes::D1
    # handlers: { op => callable(payload) } overrides
    # fetcher:  nil for real HTTP, false to disable, or a callable(payload)
    # sqlite:   use in-memory SQLite for D1 (needs the optional `sqlite3` gem)
    # db_dir:   use one SQLite file per D1 binding in this directory
    def initialize(kv: {}, r2: {}, d1: {}, handlers: {}, storage_dir: DEFAULT_STORAGE_DIR, fetcher: nil,
                   open_timeout: 5, read_timeout: 30, sqlite: false, db_dir: nil, clock: -> { Time.now.to_f })
      @handlers = handlers.transform_keys(&:to_s)
      @store = storage_dir ? DiskStore.new(storage_dir) : MemoryStore.new
      @fetcher = fetcher
      @open_timeout = open_timeout
      @read_timeout = read_timeout
      @sqlite = sqlite
      @db_dir = db_dir && File.expand_path(db_dir)
      @clock = clock
      @kv = Hash.new { |hash, name| hash[name] = {} }
      @d1 = d1.to_h.to_h do |name, stubs|
        [name.to_s, stubs.is_a?(TestFakes::D1) ? stubs : TestFakes::D1.new(stubs)]
      end
      @databases = {}
      @kv_lock = Mutex.new
      @storage_lock = Mutex.new
      @d1_lock = Mutex.new

      seed_kv(kv)
      seed_r2(r2)
    end

    # Execute an Effect (or an effect step Hash) and return its wire result.
    # `handlers:` adds overrides for this call only.
    def call(effect, handlers: {})
      op, payload = effect.is_a?(Hash) ? [effect["op"] || effect[:op], effect["payload"] || effect[:payload]] : [effect.op, effect.payload]
      overrides = handlers.empty? ? @handlers : @handlers.merge(handlers.transform_keys(&:to_s))

      wire(execute(op.to_s, wire(payload), overrides))
    end
    alias resolve call

    # The object behind an `r2_stream` response, or nil when it does not exist.
    def r2_stream(binding, key)
      bucket = binding.to_s
      meta, io = @storage_lock.synchronize { @store.open(bucket, key.to_s) }
      return nil unless io

      StoredObject.new(io: io, size: io.size, etag: meta["etag"], http_metadata: meta["httpMetadata"])
    end

    private

    # Same JSON round trip as the Worker boundary: Symbols become Strings.
    def wire(value)
      value.nil? ? nil : JSON.parse(JSON.generate(value))
    end

    def execute(op, payload, handlers)
      return execute_batch(payload.fetch("effects"), handlers) if op == "parallel"

      handler = handlers[op]
      return handler.call(payload.transform_keys(&:to_sym)) if handler

      case op
      when "kv_get", "kv_put", "kv_delete", "kv_list"
        @kv_lock.synchronize { send(op, payload.fetch("binding"), payload) }
      when "r2_get", "r2_put", "r2_delete", "r2_head", "r2_list"
        @storage_lock.synchronize { send(op, payload.fetch("binding"), payload) }
      when "d1_all", "d1_first", "d1_run"
        @d1_lock.synchronize { d1(op, payload.fetch("binding"), payload) }
      when "fetch"
        perform_fetch(payload)
      else
        raise Error, "Unsupported Rutilus effect: #{op}"
      end
    end

    # Effects in a batch run one after another, which keeps results deterministic.
    def execute_batch(effects, handlers)
      run = ->(e) { execute(e.fetch("op"), e.fetch("payload"), handlers) }
      effects.is_a?(Hash) ? effects.transform_values(&run) : effects.map(&run)
    end

    # --- KV ------------------------------------------------------------------

    def seed_kv(seed)
      seed.to_h.each do |binding, entries|
        entries.to_h.each do |key, value|
          @kv[binding.to_s][key.to_s] = [value.is_a?(String) ? value.dup : JSON.generate(value), nil]
        end
      end
    end

    def live_entry(binding, key)
      entry = @kv[binding][key]
      return entry unless entry&.last && entry.last <= @clock.call

      @kv[binding].delete(key)
      nil
    end

    def kv_get(binding, payload)
      value = live_entry(binding, payload.fetch("key"))&.first
      return value if value.nil? || (payload["format"] || payload["type"]) != "json"

      begin
        JSON.parse(value)
      rescue JSON::ParserError => e
        raise Error, "KV key #{payload["key"].inspect} does not hold valid JSON: #{e.message}"
      end
    end

    def kv_put(binding, payload)
      ttl = payload["ttl"] || payload["expiration_ttl"]
      expires_at = ttl && Float(ttl).positive? ? @clock.call + Float(ttl) : nil
      @kv[binding][payload.fetch("key")] = [TestFakes.js_string(payload["value"]), expires_at]
      true
    end

    def kv_delete(binding, payload)
      @kv[binding].delete(payload.fetch("key"))
      true
    end

    def kv_list(binding, payload)
      names = @kv[binding].keys.select { |key| live_entry(binding, key) }
      page, cursor = paginate(names, payload) { |name| name }
      keys = page.map do |name|
        expires_at = @kv[binding][name].last
        expires_at ? { "name" => name, "expiration" => expires_at.to_i } : { "name" => name }
      end

      result = { "keys" => keys, "list_complete" => cursor.nil? }
      result["cursor"] = cursor if cursor
      result
    end

    # Filter by prefix and cut one page in key order. The cursor is the last key
    # returned, or nil on the final page.
    def paginate(items, payload)
      prefix = payload["prefix"].to_s
      after = payload["cursor"]
      limit = (payload["limit"] || LIST_LIMIT).to_i.clamp(1, LIST_LIMIT)

      matching = items.select do |item|
        key = yield(item)
        key.start_with?(prefix) && (after.nil? || key > after)
      end
      matching = matching.sort_by { |item| yield(item) }
      page = matching.first(limit)

      [page, matching.size > page.size ? yield(page.last) : nil]
    end

    # --- Storage (R2) --------------------------------------------------------

    def seed_r2(seed)
      seed.to_h.each do |binding, entries|
        # TestFakes::R2 validates the seed and normalizes the metadata names.
        TestFakes::R2.new(entries).store.each do |key, entry|
          @storage_lock.synchronize { write_object(binding.to_s, key, entry[:body], wire(entry[:http_metadata])) }
        end
      end
    end

    def write_object(bucket, key, body, http_metadata)
      raise Error, "Storage keys cannot be empty" if key.empty?

      meta = {
        "key" => key,
        "size" => body.bytesize,
        "etag" => Digest::MD5.hexdigest(body),
        "httpMetadata" => http_metadata
      }
      @store.write(bucket, key, body, meta)
    end

    # Text like `obj.text()` in the Worker host; `r2_stream` serves raw bytes.
    def r2_get(bucket, payload)
      _, io = @store.open(bucket, payload.fetch("key"))
      return nil unless io

      begin
        utf8(io.read)
      ensure
        io.close
      end
    end

    def r2_put(bucket, payload)
      content_type = payload["content_type"]
      metadata = content_type.nil? || content_type == "" ? {} : { "contentType" => content_type.to_s }
      write_object(bucket, payload.fetch("key"), TestFakes.js_string(payload["value"]), metadata)
      true
    end

    def r2_delete(bucket, payload)
      @store.delete(bucket, payload.fetch("key"))
      true
    end

    def r2_head(bucket, payload)
      @store.meta(bucket, payload.fetch("key"))
    end

    def r2_list(bucket, payload)
      page, cursor = paginate(@store.list(bucket), payload) { |meta| meta["key"] }
      result = { "objects" => page, "truncated" => !cursor.nil? }
      result["cursor"] = cursor if cursor
      result
    end

    def utf8(bytes)
      bytes.to_s.dup.force_encoding(Encoding::UTF_8).scrub
    end

    # --- D1 ------------------------------------------------------------------

    def d1(op, binding, payload)
      symbolized = payload.transform_keys(&:to_sym)
      stub = @d1[binding]
      return stub.public_send(op, symbolized) if stub

      unless @sqlite || @db_dir
        raise Error, "No local D1 database for binding #{binding.inspect}: pass d1: stubs, " \
                     "a handlers: override for '#{op}', or enable SQLite with sqlite:/db_dir:"
      end

      sqlite(op, database(binding), symbolized)
    end

    def database(binding)
      @databases[binding] ||= begin
        begin
          require "sqlite3"
        rescue LoadError
          raise Error, "SQLite-backed D1 needs the sqlite3 gem: add `gem \"sqlite3\"` to your Gemfile"
        end

        path = ":memory:"
        if @db_dir
          require "fileutils"
          FileUtils.mkdir_p(@db_dir)
          path = File.join(@db_dir, "#{self.class.safe_name(binding)}.sqlite3")
        end
        SQLite3::Database.new(path).tap { |db| db.results_as_hash = true }
      end
    end

    def sqlite(op, db, payload)
      # D1 binds booleans as integers.
      params = (payload[:params] || []).map { |v| v == true ? 1 : (v == false ? 0 : v) }
      before = db.total_changes
      rows = db.execute(payload.fetch(:sql), params)

      case op
      when "d1_all" then rows
      when "d1_first" then rows.first
      else
        changes = db.total_changes - before
        { "success" => true, "meta" => { "changes" => changes, "last_row_id" => db.last_insert_row_id } }
      end
    end

    # --- fetch ---------------------------------------------------------------

    def perform_fetch(payload)
      raise Error, "fetch is disabled in this LocalEffects instance" if @fetcher == false

      response = @fetcher ? @fetcher.call(payload.transform_keys(&:to_sym)) : http_fetch(payload)
      response = response.transform_keys(&:to_s)
      {
        "status" => response.fetch("status", 200),
        "headers" => response["headers"] || {},
        "body" => response["body"].to_s
      }
    end

    # Follows redirects the way the Fetch API does.
    def http_fetch(payload)
      require "net/http"

      uri = http_uri(payload.fetch("url"))
      method = (payload["method"] || "GET").to_s.upcase
      headers = (payload["headers"] || {}).to_h { |k, v| [k.to_s.downcase, v.to_s] }
      body = payload["body"]&.to_s
      raise Error, "fetch: #{method} requests cannot have a body" if body && %w[GET HEAD].include?(method)

      (MAX_REDIRECTS + 1).times do
        response = send_request(uri, method, headers, body)
        location = response["location"]
        unless location && [301, 302, 303, 307, 308].include?(response.code.to_i)
          return {
            "status" => response.code.to_i,
            "headers" => response.to_hash.to_h { |k, v| [k, utf8(v.join(", "))] },
            "body" => utf8(response.body)
          }
        end

        target = http_uri(URI.join(uri, location).to_s)
        headers = headers.except("authorization", "cookie", "host") if origin(target) != origin(uri)
        code = response.code.to_i
        if (code == 303 && method != "HEAD") || ([301, 302].include?(code) && method == "POST")
          method = "GET"
          body = nil
          headers = headers.except("content-type", "content-length")
        end
        uri = target
      end

      raise Error, "fetch: too many redirects"
    end

    def http_uri(url)
      uri = URI.parse(url)
      raise Error, "fetch: only absolute http(s) URLs are supported: #{url.inspect}" unless uri.is_a?(URI::HTTP) && uri.host

      uri
    end

    def origin(uri)
      [uri.scheme, uri.host, uri.port]
    end

    def send_request(uri, method, headers, body)
      request = Net::HTTPGenericRequest.new(method, !body.nil?, method != "HEAD", uri.request_uri)
      headers.each { |name, value| request[name] = value }
      if body
        request["content-type"] ||= "text/plain;charset=UTF-8"
        request.body = body
      elsif %w[POST PUT PATCH].include?(method)
        request["content-length"] = "0"
      end

      Net::HTTP.start(uri.hostname, uri.port, use_ssl: uri.scheme == "https",
                                              open_timeout: @open_timeout, read_timeout: @read_timeout,
                                              write_timeout: @read_timeout, max_retries: 0) do |http|
        http.request(request)
      end
    end
  end
end
