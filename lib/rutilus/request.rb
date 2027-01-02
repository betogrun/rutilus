# frozen_string_literal: true

require "json"

module Rutilus
  # Immutable HTTP request representation passed into route handlers.
  class Request
    FORM_CONTENT_TYPE = "application/x-www-form-urlencoded"
    NO_VALUES = [].freeze
    private_constant :FORM_CONTENT_TYPE, :NO_VALUES

    attr_reader :method, :url, :path, :headers, :query, :params, :body

    def self.from_h(hash)
      data = hash.transform_keys(&:to_sym)
      raw_url = data[:url].to_s
      raw_path = data[:path].to_s
      url_path, url_query = split_target(raw_url, strip_authority: true)
      path, path_query = split_target(raw_path, strip_authority: false)

      path = url_path if path.empty?
      path = "/" if path.empty?

      query =
        if data[:query].is_a?(Hash)
          data[:query]
        else
          parse_query(url_query.empty? ? path_query : url_query)
        end

      new(
        method: (data[:method] || "GET").to_s.upcase,
        url: [raw_url, raw_path, path].find { |candidate| !candidate.empty? },
        path: path,
        headers: data[:headers] || {},
        query: query,
        params: data[:params] || {},
        body: data[:body]
      )
    end

    # Split a URL or request path into its path and raw query string. This is
    # deliberately lenient: `URI.parse` raises on targets that clients do send,
    # such as "/100%" or "/a|b".
    def self.split_target(target, strip_authority:)
      before_query, _, query = target.partition("#").first.partition("?")
      path = strip_authority ? before_query.sub(%r{\A(?:[a-zA-Z][a-zA-Z0-9+.-]*:)?//[^/]*}, "") : before_query
      [path, query]
    end

    # Parse a query string or urlencoded form body without raising on malformed
    # input. Returns every value of each key, in order of appearance.
    def self.parse_query(query)
      query.split("&").each_with_object({}) do |pair, acc|
        next if pair.empty?

        key, _, value = pair.partition("=")
        (acc[decode_query_component(key)] ||= []) << decode_query_component(value)
      end
    end

    # Decode a query component like browsers do, keeping stray "%" characters as
    # literals and replacing invalid UTF-8 sequences.
    def self.decode_query_component(value)
      decoded = value.scrub.b.gsub(/\+|%\h\h/) { |token| token == "+" ? " " : token[1, 2].hex.chr }
      decoded.force_encoding(Encoding::UTF_8).scrub
    end

    private_class_method :split_target, :parse_query, :decode_query_component

    # `query` maps each name to a value, or to an Array of repeated values.
    def initialize(method:, url:, path:, headers: {}, query: {}, params: {}, body: nil)
      @method = method.to_s.upcase.freeze
      @url = url.to_s.freeze
      @path = path.to_s.freeze
      @headers = headers.each_with_object({}) { |(k, v), acc| acc[k.to_s.downcase] = v.to_s }.freeze
      @query_all = multi_map(query)
      @query = last_values(@query_all)
      @params = params.transform_keys(&:to_s).freeze
      @body = body
    end

    def header(name)
      @headers[name.to_s.downcase]
    end

    def param(name)
      @params[name.to_s]
    end

    # The last value of a query parameter, or nil when it is absent.
    def query_param(name)
      @query[name.to_s]
    end

    # Every value of a repeated query parameter, in order.
    def queries(name)
      @query_all.fetch(name.to_s, NO_VALUES)
    end

    # Fields of an urlencoded body; the last value wins for repeated names. A
    # body declared with any other content type yields no fields.
    def form
      @form ||= last_values(form_all)
    end

    def form_param(name)
      form[name.to_s]
    end

    # Every value of a repeated form field (such as checkboxes), in order.
    def form_values(name)
      form_all.fetch(name.to_s, NO_VALUES)
    end

    # Cookies sent in the `Cookie` header. Values are not percent-decoded, and
    # the first occurrence wins when a name is repeated.
    def cookies
      @cookies ||= parse_cookies(header("cookie").to_s.scrub)
    end

    def cookie(name)
      cookies[name.to_s]
    end

    def json
      return nil if @body.nil? || @body.empty?

      @json ||= JSON.parse(@body)
    end

    def with_params(new_params)
      self.class.new(
        method: @method,
        url: @url,
        path: @path,
        headers: @headers,
        query: @query_all,
        params: new_params,
        body: @body
      )
    end

    private

    def multi_map(source)
      source.each_with_object({}) do |(key, value), acc|
        values = value.is_a?(Array) ? value.map { |v| v.to_s.dup.freeze } : [value.to_s.dup.freeze]
        acc[key.to_s] = values.freeze unless values.empty?
      end.freeze
    end

    def last_values(multi)
      multi.transform_values(&:last).freeze
    end

    def form_all
      @form_all ||= multi_map(form_body? ? self.class.send(:parse_query, utf8_body) : {})
    end

    def form_body?
      return false if @body.nil? || @body.empty?

      type = header("content-type").to_s.scrub.split(";", 2).first.to_s.strip.downcase
      type.empty? || type == FORM_CONTENT_TYPE
    end

    # Hosts may hand over a binary body, and splitting invalid UTF-8 raises.
    def utf8_body
      @body.to_s.dup.force_encoding(Encoding::UTF_8).scrub
    end

    def parse_cookies(header_value)
      header_value.split(";").each_with_object({}) do |pair, acc|
        name, separator, value = pair.partition("=")
        name = name.strip
        next if separator.empty? || name.empty?

        value = value.strip
        value = value[1...-1] if value.length >= 2 && value.start_with?('"') && value.end_with?('"')
        acc[name] ||= value.freeze
      end.freeze
    end
  end
end
