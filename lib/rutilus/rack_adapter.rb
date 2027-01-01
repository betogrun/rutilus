# frozen_string_literal: true

require "json"
require "monitor"
require_relative "error"
require_relative "security"
require_relative "local_effects"
require_relative "response"

module Rutilus
  # Rack application that runs a Rutilus::App on native CRuby, mirroring the
  # Cloudflare Worker host (`worker.ts`).
  #
  #   # config.ru
  #   run Rutilus::RackAdapter.new(APP, public_dir: "public")
  #
  # Response header names are lowercase and a repeated `set-cookie` is an Array,
  # as Rack 3 requires (newline-joined on Rack 2).
  class RackAdapter
    DEFAULT_MAX_EFFECTS = 64
    DEFAULT_MAX_BODY_BYTES = 1024 * 1024

    NULL_BODY_STATUSES = [204, 205, 304].freeze

    MIME_TYPES = {
      ".html" => "text/html; charset=utf-8", ".htm" => "text/html; charset=utf-8",
      ".css" => "text/css; charset=utf-8", ".js" => "text/javascript; charset=utf-8",
      ".mjs" => "text/javascript; charset=utf-8", ".json" => "application/json; charset=utf-8",
      ".map" => "application/json; charset=utf-8", ".txt" => "text/plain; charset=utf-8",
      ".md" => "text/markdown; charset=utf-8", ".csv" => "text/csv; charset=utf-8",
      ".xml" => "application/xml", ".svg" => "image/svg+xml", ".png" => "image/png",
      ".jpg" => "image/jpeg", ".jpeg" => "image/jpeg", ".gif" => "image/gif",
      ".webp" => "image/webp", ".avif" => "image/avif", ".ico" => "image/x-icon",
      ".woff" => "font/woff", ".woff2" => "font/woff2", ".ttf" => "font/ttf",
      ".wasm" => "application/wasm", ".pdf" => "application/pdf", ".mp4" => "video/mp4",
      ".webm" => "video/webm", ".mp3" => "audio/mpeg", ".webmanifest" => "application/manifest+json"
    }.freeze

    # Rack body that streams an IO in chunks and closes it.
    class IOBody
      CHUNK_BYTES = 64 * 1024

      def initialize(io)
        @io = io
      end

      def each
        while (chunk = @io.read(CHUNK_BYTES))
          yield chunk
        end
      end

      def close
        @io.close unless @io.closed?
      end
    end
    private_constant :IOBody

    def initialize(app, effects: nil, handlers: {}, max_effects: DEFAULT_MAX_EFFECTS, public_dir: nil,
                   max_body_bytes: DEFAULT_MAX_BODY_BYTES)
      @app = app
      @effects = effects || LocalEffects.new
      @handlers = handlers
      @max_effects = Integer(max_effects)
      @max_body_bytes = Integer(max_body_bytes)
      @public_dir = public_dir && File.expand_path(public_dir)
      # App is not thread-safe. Like a Worker isolate, run Ruby one step at a
      # time while effects of different requests still proceed concurrently.
      @lock = Monitor.new
    end

    def call(env)
      method = env["REQUEST_METHOD"].to_s.upcase
      path = normalize_path(utf8(env["PATH_INFO"]))

      serve_static(method, path) || dispatch(env, method, path)
    rescue StandardError, ScriptError, SystemStackError => e
      (env["rack.errors"] || $stderr).puts("[rutilus] Unhandled error: #{e.full_message(highlight: false)}")
      plain(500, "Internal Server Error", env["REQUEST_METHOD"])
    end

    private

    def dispatch(env, method, path)
      body = read_body(env, method)
      return plain(413, "Payload Too Large", method) if body == :too_large

      request = { method: method, url: request_url(env, path), path: path, headers: request_headers(env), body: body }
      build_response(run_app(JSON.generate(request)), method)
    end

    # Drive the Fiber loop over the same JSON boundary the Worker host uses.
    def run_app(request_json)
      fiber_id = nil
      effect_count = 0
      step = JSON.parse(@lock.synchronize { @app.start_json(request_json) })

      while step["type"] == "effect"
        fiber_id = step["fiber_id"]
        effect_count += LocalEffects.count(step["op"], step["payload"])
        raise Error, "Effect limit exceeded (#{@max_effects} effects per request)" if effect_count > @max_effects

        result = @handlers.empty? ? @effects.call(step) : @effects.call(step, handlers: @handlers)
        result_json = JSON.generate(result)
        step = JSON.parse(@lock.synchronize { @app.resume_json(fiber_id, result_json) })
        fiber_id = nil unless step["type"] == "effect"
      end

      step
    ensure
      @lock.synchronize { @app.cancel(fiber_id) } if fiber_id
    end

    def build_response(step, method)
      status = step["status"]
      return stream_response(step, method) if step["type"] == "r2_stream"

      headers = response_headers(step["headers"])
      body = step["body"].to_s

      if NULL_BODY_STATUSES.include?(status)
        headers.delete("content-type") unless status == 205
        headers.delete("content-length")
        headers["content-length"] = "0" if status == 205
        return [status, headers, []]
      end

      # The app has already dropped a HEAD body, so its length is unknown here.
      return [status, headers, []] if method == "HEAD"

      headers["content-length"] = body.bytesize.to_s
      [status, headers, [body]]
    end

    def stream_response(step, method)
      object = @effects.r2_stream(step["binding"], step["key"])
      return plain(404, "Not Found", method) unless object

      streaming = false
      headers = response_headers(step["headers"])
      status = step["status"]
      # Stored metadata never went through Response, so validate it here.
      content_type = object.http_metadata["contentType"]
      headers["content-type"] ||= Response.validate_header_value!(content_type.to_s) if content_type
      headers["etag"] ||= Response.validate_header_value!(%("#{object.etag}")) if object.etag
      headers["content-length"] = object.size.to_s

      if method == "HEAD" || NULL_BODY_STATUSES.include?(status)
        headers.delete("content-type") if [204, 304].include?(status)
        headers.delete("content-length") if [204, 304].include?(status)
        headers["content-length"] = "0" if status == 205
        return [status, headers, []]
      end

      streaming = true
      [status, headers, IOBody.new(object.io)]
    ensure
      # Unless the response body now owns the IO, close it (also on errors).
      object.io.close if object && !streaming
    end

    def response_headers(source)
      headers = source.to_h.except("transfer-encoding", "status")
      cookie = headers["set-cookie"]
      headers["set-cookie"] = rack2? ? cookie.join("\n") : cookie if cookie.is_a?(Array)
      headers
    end

    def rack2?
      defined?(::Rack.release) && ::Rack.release.to_s.start_with?("2.")
    end

    def plain(status, message, method)
      headers = { "content-type" => "text/plain; charset=utf-8", "content-length" => message.bytesize.to_s }
      [status, headers, method.to_s.upcase == "HEAD" ? [] : [message]]
    end

    # --- Request conversion ----------------------------------------------------

    def utf8(value)
      value.to_s.dup.force_encoding(Encoding::UTF_8).scrub
    end

    # Resolve "." and ".." segments like the URL parser used by Workers.
    def normalize_path(path)
      segments = path.split("/", -1).drop(1)
      resolved = []

      segments.each_with_index do |segment, index|
        dots = segment.downcase.gsub("%2e", ".")
        if dots == "." || dots == ".."
          resolved.pop if dots == ".."
          resolved << "" if index == segments.length - 1
        else
          resolved << segment
        end
      end

      "/#{resolved.join("/")}"
    end

    def request_url(env, path)
      scheme = env["rack.url_scheme"] || "http"
      host = utf8(env["HTTP_HOST"])
      if host.empty?
        host = env["SERVER_NAME"] || "localhost"
        port = env["SERVER_PORT"].to_s
        host = "#{host}:#{port}" unless port.empty? || port == (scheme == "https" ? "443" : "80")
      end
      query = utf8(env["QUERY_STRING"])

      "#{scheme}://#{host}#{utf8(env["SCRIPT_NAME"])}#{path}#{"?#{query}" unless query.empty?}"
    end

    def request_headers(env)
      headers = {}
      env.each do |key, value|
        next unless key.start_with?("HTTP_") && key != "HTTP_VERSION"

        headers[key.delete_prefix("HTTP_").downcase.tr("_", "-")] = utf8(value)
      end

      %w[CONTENT_TYPE CONTENT_LENGTH].each do |key|
        value = env[key].to_s
        headers[key.downcase.tr("_", "-")] = utf8(value) unless value.empty?
      end
      headers
    end

    # The body as UTF-8 text (as the Worker host decodes it), nil when there is
    # none, or :too_large.
    def read_body(env, method)
      return nil if method == "GET" || method == "HEAD"
      return :too_large if env["CONTENT_LENGTH"].to_i > @max_body_bytes

      input = env["rack.input"]
      data = input&.read(@max_body_bytes + 1)
      return nil if data.nil? || data.empty?
      return :too_large if data.bytesize > @max_body_bytes

      utf8(data)
    end

    # --- Static files ------------------------------------------------------------

    def serve_static(method, path)
      return nil unless @public_dir && (method == "GET" || method == "HEAD")

      file = static_file(path)
      return nil unless file

      io = File.open(file, "rb")
      headers = {
        "content-type" => MIME_TYPES.fetch(File.extname(file).downcase, "application/octet-stream"),
        "content-length" => io.size.to_s
      }
      return [200, headers, IOBody.new(io)] if method == "GET"

      io.close
      [200, headers, []]
    end

    # The file inside `public_dir` for a request path, or nil. Rejects traversal,
    # including through symlinks that point outside the directory.
    def static_file(path)
      relative = Security.safe_path("", path, decode: true)
      return nil unless relative

      relative = File.join(relative, "index.html").delete_prefix("/") if path.end_with?("/")
      candidate = File.join(@public_dir, relative)
      return nil unless File.file?(candidate)

      real = File.realpath(candidate)
      real.start_with?(File.join(File.realpath(@public_dir), "")) ? real : nil
    rescue SystemCallError, ArgumentError
      nil
    end
  end
end
