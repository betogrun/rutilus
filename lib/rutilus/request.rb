# frozen_string_literal: true

require "json"
require "uri"

module Rutilus
  # Immutable HTTP request representation passed into route handlers.
  class Request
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
          data[:query].transform_keys(&:to_s)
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

    # Parse a query string without raising on malformed input. When a key is
    # repeated, the last value wins.
    def self.parse_query(query)
      query.split("&").each_with_object({}) do |pair, acc|
        next if pair.empty?

        key, _, value = pair.partition("=")
        acc[decode_query_component(key)] = decode_query_component(value)
      end
    end

    # Decode a query component like browsers do, keeping stray "%" characters as
    # literals and replacing invalid UTF-8 sequences.
    def self.decode_query_component(value)
      URI.decode_www_form_component(value.scrub.gsub(/%(?!\h\h)/, "%25")).scrub
    end

    private_class_method :split_target, :parse_query, :decode_query_component

    def initialize(method:, url:, path:, headers: {}, query: {}, params: {}, body: nil)
      @method = method.to_s.upcase.freeze
      @url = url.to_s.freeze
      @path = path.to_s.freeze
      @headers = headers.each_with_object({}) { |(k, v), acc| acc[k.to_s.downcase] = v.to_s }.freeze
      @query = query.transform_keys(&:to_s).freeze
      @params = params.transform_keys(&:to_s).freeze
      @body = body
    end

    def header(name)
      @headers[name.to_s.downcase]
    end

    def param(name)
      @params[name.to_s]
    end

    def query_param(name)
      @query[name.to_s]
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
        query: @query,
        params: new_params,
        body: @body
      )
    end
  end
end
