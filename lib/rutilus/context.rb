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

    # Derive a context for a mounted sub-app. The request and the `set`/`get`
    # store are shared with the original context; child views override ancestor views.
    def with_views(views)
      dup.tap { |ctx| ctx.views = @views.merge(views) }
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
    #
    #   c.erb(:index, locals: { ... })        # registered view
    #   c.erb(inline: "<p><%= msg %></p>")    # inline template source
    #
    # Names (Symbol or String) only resolve to registered views and are never
    # evaluated as ERB, so passing an untrusted name cannot execute code. Never
    # build the `inline:` source from untrusted input.
    def erb(name = nil, inline: nil, locals: {}, layout: nil, status: 200, headers: {})
      source = inline.nil? ? fetch_view(name) : inline
      rendered = Template.render(source, locals: locals, context: self)

      if layout
        rendered = Template.render(fetch_view(layout), locals: locals, context: self) do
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

    # Stop the current handler or middleware and respond immediately. Outer
    # middlewares still process the response. A Response is used as is (`status:`
    # and `headers:` are ignored); anything else becomes a plain-text body.
    #
    # This uses `throw`, so `rescue` does not intercept it but `ensure` runs.
    def halt(response_or_body = nil, status: 200, headers: {})
      response =
        if response_or_body.is_a?(Response)
          response_or_body
        else
          text(response_or_body, status: status, headers: headers)
        end

      throw :rutilus_halt, response
    end

    # Source of a partial view: the exact name first, then the "_name" convention.
    def resolve_partial(name)
      key = name.to_s
      directory, separator, basename = key.rpartition("/")

      @views[key] || @views["#{directory}#{separator}_#{basename}"] ||
        raise(Error, "Partial not found: #{name.inspect}")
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

    # The delete, list, and head operations below run in native CRuby
    # (Rutilus::RackAdapter) and, except for list, in TestRunner fakes. The
    # Worker host must implement an op before an app can use it in production.
    def kv_delete(binding, key)
      perform(Effect.new(op: "kv_delete", payload: { binding: binding.to_s, key: key.to_s }))
    end

    def kv_list(binding, prefix: nil, limit: nil, cursor: nil)
      perform(list_effect("kv_list", binding, prefix, limit, cursor))
    end

    def r2_delete(binding, key)
      perform(Effect.new(op: "r2_delete", payload: { binding: binding.to_s, key: key.to_s }))
    end

    def r2_head(binding, key)
      perform(Effect.new(op: "r2_head", payload: { binding: binding.to_s, key: key.to_s }))
    end

    def r2_list(binding, prefix: nil, limit: nil, cursor: nil)
      perform(list_effect("r2_list", binding, prefix, limit, cursor))
    end

    def fetch(url, method: "GET", headers: {}, body: nil)
      perform(Effect.fetch(url: url, method: method, headers: headers, body: body))
    end

    def parallel(effects)
      perform(Effect.parallel(effects))
    end

    # --- Runtime-neutral aliases -----------------------------------------------

    def db_all(binding, sql, params = [])
      d1_all(binding, sql, params)
    end

    def db_first(binding, sql, params = [])
      d1_first(binding, sql, params)
    end

    def db_run(binding, sql, params = [])
      d1_run(binding, sql, params)
    end

    def storage_get(binding, key)
      r2_get(binding, key)
    end

    def storage_put(binding, key, value, content_type: nil)
      r2_put(binding, key, value, content_type: content_type)
    end

    def storage_delete(binding, key)
      r2_delete(binding, key)
    end

    def storage_list(binding, prefix: nil, limit: nil, cursor: nil)
      r2_list(binding, prefix: prefix, limit: limit, cursor: cursor)
    end

    def storage_head(binding, key)
      r2_head(binding, key)
    end

    def storage_stream(binding, key, status: 200, headers: {})
      r2_stream(binding, key, status: status, headers: headers)
    end

    protected

    attr_writer :views

    private

    def list_effect(op, binding, prefix, limit, cursor)
      options = { prefix: prefix, limit: limit, cursor: cursor }.compact
      Effect.new(op: op, payload: { binding: binding.to_s, **options })
    end

    def fetch_view(name)
      @views.fetch(name.to_s) { raise Error, "Template not found: #{name.inspect}" }
    end
  end
end
