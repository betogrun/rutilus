# frozen_string_literal: true

require "json"

module Rutilus
  # Main application container with a Hono-inspired routing and middleware DSL.
  # Executes each request inside a Fiber so Sans-I/O effects can pause and resume
  # cleanly across the JS/WASM boundary.
  class App
    HTTP_METHODS = %w[get post put patch delete head options all].freeze

    # Route handler owned by a mounted sub-app. Keeping the owner lets the route
    # execute inside the sub-app's own middlewares, views, and error handler.
    # `depth` is the number of path segments taken by the mount prefix.
    MountedHandler = Data.define(:app, :handler, :depth)

    # Middleware with its optional path and method filters.
    ScopedMiddleware = Data.define(:block, :scope, :methods) do
      # HEAD is served by GET routes, so GET filters cover it too; otherwise a
      # HEAD request would reach a GET handler without its middleware.
      def applies?(method, path)
        return false if methods && !methods.include?(method) && !(method == "HEAD" && methods.include?("GET"))

        scope.nil? || scope.match?(path)
      end
    end
    private_constant :MountedHandler, :ScopedMiddleware

    # One `prerender` declaration: a literal `path` or a `block` returning paths,
    # both relative to `prefix` (the mount point, empty for this app).
    PrerenderEntry = Data.define(:prefix, :path, :block)

    attr_reader :views

    def initialize(views: nil)
      @router = Router.new
      @middlewares = []
      @prerender_entries = []
      @not_found_handler = ->(c) { c.not_found }
      @method_not_allowed_handler = lambda do |c, allowed|
        c.text("Method Not Allowed", status: 405, headers: { "allow" => allowed.join(", ") })
      end
      @error_handler = nil
      @fibers = {}
      @next_fiber_id = 0
      @views = load_initial_views(views)
    end

    # Register a named ERB view template on this app instance.
    def register_view(name, source)
      @views.merge!(Template.normalize_views(name.to_s => source.to_s))
      self
    end

    HTTP_METHODS.each do |verb|
      define_method(verb) do |pattern, &block|
        raise ArgumentError, "Route '#{pattern}' requires a block" unless block

        @router.add(verb.upcase, pattern, block)
        self
      end
    end

    # Register an onion-style middleware: app.use { |c, nxt| ... nxt.call ... }
    #
    # A route-style pattern and/or `method:` (a name or a list) limit where it
    # runs. In a mounted sub-app the pattern is relative to the mount prefix.
    #
    #   app.use("/admin/*") { |c, nxt| ... }
    #   app.use("/api/*", method: :post) { |c, nxt| ... }
    #   app.use(method: %i[post put]) { |c, nxt| ... }
    def use(pattern = nil, method: nil, &block)
      raise ArgumentError, "Middleware requires a block" unless block

      @middlewares << ScopedMiddleware.new(
        block: block,
        scope: pattern && Router::Scope.new(pattern),
        methods: normalize_method_filter(method)
      )
      self
    end

    # Registered routes, including mounted ones, in matching order.
    def routes
      @router.routes.map { |r| { method: r.method, pattern: r.pattern } }
    end

    # Declare pages to render to static files at build time with
    # `rutilus prerender` (and automatically by `rutilus build`).
    #
    #   app.prerender "/", "/about", "/sitemap.xml"
    #   app.prerender { %w[intro effects].map { |slug| "/docs/#{slug}" } }
    #
    # Literal paths must be concrete; `:param` and `*wildcard` patterns are
    # rejected. A block returns the paths to render and runs only while
    # prerendering, never on the Worker. A block that takes an argument receives
    # the read-only effect executor, to list pages from stored data:
    #
    #   app.prerender do |effects|
    #     rows = effects.call(Rutilus::Effect.d1_all(binding: :DB, sql: "SELECT slug FROM posts"))
    #     rows.map { |row| "/posts/#{row["slug"]}" }
    #   end
    #
    # In a mounted sub-app, paths are relative to the mount prefix. As with
    # routes, declare them before calling `route`.
    def prerender(*paths, &block)
      raise ArgumentError, "prerender requires paths or a block" if paths.empty? && !block

      paths.each do |path|
        @prerender_entries << PrerenderEntry.new(prefix: "", path: normalize_prerender_path(path), block: nil)
      end
      @prerender_entries << PrerenderEntry.new(prefix: "", path: nil, block: block) if block
      self
    end

    # Prerender declarations, including those of mounted sub-apps.
    def prerender_entries
      @prerender_entries.dup
    end

    def prerender?
      !@prerender_entries.empty?
    end

    # The deduplicated paths to prerender, in declaration order, without trailing
    # slashes. `effects:` is passed to blocks that take an argument.
    def resolve_prerender_paths(effects: nil)
      @prerender_entries.flat_map do |entry|
        paths = entry.block ? prerender_block_paths(entry.block, effects) : [entry.path]
        paths.map { |path| join_prerender_path(entry.prefix, path) }
      end.uniq
    end

    # Mount routes from another Rutilus::App under a path prefix.
    #
    # Mounted routes run inside the sub-app's middleware chain, nested within this
    # app's chain. The sub-app's views take precedence over this app's views, and
    # errors go to the sub-app's `on_error` handler, or to this app's when the
    # sub-app does not define one.
    def route(prefix, sub_app)
      clean_prefix = prefix.to_s.sub(%r{/*\z}, "")
      depth = clean_prefix.empty? ? 0 : Router.normalize_path(clean_prefix).count("/")
      sub_app.router.routes.each do |r|
        joined = r.pattern == "/" ? (clean_prefix.empty? ? "/" : clean_prefix) : "#{clean_prefix}#{r.pattern}"
        @router.add(r.method, joined, MountedHandler.new(app: sub_app, handler: r.handler, depth: depth))
      end
      mount_prefix = clean_prefix.empty? ? "" : Router.normalize_path(clean_prefix)
      sub_app.prerender_entries.each do |entry|
        @prerender_entries << entry.with(prefix: "#{mount_prefix}#{entry.prefix}")
      end
      self
    end

    def not_found(&block)
      @not_found_handler = block if block
      self
    end

    # Customize the 405 response, sent when the path matches a route but the
    # method does not. The block receives `(c)` or `(c, allowed_methods)`. The
    # `Allow` header is added to a 405 response that lacks it.
    def method_not_allowed(&block)
      @method_not_allowed_handler = block if block
      self
    end

    # Register the error handler. Its response still travels back through the
    # middlewares surrounding the point of failure, so headers set there apply.
    def on_error(&block)
      @error_handler = block if block
      self
    end

    # Start handling a request inside a new Fiber.
    # Returns a step Hash: either { type: "effect", fiber_id:, op:, payload: }
    # or a final response/directive Hash.
    def start(request_or_hash)
      req = request_or_hash.is_a?(Request) ? request_or_hash : Request.from_h(request_or_hash)
      fiber_id = allocate_fiber_id

      fiber = Fiber.new do
        dispatch(req)
      end

      @fibers[fiber_id] = fiber
      step_fiber(fiber_id, fiber)
    end

    # Resume a suspended request Fiber with the result of its yielded effect.
    def resume(fiber_id, value)
      fiber = @fibers[fiber_id]
      raise Error, "Unknown or completed fiber_id: #{fiber_id}" unless fiber

      step_fiber(fiber_id, fiber, value)
    end

    # Cancel and release a suspended request Fiber (e.g. when the host aborts
    # an effect or hits a safety budget) to prevent isolate memory leaks.
    def cancel(fiber_id)
      !@fibers.delete(fiber_id.to_s).nil?
    end

    # Number of currently suspended request Fibers tracked by this app instance.
    def active_fibers_count
      @fibers.size
    end

    # JSON bridge helpers for the JS/WASM edge host.
    def start_json(request_json)
      serialize_step(start(JSON.parse(request_json)))
    end

    def resume_json(fiber_id, result_json)
      result = result_json.nil? || result_json.empty? ? nil : JSON.parse(result_json)
      serialize_step(resume(fiber_id, result))
    end

    def cancel_json(fiber_id)
      JSON.generate({ cancelled: cancel(fiber_id) })
    end

    protected

    attr_reader :router

    # Run a handler inside this app's middleware chain. Every boundary returns a
    # Response: plain values are normalized and errors are converted in place, so
    # outer middlewares can always rely on the Response API.
    #
    # `fallback` is the enclosing app's error recovery when this app is mounted,
    # and `path` is the request path relative to this app.
    def execute(ctx, handler, fallback: nil, path: ctx.req.path)
      recovery = ->(err) { recover_from(err, ctx, fallback) }
      endpoint = guard(recovery) { call_handler(handler, ctx, recovery, path) }

      applicable = @middlewares.select { |mw| mw.applies?(ctx.req.method, path) }
      chain = applicable.reverse.reduce(endpoint) do |nxt, mw|
        guard(recovery) { mw.block.call(ctx, nxt) }
      end

      chain.call
    end

    private

    def normalize_prerender_path(path)
      unless path.is_a?(String) && path.start_with?("/")
        raise ArgumentError, "Prerender paths must be Strings starting with '/', got #{path.inspect}"
      end

      reject_prerender_pattern(path)
      path.sub(%r{(?<=[^/])/+\z}, "")
    end

    def reject_prerender_pattern(path)
      return unless path.split("/").any? { |segment| segment.start_with?(":", "*") }

      raise ArgumentError, "Prerender paths must be concrete, got the pattern #{path.inspect}"
    end

    def prerender_block_paths(block, effects)
      if !block.arity.zero? && effects.nil?
        raise ArgumentError, "This prerender block takes an argument: pass effects: to resolve_prerender_paths"
      end

      paths = block.arity.zero? ? block.call : block.call(effects)
      raise ArgumentError, "A prerender block must return an Array of paths, got nil" if paths.nil?

      Array(paths).map { |path| normalize_prerender_path(path) }
    end

    def join_prerender_path(prefix, path)
      return path if prefix.empty?

      reject_prerender_pattern(prefix)
      path == "/" ? prefix : "#{prefix}#{path}"
    end

    def allocate_fiber_id
      @next_fiber_id += 1
      @next_fiber_id.to_s
    end

    # Serialize a step for the host. If serialization fails, the host never learns
    # the fiber_id and cannot cancel it, so the suspended Fiber is released here.
    def serialize_step(step)
      serialized = JSON.generate(step)
    ensure
      cancel(step[:fiber_id]) if serialized.nil? && step[:fiber_id]
    end

    def step_fiber(fiber_id, fiber, *args)
      suspended = false
      yielded = fiber.resume(*args)
      return normalize_response(yielded).to_h unless yielded.is_a?(Effect)

      step = yielded.to_h.merge(fiber_id: fiber_id)
      suspended = true
      step
    ensure
      # Runs for every exit path, including non-StandardError exceptions such as
      # SystemStackError, so only cleanly suspended Fibers stay tracked.
      @fibers.delete(fiber_id) unless suspended
    end

    def dispatch(req)
      response =
        begin
          match = @router.match(req.method, req.path)
          ctx = Context.new(match ? req.with_params(match.params) : req, views: @views)
          execute(ctx, match ? match.handler : unmatched_handler(req.path))
        rescue StandardError, ScriptError => e
          recover_from(e, ctx || Context.new(req, views: @views), nil)
        end

      req.method == "HEAD" ? response.without_body : response
    end

    def unmatched_handler(path)
      allowed = @router.allowed_methods(path)
      return @not_found_handler if allowed.empty?

      ->(c) { method_not_allowed_response(c, allowed.freeze) }
    end

    def method_not_allowed_response(ctx, allowed)
      handler = @method_not_allowed_handler
      args = [ctx, allowed]
      args = args.first(handler.arity) if handler.lambda? && handler.arity >= 0

      response = normalize_response(catch(:rutilus_halt) { handler.call(*args) })
      return response unless response.status == 405 && !response.header("allow")

      response.with_header("allow", allowed.join(", "))
    end

    def call_handler(handler, ctx, recovery, path)
      return handler.call(ctx) unless handler.is_a?(MountedHandler)

      sub_ctx = ctx.with_views(handler.app.views)
      normalized_path = Router.normalize_path(path)
      sub_path = "/#{normalized_path.split("/", -1).drop(handler.depth + 1).join("/")}"
      handler.app.execute(sub_ctx, handler.handler, fallback: recovery, path: sub_path)
    end

    def normalize_method_filter(method)
      return nil if method.nil?

      names = Array(method).map { |name| name.to_s.upcase }
      raise ArgumentError, "Middleware method filter cannot be empty" if names.empty?

      names.include?("ALL") ? nil : names.freeze
    end

    # Wrap a block so it always returns a Response, including one thrown by
    # `Context#halt`. ScriptError is included because ERB templates are compiled
    # at render time and may raise SyntaxError.
    def guard(recovery)
      lambda do
        normalize_response(catch(:rutilus_halt) { yield })
      rescue StandardError, ScriptError => e
        recovery.call(e)
      end
    end

    # Convert an error into a Response, trying this app's handler first, then the
    # enclosing app's recovery, and finally the generic response. An error raised
    # by a handler is passed on and keeps the original error as its `cause`.
    def recover_from(err, ctx, fallback)
      if @error_handler
        begin
          return normalize_response(catch(:rutilus_halt) { @error_handler.call(err, ctx) })
        rescue StandardError, ScriptError => handler_error
          err = handler_error
        end
      end

      fallback ? fallback.call(err) : default_error_response(err, ctx)
    end

    # Log the full error for operators while keeping details out of the response.
    def default_error_response(err, ctx)
      warn err.full_message(highlight: false)
      ctx.text("Internal Server Error", status: 500)
    end

    def load_initial_views(views)
      host_views = $rutilus_views if defined?($rutilus_views) && $rutilus_views.is_a?(Hash)

      # The Workers host has no views directory on disk and injects the bundled
      # templates instead, so `views: "views"` works there and in native CRuby.
      if host_views && (views.nil? || (views.is_a?(String) && !Dir.exist?(views)))
        Template.normalize_views(host_views)
      elsif views.is_a?(String)
        Template.load_dir(views)
      elsif views.is_a?(Hash)
        Template.normalize_views(views)
      else
        {}
      end
    end

    def normalize_response(result)
      return result if result.is_a?(Response)

      Response.new(status: 200, headers: { "content-type" => "text/plain; charset=utf-8" }, body: result.to_s)
    end
  end
end
