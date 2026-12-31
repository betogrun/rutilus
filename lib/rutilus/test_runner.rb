# frozen_string_literal: true

module Rutilus
  # In-memory Sans-I/O executor for fast native CRuby tests without WASM or Wrangler.
  class TestRunner
    DEFAULT_MAX_EFFECTS = 64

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
        effect_count += 1
        if effect_count > @max_effects
          raise Error, "Effect limit exceeded (#{@max_effects} effects per request)"
        end

        @effects << { op: step[:op], payload: step[:payload] }
        result = execute_effect(step[:op], step[:payload])
        step = @app.resume(active_fiber_id, result)
        active_fiber_id = nil unless step[:type] == "effect"
      end

      step
    ensure
      @app.cancel(active_fiber_id) if active_fiber_id
    end

    def get(path, **kwargs)
      request("GET", path, **kwargs)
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
