# frozen_string_literal: true

module Rutilus
  # Pure Sans-I/O effect descriptor yielded by a request Fiber.
  # The edge host (or local test runner) executes the effect and resumes
  # the Fiber with the result.
  Effect = Data.define(:op, :payload) do
    def to_h
      { type: "effect", op: op.to_s, payload: payload }
    end

    def self.d1_all(binding:, sql:, params: [])
      new(op: "d1_all", payload: { binding: binding.to_s, sql: sql, params: params })
    end

    def self.d1_first(binding:, sql:, params: [])
      new(op: "d1_first", payload: { binding: binding.to_s, sql: sql, params: params })
    end

    def self.d1_run(binding:, sql:, params: [])
      new(op: "d1_run", payload: { binding: binding.to_s, sql: sql, params: params })
    end

    def self.kv_get(binding:, key:, format: :text)
      new(op: "kv_get", payload: { binding: binding.to_s, key: key.to_s, format: format.to_s })
    end

    def self.kv_put(binding:, key:, value:, ttl: nil)
      payload = { binding: binding.to_s, key: key.to_s, value: value }
      payload[:ttl] = ttl unless ttl.nil?
      new(op: "kv_put", payload: payload)
    end

    def self.r2_get(binding:, key:)
      new(op: "r2_get", payload: { binding: binding.to_s, key: key.to_s })
    end

    def self.r2_put(binding:, key:, value:, content_type: nil)
      payload = { binding: binding.to_s, key: key.to_s, value: value }
      payload[:content_type] = content_type unless content_type.nil?
      new(op: "r2_put", payload: payload)
    end

    def self.fetch(url:, method: "GET", headers: {}, body: nil)
      payload = { url: url.to_s, method: method.to_s.upcase, headers: headers }
      payload[:body] = body unless body.nil?
      new(op: "fetch", payload: payload)
    end

    def self.parallel(effects)
      serialized =
        case effects
        when Hash
          effects.transform_values(&:to_h)
        when Array
          effects.map(&:to_h)
        else
          raise ArgumentError, "parallel expects a Hash or Array of Rutilus::Effect"
        end
      new(op: "parallel", payload: { effects: serialized })
    end
  end
end
