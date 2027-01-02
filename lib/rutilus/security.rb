# frozen_string_literal: true

module Rutilus
  # Security helpers for safely handling untrusted request inputs.
  module Security
    module_function

    # Safely joins an untrusted relative path under a fixed prefix (for example,
    # an R2 bucket prefix like "public"). Returns nil if the input attempts path
    # traversal, uses backslashes, contains null bytes, or has invalid encoding.
    #
    # Captures produced by `Rutilus::Router` (`Router::DecodedParam`) are already
    # percent-decoded once and are not decoded a second time unless `decode: true`
    # is passed explicitly.
    def safe_path(prefix, untrusted_path, decode: nil)
      raw = untrusted_path.to_s
      return nil if raw.include?("\0") || raw.include?("\\")

      already_decoded = defined?(Router::DecodedParam) && untrusted_path.is_a?(Router::DecodedParam)
      should_decode = decode.nil? ? !already_decoded : decode
      decoded = should_decode ? decode_percent_encoding(raw) : raw
      return nil if decoded.include?("\0") || decoded.include?("\\")

      segments = decoded.split("/", -1).reject(&:empty?)
      return nil if segments.any? { |seg| seg == "." || seg == ".." }

      clean_prefix = prefix.to_s.gsub(%r{\A/+|/+\z}, "")
      return segments.join("/") if clean_prefix.empty?
      return clean_prefix if segments.empty?

      "#{clean_prefix}/#{segments.join("/")}"
    rescue ArgumentError
      nil
    end

    # Strict RFC 3986 percent-decoding with the semantics of
    # `URI.decode_uri_component`, without loading `uri` (slow to boot on WASM).
    # "+" stays "+", a malformed escape raises ArgumentError, and the resulting
    # UTF-8 string is not scrubbed.
    def decode_percent_encoding(value)
      raise ArgumentError, "invalid %-encoding (#{value})" if value.match?(/%(?!\h\h)/)

      value.b.gsub(/%\h\h/) { |escape| escape[1, 2].hex.chr }.force_encoding(Encoding::UTF_8)
    end
    private_class_method :decode_percent_encoding
  end

  # Built-in security middlewares designed to be zero-dependency and edge-safe.
  module Middleware
    DEFAULT_SECURE_HEADERS = {
      "x-content-type-options" => "nosniff",
      "x-frame-options" => "DENY",
      "referrer-policy" => "strict-origin-when-cross-origin"
    }.freeze

    module_function

    # Returns an onion middleware proc that applies standard HTTP security headers
    # without overwriting headers explicitly set by the route handler.
    #
    # Usage:
    #   app.use(&Rutilus::Middleware.secure_headers)
    #   app.use(&Rutilus::Middleware.secure_headers(csp: "default-src 'self'"))
    def secure_headers(csp: nil, overrides: {})
      headers = DEFAULT_SECURE_HEADERS.dup
      headers["content-security-policy"] = csp if csp
      overrides.each { |k, v| headers[k.to_s.downcase] = v.to_s }
      frozen_headers = headers.freeze

      lambda do |_c, nxt|
        res = nxt.call
        frozen_headers.each do |name, value|
          res = res.with_header(name, value) unless res.header(name)
        end
        res
      end
    end
  end
end
