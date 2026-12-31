# frozen_string_literal: true

module Rutilus
  # Represents either a buffered HTTP response or a zero-copy host directive
  # (such as streaming an object directly from Cloudflare R2).
  class Response
    attr_reader :status, :headers, :body, :directive

    def initialize(status: 200, headers: {}, body: "", directive: nil)
      @status = Integer(status)
      @headers = headers.each_with_object({}) do |(k, v), acc|
        name = validate_header_token!(k.to_s.downcase, "header name")
        value = validate_header_token!(v.to_s, "header value")
        acc[name] = value
      end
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
      self.class.new(
        status: @status,
        headers: @headers.merge(name.to_s.downcase => value.to_s),
        body: @body,
        directive: @directive
      )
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

    def validate_header_token!(value, label)
      if value.include?("\r") || value.include?("\n") || value.include?("\0")
        raise ArgumentError, "Invalid #{label}: CR, LF, and NUL characters are not permitted"
      end

      value
    end
  end
end
