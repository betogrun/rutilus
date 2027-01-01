# frozen_string_literal: true

module Rutilus
  # Represents either a buffered HTTP response or a zero-copy host directive
  # (such as streaming an object directly from Cloudflare R2).
  class Response
    # Header names must be RFC 9110 tokens.
    HEADER_NAME_REGEX = /\A[a-zA-Z0-9!#$%&'*+\-.^_`|~]+\z/

    # Control characters (CR, LF, NUL, ...). HTAB is legal in a field value.
    INVALID_HEADER_VALUE_REGEX = /[\x00-\x08\x0A-\x1F\x7F]/n

    attr_reader :status, :headers, :body, :directive

    # Return `value`, or raise ArgumentError if it cannot be sent in a header.
    def self.validate_header_value!(value)
      if value.b.match?(INVALID_HEADER_VALUE_REGEX)
        raise ArgumentError, "Invalid header value: CR, LF, NUL, and other control characters are not permitted"
      end

      value
    end

    def initialize(status: 200, headers: {}, body: "", directive: nil)
      @status = Integer(status)
      @headers = headers.each_with_object({}) do |(k, v), acc|
        name = validate_header_name!(k.to_s).downcase
        acc[name] = validate_header_value!(v.to_s)
      end.freeze
      @body = body.to_s
      @directive = directive
    end

    def self.r2_stream(binding:, key:, status: 200, headers: {})
      new(
        status: status,
        headers: headers,
        body: "",
        directive: {
          type: "r2_stream",
          binding: binding.to_s,
          key: key.to_s
        }
      )
    end

    def header(name)
      @headers[name.to_s.downcase]
    end

    def with_header(name, value)
      normalized_name = validate_header_name!(name.to_s).downcase
      self.class.new(
        status: @status,
        headers: @headers.merge(normalized_name => validate_header_value!(value.to_s)),
        body: @body,
        directive: @directive
      )
    end

    # Copy of this response with an empty body, keeping the status and headers.
    # Host directives are preserved because the host decides what to send.
    def without_body
      self.class.new(status: @status, headers: @headers, body: "", directive: @directive)
    end

    def to_h
      if @directive
        @directive.merge(status: @status, headers: @headers)
      else
        {
          type: "response",
          status: @status,
          headers: @headers,
          body: @body
        }
      end
    end

    private

    def validate_header_name!(name)
      return name if name.match?(HEADER_NAME_REGEX)

      raise ArgumentError, "Invalid header name: #{name.inspect} is not an RFC 9110 token"
    end

    def validate_header_value!(value)
      self.class.validate_header_value!(value)
    end
  end
end
