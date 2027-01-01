# frozen_string_literal: true

require "json"

module Rutilus
  # Request context passed to middlewares and route handlers.
  # Provides response helpers and Sans-I/O effect primitives.
  class Context
    attr_reader :req

    def initialize(req, views: {})
      @req = req
      @views = views
      @store = {}
    end

    def set(key, value)
      @store[key.to_sym] = value
    end

    def get(key)
      @store[key.to_sym]
    end

    # --- Response builders ---------------------------------------------------

    def text(body, status: 200, headers: {})
      Response.new(
        status: status,
        headers: { "content-type" => "text/plain; charset=utf-8" }.merge(headers),
        body: body.to_s
      )
    end

    def html(body, status: 200, headers: {})
      Response.new(
        status: status,
        headers: { "content-type" => "text/html; charset=utf-8" }.merge(headers),
        body: body.to_s
      )
    end

    # Render an ERB template with automatic HTML escaping for `<%= ... %>`.
    # Symbols look up registered views by name (e.g. `:index`); Strings resolve
    # against registered views first and otherwise render as inline ERB.
    def erb(template_or_name, locals: {}, layout: nil, status: 200, headers: {})
      source = resolve_template(template_or_name)
      rendered = Template.render(source, locals: locals, context: self)

      if layout
        layout_source = resolve_template(layout)
        rendered = Template.render(layout_source, locals: locals, context: self) do
          Template.raw(rendered)
        end
      end

      html(rendered, status: status, headers: headers)
    end

    def json(data, status: 200, headers: {})
      Response.new(
        status: status,
        headers: { "content-type" => "application/json; charset=utf-8" }.merge(headers),
        body: JSON.generate(data)
      )
    end

    def redirect(location, status: 302, headers: {})
      Response.new(
        status: status,
        headers: { "location" => location.to_s }.merge(headers),
        body: ""
      )
    end

    def not_found(body = "Not Found")
      text(body, status: 404)
    end

    # Zero-copy directive: instructs the edge host to stream directly from R2.
    def r2_stream(binding, key, status: 200, headers: {})
      Response.r2_stream(binding: binding, key: key, status: status, headers: headers)
    end

    # Safely joins an untrusted path under a fixed prefix, returning nil on
    # traversal attempts (e.g. "..", null bytes, or backslashes).
    def safe_path(prefix, untrusted_path)
      Security.safe_path(prefix, untrusted_path)
    end

    # --- Sans-I/O effect helpers (yield to the host via Fiber) ---------------

    def perform(effect)
      Fiber.yield(effect)
    end

    def d1_all(binding, sql, params = [])
      perform(Effect.d1_all(binding: binding, sql: sql, params: params))
    end

    def d1_first(binding, sql, params = [])
      perform(Effect.d1_first(binding: binding, sql: sql, params: params))
    end

    def d1_run(binding, sql, params = [])
      perform(Effect.d1_run(binding: binding, sql: sql, params: params))
    end

    def kv_get(binding, key, format: :text)
      perform(Effect.kv_get(binding: binding, key: key, format: format))
    end

    def kv_put(binding, key, value, ttl: nil)
      perform(Effect.kv_put(binding: binding, key: key, value: value, ttl: ttl))
    end

    def r2_get(binding, key)
      perform(Effect.r2_get(binding: binding, key: key))
    end

    def r2_put(binding, key, value, content_type: nil)
      perform(Effect.r2_put(binding: binding, key: key, value: value, content_type: content_type))
    end

    def fetch(url, method: "GET", headers: {}, body: nil)
      perform(Effect.fetch(url: url, method: method, headers: headers, body: body))
    end

    def parallel(effects)
      perform(Effect.parallel(effects))
    end

    private

    def resolve_template(template_or_name)
      if template_or_name.is_a?(Symbol)
        key = template_or_name.to_s
        return @views[key] if @views.key?(key)

        raise Error, "Template not found: :#{key}"
      end

      str = template_or_name.to_s
      return @views[str] if @views.key?(str)

      str
    end
  end
end
