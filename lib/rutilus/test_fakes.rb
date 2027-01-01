# frozen_string_literal: true

require "json"
require_relative "error"

module Rutilus
  # Zero-dependency in-memory stand-ins for the Cloudflare bindings, used by
  # Rutilus::TestRunner. Each public `<op>` method takes the payload built by
  # Rutilus::Effect (Symbol keys) and returns what `worker.ts` would send back.
  #
  # `kv_delete`, `r2_delete`, and `r2_head` are test-side only for now: neither
  # Rutilus::Effect nor `worker.ts` implements them, so an app that performs one
  # of these effects fails on the Worker host.
  module TestFakes
    # Mirrors the JavaScript `String(value)` coercion `worker.ts` applies to
    # values written to KV and R2, for values that arrived as JSON.
    def self.js_string(value)
      case value
      when String then value
      when nil then "null"
      when Float then value.finite? && value == value.to_i && value.abs < 1e21 ? value.to_i.to_s : value.to_s
      when Array then value.map { |item| item.nil? ? "" : js_string(item) }.join(",")
      when Hash then "[object Object]"
      else value.to_s
      end
    end

    # In-memory Workers KV namespace. Expiration (`ttl`) is not simulated.
    class KV
      attr_reader :store

      def initialize(seed = {})
        @store = seed.to_h.transform_keys(&:to_s)
      end

      def get(key)
        @store[key.to_s]
      end

      def put(key, value)
        @store[key.to_s] = value
      end

      def delete(key)
        @store.delete(key.to_s)
      end

      def key?(key)
        @store.key?(key.to_s)
      end

      def kv_get(payload)
        value = get(payload[:key])
        return nil if value.nil?
        return value.is_a?(String) ? value : JSON.generate(value) unless payload[:format].to_s == "json"

        # Seeds may be plain Ruby structures; round-trip them like stored JSON.
        JSON.parse(value.is_a?(String) ? value : JSON.generate(value))
      rescue JSON::ParserError => e
        raise Error, "KV key #{payload[:key].inspect} does not hold valid JSON: #{e.message}"
      end

      def kv_put(payload)
        put(payload[:key], TestFakes.js_string(payload[:value]))
        true
      end

      def kv_delete(payload)
        delete(payload[:key])
        true
      end
    end

    # In-memory R2 bucket. Entries are stored as `{ body:, http_metadata: }`.
    class R2
      METADATA_KEYS = {
        "content_type" => "contentType",
        "content_language" => "contentLanguage",
        "content_disposition" => "contentDisposition",
        "content_encoding" => "contentEncoding",
        "cache_control" => "cacheControl",
        "cache_expiry" => "cacheExpiry"
      }.freeze

      attr_reader :store

      # Seed values are either a body String or `{ body:, http_metadata: }`.
      def initialize(seed = {})
        @store = {}
        seed.to_h.each do |key, value|
          if value.is_a?(Hash)
            entry = value.transform_keys(&:to_s)
            unless entry.key?("body") && (entry.keys - %w[body http_metadata]).empty?
              raise ArgumentError, "R2 seed #{key.inspect} must be a String or { body:, http_metadata: }"
            end

            put(key, entry["body"], http_metadata: entry["http_metadata"] || {})
          else
            put(key, value)
          end
        end
      end

      def get(key)
        @store.dig(key.to_s, :body)
      end

      def put(key, body, http_metadata: {})
        metadata = http_metadata.to_h.to_h do |name, value|
          [METADATA_KEYS.fetch(name.to_s, name.to_s), value]
        end
        @store[key.to_s] = { body: body.to_s, http_metadata: metadata }
      end

      def head(key)
        entry = @store[key.to_s]
        return nil unless entry

        { "key" => key.to_s, "size" => entry[:body].bytesize, "httpMetadata" => entry[:http_metadata].dup }
      end

      def delete(key)
        @store.delete(key.to_s)
      end

      def r2_get(payload)
        get(payload[:key])
      end

      def r2_put(payload)
        content_type = payload[:content_type]
        # `worker.ts` tests truthiness, so an empty content type is dropped.
        metadata = content_type.nil? || content_type == "" ? {} : { "contentType" => content_type.to_s }
        put(payload[:key], TestFakes.js_string(payload[:value]), http_metadata: metadata)
        true
      end

      def r2_delete(payload)
        delete(payload[:key])
        true
      end

      def r2_head(payload)
        head(payload[:key])
      end
    end

    # Stubbed D1 database: no SQL is evaluated, results are canned.
    #
    # Accepts a callable receiving `(op, sql, params)` (or `(sql, params)` when
    # its arity is 2), or a Hash of SQL patterns (String or Regexp) to results.
    # An exact String match wins; otherwise the first matching pattern in
    # insertion order is used. Unmatched reads raise, while an unmatched
    # `d1_run` reports success with no changes.
    class D1
      # Executed queries as `{ op:, sql:, params: }`, in execution order.
      attr_reader :queries

      def initialize(responder = {})
        unless responder.respond_to?(:call) || responder.is_a?(Hash)
          raise ArgumentError, "D1 fake expects a callable or a Hash of SQL patterns"
        end
        if responder.is_a?(Hash) && !responder.keys.all? { |k| k.is_a?(String) || k.is_a?(Regexp) }
          raise ArgumentError, "D1 SQL patterns must be Strings or Regexps"
        end

        @responder = responder
        @queries = []
      end

      def d1_all(payload)
        result = query("d1_all", payload)
        return [] if result.nil?

        result.is_a?(Array) ? result : [result]
      end

      def d1_first(payload)
        result = query("d1_first", payload)
        result.is_a?(Array) ? result.first : result
      end

      def d1_run(payload)
        result = query("d1_run", payload)
        # Rows (an Array) are not a run result, so the default applies to them too.
        result.is_a?(Hash) ? result : { "success" => true, "meta" => { "changes" => 0 } }
      end

      private

      def query(op, payload)
        sql = payload[:sql].to_s
        params = payload[:params] || []
        @queries << { op: op, sql: sql, params: params }

        return invoke(@responder, op, sql, params) if @responder.respond_to?(:call)

        found, result = lookup(sql)
        unless found
          return nil if op == "d1_run"

          raise Error, "No D1 stub matches #{op} query: #{sql.inspect}"
        end

        result.respond_to?(:call) ? invoke(result, op, sql, params) : result
      end

      def invoke(callable, op, sql, params)
        arity = callable.respond_to?(:arity) ? callable.arity : callable.method(:call).arity
        case arity
        when 0 then callable.call
        when 2 then callable.call(sql, params)
        else callable.call(op, sql, params)
        end
      end

      def lookup(sql)
        return [true, @responder[sql]] if @responder.key?(sql)

        flat = squish(sql)
        exact = @responder.find { |pattern, _| pattern.is_a?(String) && squish(pattern) == flat }
        match = exact || @responder.find do |pattern, _|
          pattern.is_a?(Regexp) ? pattern.match?(sql) || pattern.match?(flat) : flat.include?(squish(pattern))
        end
        match ? [true, match.last] : [false, nil]
      end

      # Collapse whitespace outside quoted SQL literals and identifiers so
      # distinct quoted values (e.g. 'a b' vs 'a  b') never collide.
      def squish(sql)
        sql.gsub(/'(?:''|[^'])*'|"(?:""|[^"])*"|\s+/) do |token|
          token.start_with?("'", '"') ? token : " "
        end.strip
      end
    end

    # Stubbed outbound HTTP. Accepts a callable receiving the payload, or a Hash
    # of URLs (exact String or Regexp) to a response Hash or a callable.
    class Fetch
      def initialize(responder = {})
        unless responder.respond_to?(:call) || responder.is_a?(Hash)
          raise ArgumentError, "Fetch fake expects a callable or a Hash of URL stubs"
        end
        if responder.is_a?(Hash) && !responder.keys.all? { |k| k.is_a?(String) || k.is_a?(Regexp) }
          raise ArgumentError, "Fetch URL stubs must be Strings or Regexps"
        end

        @responder = responder
      end

      def fetch(payload)
        url = payload[:url].to_s
        stub = @responder.respond_to?(:call) ? @responder : find_stub(url)
        response = stub.respond_to?(:call) ? stub.call(payload) : stub
        raise Error, "No fetch stub matches #{payload[:method]} #{url.inspect}" if response.nil?

        build_response(response, url)
      end

      private

      def find_stub(url)
        return @responder[url] if @responder.key?(url)

        @responder.find { |pattern, _| pattern.is_a?(Regexp) && pattern.match?(url) }&.last
      end

      # Same shape as the Worker host: a String body and lowercase header names.
      def build_response(response, url)
        unless response.is_a?(Hash)
          raise Error, "Fetch stub for #{url.inspect} must return a Hash, got #{response.class}"
        end

        fields = response.transform_keys(&:to_s)
        unknown = fields.keys - %w[status headers body]
        unless unknown.empty?
          raise Error, "Unknown keys in fetch stub for #{url.inspect}: #{unknown.join(", ")}"
        end

        body = fields["body"]
        {
          "status" => fields["status"] || 200,
          "headers" => (fields["headers"] || {}).to_h { |k, v| [k.to_s.downcase, v.to_s] },
          "body" => body.nil? || body.is_a?(String) ? body.to_s : JSON.generate(body)
        }
      end
    end
  end
end
