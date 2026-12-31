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
      uri = raw_url.empty? ? nil : URI.parse(raw_url)

      path = data[:path] || (uri ? uri.path : "/")
      path = "/" if path.nil? || path.empty?

      query =
        if data[:query].is_a?(Hash)
          data[:query].transform_keys(&:to_s)
        elsif uri && uri.query
          URI.decode_www_form(uri.query).to_h
        else
          {}
        end

      new(
        method: (data[:method] || "GET").to_s.upcase,
        url: raw_url.empty? ? path : raw_url,
        path: path,
        headers: data[:headers] || {},
        query: query,
        params: data[:params] || {},
        body: data[:body]
      )
    end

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
