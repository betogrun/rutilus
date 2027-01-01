# frozen_string_literal: true

require "json"

module Rutilus
  # In-memory Sans-I/O executor for fast native CRuby tests without WASM or Wrangler.
  # Mirrors the observable behavior of the Cloudflare Worker host (`worker.ts`).
  class TestRunner
    DEFAULT_MAX_EFFECTS = 64

    # Statuses for which the Fetch API forbids a response body.
    NULL_BODY_STATUSES = [204, 205, 304].freeze

    attr_reader :effects

    def initialize(app, handlers: {}, max_effects: DEFAULT_MAX_EFFECTS)
      @app = app
      @handlers = handlers.transform_keys(&:to_s)
      @max_effects = Integer(max_effects)
      @effects = []
    end

    def request(method, path, headers: {}, body: nil, url: nil)
      active_fiber_id = nil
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

    def execute_effect(op, payload)
      if op == "parallel"
        raw_effects = payload[:effects]
        return raw_effects.transform_values { |e| execute_effect(e[:op], e[:payload]) } if raw_effects.is_a?(Hash)

        return raw_effects.map { |e| execute_effect(e[:op], e[:payload]) }
      end

      handler = @handlers[op]
      raise Error, "No TestRunner handler registered for effect '#{op}'" unless handler

      handler.call(payload)
    end
  end
end
