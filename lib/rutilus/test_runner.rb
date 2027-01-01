# frozen_string_literal: true

require "json"
require "uri"
require_relative "error"
require_relative "test_fakes"

module Rutilus
  # Raised when recorded effects break a budget checked by
  # `TestRunner#assert_effects!`.
  class EffectBudgetError < Error; end

  # In-memory Sans-I/O executor for fast native CRuby tests without WASM or Wrangler.
  # Mirrors the observable behavior of the Cloudflare Worker host (`worker.ts`).
  class TestRunner
    DEFAULT_MAX_EFFECTS = 64

    # Statuses for which the Fetch API forbids a response body.
    NULL_BODY_STATUSES = [204, 205, 304].freeze

    # Ops served by the built-in fakes, grouped by the keyword that enables them.
    FAKE_OPS = {
      "kv_get" => :kv, "kv_put" => :kv, "kv_delete" => :kv,
      "r2_get" => :r2, "r2_put" => :r2, "r2_delete" => :r2, "r2_head" => :r2,
      "d1_all" => :d1, "d1_first" => :d1, "d1_run" => :d1,
      "fetch" => :fetch
    }.freeze
    private_constant :FAKE_OPS

    D1_READ_OPS = %w[d1_all d1_first].freeze
    BINDING_READ_OPS = %w[kv_get r2_get r2_head].freeze
    private_constant :D1_READ_OPS, :BINDING_READ_OPS

    # Top-level effects as yielded by the app; a parallel batch is one entry.
    attr_reader :effects

    # The Fetch fake, or nil when `fetch:` was not given.
    attr_reader :fetch_fake

    # `kv:`, `r2:`, and `d1:` map binding names to a fake instance or its seed;
    # `fetch:` takes the Fetch fake or its stubs. `handlers:` entries override
    # the fakes for their op.
    def initialize(app, handlers: {}, max_effects: DEFAULT_MAX_EFFECTS, kv: nil, r2: nil, d1: nil, fetch: nil)
      @app = app
      @handlers = handlers.transform_keys(&:to_s)
      @max_effects = Integer(max_effects)
      @bindings = {
        kv: wrap_bindings(kv, TestFakes::KV),
        r2: wrap_bindings(r2, TestFakes::R2),
        d1: wrap_bindings(d1, TestFakes::D1)
      }
      @fetch_fake = fetch.nil? || fetch.is_a?(TestFakes::Fetch) ? fetch : TestFakes::Fetch.new(fetch)
      @request_count = 0
      reset_effects!
    end

    def kv(binding)
      fake_binding(:kv, binding)
    end

    def r2(binding)
      fake_binding(:r2, binding)
    end

    def d1(binding)
      fake_binding(:d1, binding)
    end

    # Every executed effect with parallel batches expanded, as
    # `{ op:, payload:, parallel:, batch_index: }`. `batch_index` numbers the
    # outermost parallel batch an effect ran in, and is nil outside of one.
    def leaf_effects
      @leaves.map { |leaf| leaf.except(:request) }
    end

    # Forget recorded effects. Fake stores and D1 query logs are left untouched.
    def reset_effects!
      @effects = []
      @leaves = []
      @batch_count = 0
    end

    # Check the effects recorded since the last reset, raising EffectBudgetError
    # with every violation found.
    #
    # max:             highest number of leaf effects, across all requests
    # allowed_ops:     ops (Symbols or Strings) that may be performed
    # no_n_plus_one:   reject repeated sequential lookups within one request
    def assert_effects!(max: nil, no_n_plus_one: false, n_plus_one_threshold: 3, allowed_ops: nil)
      violations = []
      violations.concat(budget_violations(max)) if max
      violations.concat(allowlist_violations(allowed_ops)) if allowed_ops
      violations.concat(n_plus_one_violations(n_plus_one_threshold)) if no_n_plus_one
      raise EffectBudgetError, violations.join("\n") unless violations.empty?

      true
    end

    def request(method, path, headers: {}, body: nil, url: nil)
      active_fiber_id = nil
      @request_count += 1
      step = @app.start(
        method: method,
        path: path,
        url: url || "https://example.test#{path}",
        headers: headers,
        body: body
      )

      effect_count = 0
      while step[:type] == "effect"
        active_fiber_id = step[:fiber_id]
        effect_count += count_effects(step[:op], step[:payload])
        if effect_count > @max_effects
          raise Error, "Effect limit exceeded (#{@max_effects} effects per request)"
        end

        @effects << { op: step[:op], payload: step[:payload] }
        result = wire_roundtrip(execute_effect(step[:op], step[:payload]))
        step = @app.resume(active_fiber_id, result)
        active_fiber_id = nil unless step[:type] == "effect"
      end

      suppress_body(step, method)
    ensure
      @app.cancel(active_fiber_id) if active_fiber_id
    end

    def get(path, **kwargs)
      request("GET", path, **kwargs)
    end

    def head(path, **kwargs)
      request("HEAD", path, **kwargs)
    end

    def post(path, **kwargs)
      request("POST", path, **kwargs)
    end

    def put(path, **kwargs)
      request("PUT", path, **kwargs)
    end

    def delete(path, **kwargs)
      request("DELETE", path, **kwargs)
    end

    private

    # Count leaf effects so a `parallel` batch cannot bypass the limit. An empty
    # batch counts as one effect; otherwise looping over it would never stop.
    def count_effects(op, payload)
      return 1 unless op == "parallel"

      effects = payload[:effects]
      effects = effects.values if effects.is_a?(Hash)
      [effects.sum { |e| count_effects(e[:op], e[:payload]) }, 1].max
    end

    # The Worker host sends results to Ruby as JSON, which turns Symbols into
    # Strings. Doing the same here keeps tests faithful to production.
    def wire_roundtrip(result)
      result.nil? ? nil : JSON.parse(JSON.generate(result))
    end

    def suppress_body(step, method)
      return step unless step.key?(:body)
      return step unless method.to_s.upcase == "HEAD" || NULL_BODY_STATUSES.include?(step[:status])

      step.merge(body: "")
    end

    def execute_effect(op, payload, batch_index = nil)
      if op == "parallel"
        batch_index ||= next_batch_index
        run = ->(e) { execute_effect(e[:op], e[:payload], batch_index) }
        raw_effects = payload[:effects]
        return raw_effects.transform_values(&run) if raw_effects.is_a?(Hash)

        return raw_effects.map(&run)
      end

      @leaves << {
        op: op, payload: snapshot(payload), parallel: !batch_index.nil?, batch_index: batch_index,
        request: @request_count
      }

      handler = @handlers[op]
      return handler.call(payload) if handler

      execute_fake(op, payload)
    end

    def next_batch_index
      (@batch_count += 1) - 1
    end

    def execute_fake(op, payload)
      kind = FAKE_OPS[op]
      configured = kind == :fetch ? @fetch_fake : kind && !@bindings[kind].empty?
      raise Error, "No TestRunner handler registered for effect '#{op}'" unless configured

      # Fakes see the payload as the Worker host would, after a JSON round trip.
      wire = wire_roundtrip(payload).transform_keys(&:to_sym)
      return @fetch_fake.fetch(wire) if kind == :fetch

      fake = @bindings[kind].fetch(wire[:binding]) do
        raise Error, "Missing #{kind.to_s.upcase} binding: #{wire[:binding]}"
      end
      fake.public_send(op, wire)
    end

    def wrap_bindings(bindings, fake_class)
      (bindings || {}).to_h do |name, value|
        unless name.is_a?(String) || name.is_a?(Symbol)
          raise ArgumentError, "Binding names must be Symbols or Strings, got #{name.inspect}"
        end

        [name.to_s, value.is_a?(fake_class) ? value : fake_class.new(value)]
      end
    end

    def fake_binding(kind, name)
      @bindings[kind].fetch(name.to_s) do
        raise Error, "No #{kind.to_s.upcase} fake configured for binding #{name.to_s.inspect}"
      end
    end

    def budget_violations(max)
      return [] if @leaves.size <= max

      counts = @leaves.map { |leaf| leaf[:op] }.tally.map { |op, n| "#{op}: #{n}" }.join(", ")
      listing = @leaves.map.with_index(1) { |leaf, i| "  #{i}. #{describe(leaf)}" }
      ["Effect budget exceeded: #{@leaves.size} effects, max #{max} (#{counts})", *listing]
    end

    def allowlist_violations(allowed_ops)
      allowed = Array(allowed_ops).map(&:to_s)
      rejected = @leaves.reject { |leaf| allowed.include?(leaf[:op]) }
      return [] if rejected.empty?

      listing = rejected.map { |leaf| "  - #{describe(leaf)}" }
      ["Disallowed effects (allowed: #{allowed.join(", ")}):", *listing]
    end

    def n_plus_one_violations(threshold)
      raise ArgumentError, "n_plus_one_threshold must be at least 2" if threshold < 2

      # Grouped per request: repeating a lookup across requests is not N+1.
      groups = @leaves.reject { |leaf| leaf[:parallel] }.group_by do |leaf|
        signature = n_plus_one_signature(leaf)
        signature && [leaf[:request], signature]
      end

      groups.filter_map do |key, leaves|
        next if key.nil? || leaves.size < threshold

        op = leaves.first[:op]
        hint = D1_READ_OPS.include?(op) ? "batch into one query (e.g. WHERE ... IN) or use c.parallel" : "batch with c.parallel"
        "N+1 detected: #{op} ran #{leaves.size} times sequentially " \
          "(#{key.last.drop(1).join(", ")}); #{hint}"
      end
    end

    # Signature under which sequential effects count as repeats; nil for ops
    # that are not checked (writes).
    def n_plus_one_signature(leaf)
      op = leaf[:op]
      payload = leaf[:payload]
      if D1_READ_OPS.include?(op)
        [op, payload[:binding].to_s, payload[:sql].to_s.gsub(/\s+/, " ").strip]
      elsif BINDING_READ_OPS.include?(op)
        [op, payload[:binding].to_s]
      elsif op == "fetch"
        [op, url_pattern(payload[:url].to_s)]
      end
    end

    # Deep-copy mutable payload containers and strings at record time so later
    # in-place mutations in route code cannot alter recorded telemetry.
    def snapshot(value)
      case value
      when Hash then value.transform_values { |v| snapshot(v) }
      when Array then value.map { |v| snapshot(v) }
      when String then value.dup
      else value
      end
    end

    # Drop the query and collapse ID-like path segments (numbers, UUIDs, long
    # hex digests) so `/users/1` and `/users/2` share one pattern.
    def url_pattern(url)
      uri = URI.parse(url)
      path = uri.path.to_s.gsub(%r{(?<=/)(?:\d+|\h{8}-\h{4}-\h{4}-\h{4}-\h{12}|\h{16,})(?=/|\z)}, ":id")
      port = uri.port && uri.port != uri.default_port ? ":#{uri.port}" : ""
      "#{uri.scheme}://#{uri.host}#{port}#{path}"
    rescue URI::InvalidURIError
      url
    end

    def describe(leaf)
      payload = leaf[:payload].inspect
      payload = "#{payload[0, 200]}..." if payload.length > 200
      "#{leaf[:op]}#{" [parallel ##{leaf[:batch_index]}]" if leaf[:parallel]} #{payload}"
    end
  end

  # Assertion helper for test classes:
  #
  #   include Rutilus::TestAssertions
  #   assert_effects(runner, max: 2, no_n_plus_one: true)
  #
  # Reports through Minitest's `flunk` when available, and otherwise raises
  # EffectBudgetError.
  module TestAssertions
    def assert_effects(runner, max: nil, no_n_plus_one: false, n_plus_one_threshold: 3, allowed_ops: nil)
      runner.assert_effects!(
        max: max,
        no_n_plus_one: no_n_plus_one,
        n_plus_one_threshold: n_plus_one_threshold,
        allowed_ops: allowed_ops
      )
      pass if respond_to?(:pass)
      true
    rescue EffectBudgetError => e
      raise unless respond_to?(:flunk)

      flunk(e.message)
    end
  end
end
