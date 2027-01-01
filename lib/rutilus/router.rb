# frozen_string_literal: true

module Rutilus
  # Lightweight pattern router supporting static segments, :param captures,
  # and trailing *wildcard captures. Captured values are percent-decoded.
  class Router
    Match = Data.define(:handler, :params)
    Route = Data.define(:method, :pattern, :regex, :param_names, :handler)

    # Order in which allowed methods are reported.
    METHOD_ORDER = %w[GET HEAD POST PUT PATCH DELETE OPTIONS].freeze

    # Marker subclass for route captures already percent-decoded once by the
    # router, so helpers such as `Security.safe_path` do not double-decode them.
    class DecodedParam < String; end

    # Path filter with route pattern syntax, used to scope middleware. It matches
    # the decoded path so that an encoded spelling such as "/%61dmin" cannot slip
    # past a filter while a `:param` or `*wildcard` route still decodes it to
    # "admin". Syntax markers (`:param`, `*wildcard`) are parsed from the raw
    # pattern before decoding static literal segments so encoded characters such
    # as "/%2A" or "/%3A" stay literal.
    class Scope
      def initialize(pattern)
        normalized = Router.normalize_path(pattern).squeeze("/")
        @regex = compile_scope(normalized)
      end

      # "%2F" is tried both as data within a segment (how `:param` sees it) and
      # as a separator (how a `*wildcard` value reads once decoded).
      def match?(path)
        normalized = Router.normalize_path(path)
        [true, false].any? do |keep_separators|
          @regex.match?(canonicalize(normalized, keep_separators: keep_separators))
        end
      end

      private

      def compile_scope(pattern)
        return %r{\A/\z} if pattern == "/"

        segments = pattern.split("/", -1).drop(1)
        parts = []

        segments.each_with_index do |seg, idx|
          if seg.start_with?("*")
            unless idx == segments.length - 1
              raise ArgumentError, "Wildcard segment '#{seg}' must be the last segment in '#{pattern}'"
            end

            parts << "(?:/(.*))?"
          elsif seg.start_with?(":")
            name = seg[1..]
            raise ArgumentError, "Empty parameter name in '#{pattern}'" if name.empty?

            parts << "/([^/]+)"
          else
            literal = canonicalize(seg, keep_separators: true)
            parts << "/#{Regexp.escape(literal)}"
          end
        end

        Regexp.new("\\A#{parts.join}\\z", Regexp::MULTILINE)
      end

      def canonicalize(path, keep_separators:)
        decoded = path.b.gsub(/%(\h\h)?/) do
          hex = Regexp.last_match(1)
          next(keep_separators ? "%25" : "%") unless hex

          byte = hex.hex.chr
          keep_separators && (byte == "/" || byte == "%") ? "%#{hex.upcase}" : byte
        end
        decoded.force_encoding(Encoding::UTF_8).scrub.squeeze("/")
      end
    end

    # Decode "%XX" sequences in a path component. Unlike form decoding, "+" stays
    # "+". Stray "%" characters are kept and invalid UTF-8 is replaced.
    def self.decode_path_component(value)
      decoded = value.b.gsub(/%\h\h/) { |escape| escape[1, 2].hex.chr }.force_encoding(Encoding::UTF_8).scrub
      DecodedParam.new(decoded).freeze
    end

    def self.normalize_path(path)
      str = path.to_s
      return "/" if str.empty?

      str = "/#{str}" unless str.start_with?("/")
      str
    end

    # Compile a normalized pattern into `[regex, param_names]`.
    def self.compile_pattern(pattern)
      return [%r{\A/\z}, []] if pattern == "/"

      segments = pattern.split("/", -1).drop(1)
      param_names = []
      parts = []

      segments.each_with_index do |seg, idx|
        if seg.start_with?("*")
          unless idx == segments.length - 1
            raise ArgumentError, "Wildcard segment '#{seg}' must be the last segment in '#{pattern}'"
          end

          name = seg[1..]
          name = "wildcard" if name.empty?
          param_names << name
          # Allow matching both /prefix/ and /prefix/a/b/c cleanly.
          parts << "(?:/(.*))?"
        elsif seg.start_with?(":")
          name = seg[1..]
          raise ArgumentError, "Empty parameter name in '#{pattern}'" if name.empty?

          param_names << name
          parts << "/([^/]+)"
        else
          parts << "/#{Regexp.escape(seg)}"
        end
      end

      # MULTILINE lets a wildcard span newlines decoded from "%0A".
      regex = Regexp.new("\\A#{parts.join}\\z", Regexp::MULTILINE)
      [regex, param_names]
    end

    def initialize
      @routes = []
    end

    def add(method, pattern, handler)
      normalized_method = method.to_s.upcase
      normalized_pattern = self.class.normalize_path(pattern)
      regex, param_names = self.class.compile_pattern(normalized_pattern)
      @routes << Route.new(
        method: normalized_method,
        pattern: normalized_pattern,
        regex: regex,
        param_names: param_names,
        handler: handler
      )
    end

    # Find the first registered route for the method and path. HEAD requests prefer
    # an explicit HEAD route and otherwise resolve exactly like GET requests.
    def match(method, path)
      normalized_method = method.to_s.upcase
      normalized_path = self.class.normalize_path(path)

      if normalized_method == "HEAD"
        find_route(%w[HEAD], normalized_path) || find_route(%w[GET ALL], normalized_path)
      else
        find_route([normalized_method, "ALL"], normalized_path)
      end
    end

    # Methods that `match` would accept for this path, in METHOD_ORDER (others
    # follow alphabetically). An ALL route accepts every method.
    def allowed_methods(path)
      normalized_path = self.class.normalize_path(path)
      methods = @routes.filter_map { |route| route.method if route.regex.match?(normalized_path) }
      return METHOD_ORDER.dup if methods.include?("ALL")

      methods << "HEAD" if methods.include?("GET")
      methods.uniq.sort_by { |name| [METHOD_ORDER.index(name) || METHOD_ORDER.size, name] }
    end

    def routes
      @routes.dup
    end

    private

    def find_route(methods, normalized_path)
      @routes.each do |route|
        next unless methods.include?(route.method)

        md = route.regex.match(normalized_path)
        next unless md

        params = {}
        route.param_names.each_with_index do |name, idx|
          params[name] = self.class.decode_path_component(md[idx + 1].to_s)
        end
        return Match.new(handler: route.handler, params: params)
      end

      nil
    end
  end
end
