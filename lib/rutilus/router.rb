# frozen_string_literal: true

module Rutilus
  # Lightweight pattern router supporting static segments, :param captures,
  # and trailing *wildcard captures.
  class Router
    Match = Data.define(:handler, :params)
    Route = Data.define(:method, :pattern, :regex, :param_names, :handler)

    def initialize
      @routes = []
    end

    def add(method, pattern, handler)
      normalized_method = method.to_s.upcase
      normalized_pattern = normalize_path(pattern)
      regex, param_names = compile_pattern(normalized_pattern)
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
      normalized_path = normalize_path(path)

      if normalized_method == "HEAD"
        find_route(%w[HEAD], normalized_path) || find_route(%w[GET ALL], normalized_path)
      else
        find_route([normalized_method, "ALL"], normalized_path)
      end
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
          params[name] = md[idx + 1].to_s
        end
        return Match.new(handler: route.handler, params: params)
      end

      nil
    end

    def normalize_path(path)
      str = path.to_s
      return "/" if str.empty?

      str = "/#{str}" unless str.start_with?("/")
      str
    end

    def compile_pattern(pattern)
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

      regex = Regexp.new("\\A#{parts.join}\\z")
      [regex, param_names]
    end
  end
end
