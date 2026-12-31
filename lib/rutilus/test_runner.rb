# frozen_string_literal: true

module Rutilus
  # In-memory Sans-I/O executor for fast native CRuby tests without WASM or Wrangler.
  class TestRunner
    attr_reader :effects

    def initialize(app, handlers: {})
      @app = app
      @handlers = handlers.transform_keys(&:to_s)
      @effects = []
    end

    def request(method, path, headers: {}, body: nil, url: nil)
      step = @app.start(
        method: method,
        path: path,
        url: url || "https://example.test#{path}",
        headers: headers,
        body: body
      )

      while step[:type] == "effect"
        @effects << { op: step[:op], payload: step[:payload] }
        result = execute_effect(step[:op], step[:payload])
        step = @app.resume(step[:fiber_id], result)
      end

      step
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
