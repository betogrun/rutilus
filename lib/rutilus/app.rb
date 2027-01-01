# frozen_string_literal: true

require "json"

module Rutilus
  # Main application container with a Hono-inspired routing and middleware DSL.
  # Executes each request inside a Fiber so Sans-I/O effects can pause and resume
  # cleanly across the JS/WASM boundary.
  class App
    HTTP_METHODS = %w[get post put patch delete head options all].freeze

    attr_reader :views

    def initialize(views: nil)
      @router = Router.new
      @middlewares = []
      @not_found_handler = ->(c) { c.not_found }
      @error_handler = ->(_err, c) { c.text("Internal Server Error", status: 500) }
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
    def use(&block)
      raise ArgumentError, "Middleware requires a block" unless block

      @middlewares << block
      self
    end

    # Mount routes from another Rutilus::App under a path prefix.
    def route(prefix, sub_app)
      clean_prefix = prefix.to_s.sub(%r{/*\z}, "")
      sub_app.router.routes.each do |r|
        joined = r.pattern == "/" ? (clean_prefix.empty? ? "/" : clean_prefix) : "#{clean_prefix}#{r.pattern}"
        @router.add(r.method, joined, r.handler)
      end
      self
    end

    def not_found(&block)
      @not_found_handler = block if block
      self
    end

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
      JSON.generate(start(JSON.parse(request_json)))
    end

    def resume_json(fiber_id, result_json)
      result = result_json.nil? || result_json.empty? ? nil : JSON.parse(result_json)
      JSON.generate(resume(fiber_id, result))
    end

    def cancel_json(fiber_id)
      JSON.generate({ cancelled: cancel(fiber_id) })
    end

    protected

    attr_reader :router

    private

    def allocate_fiber_id
      @next_fiber_id += 1
      @next_fiber_id.to_s
    end

    def step_fiber(fiber_id, fiber, *args)
      yielded = fiber.resume(*args)

      if yielded.is_a?(Effect)
        yielded.to_h.merge(fiber_id: fiber_id)
      else
        @fibers.delete(fiber_id)
        normalize_response(yielded).to_h
      end
    rescue StandardError
      @fibers.delete(fiber_id)
      raise
    end

    def dispatch(req)
      match = @router.match(req.method, req.path)
      matched_req = match ? req.with_params(match.params) : req
      ctx = Context.new(matched_req, views: @views)

      endpoint =
        if match
          -> { match.handler.call(ctx) }
        else
          -> { @not_found_handler.call(ctx) }
        end

      chain = @middlewares.reverse.reduce(endpoint) do |nxt, mw|
        -> { mw.call(ctx, nxt) }
      end

      normalize_response(chain.call)
    rescue StandardError => e
      normalize_response(@error_handler.call(e, ctx || Context.new(req, views: @views)))
    end

    def load_initial_views(views)
      if views.is_a?(String)
        Template.load_dir(views)
      elsif views.is_a?(Hash)
        Template.normalize_views(views)
      elsif defined?($rutilus_views) && $rutilus_views.is_a?(Hash)
        Template.normalize_views($rutilus_views)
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
