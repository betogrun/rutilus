# frozen_string_literal: true

require "erb"

module Rutilus
  # Safe-by-default ERB template engine.
  # Automatically HTML-escapes every `<%= ... %>` expression unless explicitly
  # marked as trusted via `raw(...)`.
  module Template
    HTML_ESCAPE_MAP = {
      "&" => "&amp;",
      "<" => "&lt;",
      ">" => "&gt;",
      '"' => "&quot;",
      "'" => "&#39;"
    }.freeze
    HTML_ESCAPE_REGEX = /[&<>"']/

    # Maximum number of compiled templates kept in memory. Bounds the growth
    # caused by dynamically built inline templates.
    DEFAULT_MAX_CACHE_SIZE = 256

    # Marks a template that ran to its end. An explicit `return` skips it.
    RENDER_COMPLETED = Object.new.freeze

    # Compiled templates in least-recently-used order.
    @cache = {}
    @cache_mutex = Mutex.new

    # Marker subclass for HTML strings that have already been escaped or are
    # explicitly trusted by the caller.
    # `Template.escape` and `Template.raw` always return frozen instances so
    # untrusted content cannot be appended to a trusted string in place.
    class SafeString < String; end

    # Custom ERB compiler that wraps `<%= ... %>` outputs in `Template.escape`.
    # The inner parentheses turn the content into a single expression, allowing
    # postfix conditionals such as `<%= "active" if current %>`.
    class SafeCompiler < ERB::Compiler
      def add_insert_cmd(out, content)
        out.push("#{@insert_cmd}(::Rutilus::Template.escape((#{content})))")
      end
    end

    # ERB subclass using SafeCompiler for auto-escaping by default. The compiled
    # source evaluates to `[RENDER_COMPLETED, output]`.
    class SafeERB < ERB
      def set_eoutvar(compiler, eoutvar = "_erbout")
        super
        compiler.post_cmd = ["[::Rutilus::Template::RENDER_COMPLETED, #{eoutvar}]"]
      end

      def make_compiler(trim_mode)
        SafeCompiler.new(trim_mode)
      end
    end

    # Isolated per-render evaluation scope exposing locals and safe helpers.
    class ViewContext
      attr_reader :context

      def initialize(locals: {}, context: nil)
        @context = context
        locals.each do |key, value|
          name = key.to_sym
          define_singleton_method(name) { value }
        end
      end

      def raw(value)
        Template.raw(value)
      end

      def h(value)
        Template.escape(value)
      end

      # Render a registered partial view. Its output is already escaped, so it is
      # returned as trusted HTML. Only the given locals are visible inside it.
      def partial(name, locals: {})
        raise Error, "Cannot render partial #{name.inspect} without a request context" unless @context

        Template.raw(Template.render(@context.resolve_partial(name), locals: locals, context: @context))
      end
    end

    module_function

    # Escape a value for HTML. Already safe strings are never escaped twice.
    def escape(value)
      return raw(value) if value.is_a?(SafeString)

      raw(value.to_s.gsub(HTML_ESCAPE_REGEX, HTML_ESCAPE_MAP))
    end

    # Mark a value as trusted HTML.
    def raw(value)
      return value if value.is_a?(SafeString) && value.frozen?

      SafeString.new(value.to_s).freeze
    end

    # Render an ERB template string with auto-escaping enabled.
    # When rendering a layout, pass a block yielding the inner rendered HTML.
    def render(source, locals: {}, context: nil, &block)
      compiled = compiled_template(source.to_s)
      view = compiled.owner.new(locals: locals, context: context)
      # Bound explicitly so that no local can shadow the compiled method.
      result = compiled.bind_call(view, &block)
      # A `return` inside a template would bypass escaping or yield a silent
      # blank page, whatever the returned value is.
      completed = result.is_a?(Array) && result.length == 2 && RENDER_COMPLETED.equal?(result[0])
      raise LocalJumpError, "unexpected return" unless completed

      result[1]
    end

    # Drop every compiled template.
    def clear_cache!
      @cache_mutex.synchronize { @cache.clear }
    end

    # Number of compiled templates currently cached.
    def cache_size
      @cache_mutex.synchronize { @cache.size }
    end

    # Fetch or build the compiled method for a template source. The lock is not
    # held while rendering, so partials and layouts can re-enter safely.
    def compiled_template(source)
      # A private copy keeps later mutation by the caller away from the key.
      source = source.dup.freeze unless source.frozen?
      # Identical bytes in another encoding compile to a different template.
      key = [source, source.encoding].freeze

      @cache_mutex.synchronize do
        # Reinserting on every hit keeps the Hash ordered by recency.
        compiled = @cache.delete(key) || compile(source)
        # Ruby keeps the first value of `/#{...}/o` for as long as the method
        # lives, so such a method must not be reused by a later render.
        next compiled if once_only?(RubyVM::InstructionSequence.of(compiled).to_a)

        @cache[key] = compiled
        @cache.shift while @cache.size > DEFAULT_MAX_CACHE_SIZE
        compiled
      end
    end

    # Compile a template into a method on its own ViewContext subclass. A
    # SyntaxError propagates to the caller and nothing is cached.
    def compile(source)
      src = SafeERB.new(source, trim_mode: "-", eoutvar: "__rutilus_erbout__").src
      # Open the method after the magic comments, which must stay on top.
      code = src.sub(/^(?!#|$)/) { "def __rutilus_render__\n" } << "\nend\n"
      scope = Class.new(ViewContext)
      # Line -1 offsets the magic comment and the added `def`, so that "(erb):N"
      # in a backtrace is the template line.
      scope.class_eval(code, "(erb)", -1)
      scope.instance_method(:__rutilus_render__)
    end
    # Whether compiled instructions, including those of nested blocks, contain
    # `once`. Reading the instructions avoids false matches in template text and
    # needs no parser library.
    def once_only?(node)
      case node
      when Array then node[0] == :once || node.any? { |child| once_only?(child) }
      when Hash then node.each_value.any? { |child| once_only?(child) }
      else false
      end
    end
    private_class_method :compiled_template, :compile, :once_only?

    # Normalize a views map so both "index" and "index.html.erb" styles work cleanly.
    def normalize_views(views_hash)
      return {} if views_hash.nil?

      views_hash.each_with_object({}) do |(key, source), acc|
        raw_key = key.to_s.sub(%r{\A\./}, "").sub(%r{\A/+}, "")
        acc[raw_key] = source.to_s
        stripped = raw_key.sub(/\.html\.erb\z/, "").sub(/\.erb\z/, "")
        acc[stripped] ||= source.to_s
      end
    end

    # Load all `.erb` templates recursively from a directory (for local CRuby / tests).
    def load_dir(dir_path)
      root = File.expand_path(dir_path.to_s)
      unless Dir.exist?(root)
        raise Error, "Views directory not found: #{root}"
      end

      loaded = {}
      Dir.glob(File.join(root, "**", "*.erb")).sort.each do |file|
        rel = file.delete_prefix("#{root}/")
        loaded[rel] = File.read(file, encoding: "UTF-8")
      end
      normalize_views(loaded)
    end
  end
end
