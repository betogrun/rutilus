# frozen_string_literal: true

require "stringio"
require_relative "error"
require_relative "load_path"
require_relative "rack_adapter"

module Rutilus
  # Zero-dependency HTTP/1.1 development server on top of RackAdapter, with one
  # thread and one request per connection. Not meant for production.
  class LocalServer
    MAX_LINE_BYTES = 8 * 1024
    MAX_HEADER_BYTES = 64 * 1024
    READ_TIMEOUT = 30
    SHUTDOWN_GRACE = 1.0
    TOKEN = /\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/

    REASONS = {
      100 => "Continue", 200 => "OK", 201 => "Created", 202 => "Accepted", 204 => "No Content",
      205 => "Reset Content", 206 => "Partial Content", 301 => "Moved Permanently", 302 => "Found",
      303 => "See Other", 304 => "Not Modified", 307 => "Temporary Redirect", 308 => "Permanent Redirect",
      400 => "Bad Request", 401 => "Unauthorized", 403 => "Forbidden", 404 => "Not Found",
      405 => "Method Not Allowed", 409 => "Conflict", 413 => "Content Too Large", 415 => "Unsupported Media Type",
      422 => "Unprocessable Content", 429 => "Too Many Requests", 431 => "Request Header Fields Too Large",
      500 => "Internal Server Error", 501 => "Not Implemented", 502 => "Bad Gateway",
      503 => "Service Unavailable", 505 => "HTTP Version Not Supported"
    }.freeze

    # A request the server rejects before it reaches the app.
    class BadRequest < StandardError
      attr_reader :status

      def initialize(status = 400)
        @status = status
        super(REASONS.fetch(status))
      end
    end

    # Loads an app file at the top level, and unloads what it defined so that a
    # reload starts clean: no duplicate routes, no constant redefinitions.
    class Loader
      LIBRARY_DIR = File.join(File.dirname(__dir__), "")

      attr_reader :path, :root

      def initialize(path)
        @path = File.expand_path(path)
        @root = File.dirname(@path)
        @constants = Object.constants
        @features = $LOADED_FEATURES.dup
        # App files seen so far, kept so that a failed reload still watches them.
        @dependencies = Set.new
      end

      # The app is the value of the file's last expression, or else APP.
      def load
        result = Rutilus.with_load_path(@root) do
          Dir.chdir(@root) { RubyVM::InstructionSequence.compile_file(@path).eval }
        end
        app = [result, Object.const_defined?(:APP, false) ? Object.const_get(:APP) : nil]
              .find { |candidate| candidate.is_a?(Rutilus::App) }
        return app if app

        raise Error, "No Rutilus::App found in #{@path}. Make it the last expression or assign it to APP."
      end

      def unload
        (Object.constants - @constants).each do |name|
          next if Object.autoload?(name)

          source, = Object.const_source_location(name)
          Object.send(:remove_const, name) if source && app_source?(source)
        end
        ($LOADED_FEATURES - @features).each do |feature|
          $LOADED_FEATURES.delete(feature) if app_source?(feature)
        end
      end

      # Changes whenever a watched source or view is added, removed, or edited.
      def fingerprint
        files = Dir.glob(["app/**/*.rb", "views/**/*"], base: @root).map { |f| File.join(@root, f) }
        stamp_new({}, [@path, *files, *@dependencies])
      end

      # Start watching the app files required so far, plus those involved in
      # `error`. Known stamps in `fingerprint` are kept, so that an edit made
      # while loading is still noticed.
      def track(fingerprint, error = nil)
        files = ($LOADED_FEATURES - @features) + failed_files(error)
        files.select! { |file| app_source?(file) }
        @dependencies.merge(files)
        stamp_new(fingerprint, files)
      end

      private

      def stamp_new(fingerprint, files)
        files.each do |file|
          next if fingerprint.key?(file)

          stat = File.stat(file)
          fingerprint[file] = [stat.mtime.to_r, stat.size] if stat.file?
        rescue Errno::ENOENT, Errno::ENOTDIR
          next
        end
        fingerprint
      end

      # Files that never made it into $LOADED_FEATURES: the one with a syntax
      # error, a missing one, or one that raised while loading.
      def failed_files(error)
        return [] unless error

        files = Array(error.backtrace_locations).filter_map(&:absolute_path)
        path = error.path if error.respond_to?(:path)
        return files unless path.is_a?(String)

        path = File.expand_path(path, @root)
        files << path
        files << "#{path}.rb" if File.extname(path).empty?
        files
      end

      # Code belonging to the app, as opposed to gems (even vendored ones).
      def app_source?(file)
        return false unless file.start_with?(File.join(@root, "")) && !file.start_with?(LIBRARY_DIR)
        return false if file.delete_prefix(@root).match?(%r{\A/(?:vendor|\.bundle)/})

        Gem.path.none? { |dir| file.start_with?(File.join(dir, "")) }
      end
    end
    private_constant :BadRequest, :Loader

    attr_reader :host, :port, :public_dir

    # Serve either `app_path:` (reloadable) or a ready `app:` object.
    # `public_dir:` defaults to `public/` next to the app when it exists.
    def initialize(app_path: nil, app: nil, host: "127.0.0.1", port: 3000, reload: true, public_dir: nil,
                   storage_dir: nil, effects: nil, handlers: {}, max_effects: RackAdapter::DEFAULT_MAX_EFFECTS,
                   max_body_bytes: RackAdapter::DEFAULT_MAX_BODY_BYTES, stdout: $stdout, stderr: $stderr)
      raise ArgumentError, "Pass either app_path: or app:" unless app_path.nil? ^ app.nil?

      @loader = app_path && Loader.new(app_path)
      @app = app
      @host = host
      @port = Integer(port)
      @reload = reload && !@loader.nil?
      root = @loader ? @loader.root : Dir.pwd
      default_public = File.join(root, "public")
      @public_dir = public_dir ? File.expand_path(public_dir) : (default_public if Dir.exist?(default_public))
      @effects = effects || LocalEffects.new(
        storage_dir: File.expand_path(storage_dir || LocalEffects::DEFAULT_STORAGE_DIR, root)
      )
      @adapter_options = {
        effects: @effects, handlers: handlers, max_effects: max_effects,
        max_body_bytes: max_body_bytes, public_dir: @public_dir
      }
      @max_body_bytes = max_body_bytes
      @stdout = stdout
      @stderr = stderr

      @state = Mutex.new
      @idle = ConditionVariable.new
      @active = 0
      @connections = []
      @stop_reader, @stop_writer = IO.pipe
    end

    # Load the app and start listening. `port` then holds the bound port.
    def bind(started_at: monotonic, announce: true)
      require "socket"

      before = @loader&.fingerprint
      @adapter = RackAdapter.new(@loader ? @loader.load : @app, **@adapter_options)
      @fingerprint = @loader&.track(before)
      @server = TCPServer.new(@host, @port)
      @port = @server.addr[1]
      log_banner(started_at) if announce
      self
    rescue StandardError, ScriptError
      @loader&.unload
      raise
    end

    # Accept connections until `stop` is called.
    def run
      bind unless @server

      loop do
        ready, = IO.select([@server, @stop_reader])
        break if ready.include?(@stop_reader)

        socket = @server.accept_nonblock(exception: false)
        next if socket == :wait_readable

        @connections.select!(&:alive?)
        @connections << Thread.new(socket) { |client| serve(client) }
      end
    ensure
      shutdown
    end

    # Safe to call from a signal handler or another thread.
    def stop
      @stop_writer.write_nonblock(".", exception: false) unless @stop_writer.closed?
    end

    # Run until SIGINT or SIGTERM, restoring the previous handlers afterwards.
    def run_until_signal(started_at: monotonic)
      bind(started_at: started_at, announce: false) unless @server
      previous = %w[INT TERM].to_h { |signal| [signal, Signal.trap(signal) { stop }] }
      # Announce only now, so a signal sent after the banner shuts down cleanly.
      log_banner(started_at)
      run
    ensure
      previous&.each { |signal, handler| Signal.trap(signal, handler || "DEFAULT") }
    end

    private

    def shutdown
      @server&.close unless @server&.closed?
      deadline = monotonic + SHUTDOWN_GRACE
      @connections.each do |thread|
        thread.join([deadline - monotonic, 0].max) || thread.kill.join
      end
      @connections.clear
      @loader&.unload
      [@stop_reader, @stop_writer].each { |io| io.close unless io.closed? }
    end

    def log_banner(started_at)
      elapsed = ((monotonic - started_at) * 1000).round
      address = @host.include?(":") ? "[#{@host}]" : @host
      log("Rutilus local server (CRuby) listening on http://#{address}:#{@port}")
      log("Started in #{elapsed}ms; public/: #{@public_dir || "none"}; reload: #{@reload ? "on" : "off"}")
    end

    def log(message)
      @stdout.puts(message)
      @stdout.flush
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # --- Reload ------------------------------------------------------------------

    # Yield the current adapter (nil after a failed reload). A reload waits for
    # requests in flight, since it removes the constants they may be using.
    def with_adapter
      adapter = @state.synchronize do
        reload_if_changed if @reload
        @active += 1
        @adapter
      end

      begin
        yield adapter
      ensure
        @state.synchronize do
          # Also watch files the app required while handling the request.
          @loader.track(@fingerprint) if @reload && @adapter
          @active -= 1
          @idle.broadcast if @active.zero?
        end
      end
    end

    def reload_if_changed
      return if @loader.fingerprint == @fingerprint

      @idle.wait(@state) until @active.zero?
      current = @loader.fingerprint
      return if current == @fingerprint

      @fingerprint = current
      @adapter = nil
      @loader.unload
      @adapter = RackAdapter.new(@loader.load, **@adapter_options)
      @loader.track(@fingerprint)
      log("Reloaded #{@loader.path}")
    rescue StandardError, ScriptError => e
      @loader.track(@fingerprint, e)
      @stderr.puts("[rutilus] Reload failed: #{e.full_message(highlight: false)}")
    end

    # --- HTTP ----------------------------------------------------------------------

    def serve(socket)
      socket.binmode
      socket.timeout = READ_TIMEOUT
      started = nil
      env = read_request(socket) { started = monotonic }
      return unless env

      status = respond(socket, env)
      duration = (monotonic - started) * 1000
      target = env["PATH_INFO"].gsub(/[^[:print:]]/n, "?")
      log(format("%s %s %d %.1fms", env["REQUEST_METHOD"], target, status, duration))
    rescue BadRequest => e
      reject(socket, e.status)
    rescue IOError, SystemCallError
      # The client went away or timed out.
    rescue StandardError => e
      @stderr.puts("[rutilus] Request failed: #{e.full_message(highlight: false)}")
    ensure
      socket.close unless socket.closed?
    end

    def respond(socket, env)
      with_adapter do |adapter|
        status, headers, body =
          if adapter
            adapter.call(env)
          else
            [500, { "content-type" => "text/plain; charset=utf-8" }, ["App reload failed; see the server log."]]
          end

        begin
          write_response(socket, env["REQUEST_METHOD"], status, headers, body)
        ensure
          body.close if body.respond_to?(:close)
        end
        status
      end
    end

    def write_response(socket, method, status, headers, body)
      bodyless = method == "HEAD" || status < 200 || status == 204 || status == 304
      head = +"HTTP/1.1 #{status} #{REASONS.fetch(status, "Unknown")}\r\n"
      names = []

      headers.each do |name, value|
        name = name.to_s.downcase
        next if name == "connection" || name == "transfer-encoding"

        names << name
        Array(value).flat_map { |v| v.to_s.split("\n") }.each do |line|
          head << "#{name}: #{line.delete("\r\0")}\r\n".b
        end
      end

      if !bodyless && !names.include?("content-length") && body.respond_to?(:to_ary)
        head << "content-length: #{body.to_ary.sum(&:bytesize)}\r\n"
      end
      head << "date: #{Time.now.utc.strftime("%a, %d %b %Y %H:%M:%S GMT")}\r\n" unless names.include?("date")
      head << "connection: close\r\n\r\n"

      socket.write(head)
      body.each { |chunk| socket.write(chunk) } unless bodyless
    end

    def reject(socket, status)
      message = REASONS.fetch(status)
      write_response(socket, "GET", status, { "content-type" => "text/plain; charset=utf-8" }, [message])
      socket.close_write
      # Drain what the client is still sending, so that closing with unread input
      # does not reset the connection before the response arrives.
      socket.timeout = 1
      drained = 0
      while drained < 4 * @max_body_bytes && (chunk = socket.readpartial(16 * 1024))
        drained += chunk.bytesize
      end
    rescue IOError, SystemCallError
      # Nothing left to tell this client.
    end

    # One CRLF (or LF) terminated line, without the terminator.
    def read_line(socket, limit_status = 400)
      line = socket.gets("\n", MAX_LINE_BYTES)
      raise BadRequest, line && line.bytesize >= MAX_LINE_BYTES ? limit_status : 400 unless line&.end_with?("\n")

      line.chomp
    end

    # Build a Rack env from the socket, or nil when the client sent nothing.
    def read_request(socket)
      line = socket.gets("\n", MAX_LINE_BYTES)
      return nil unless line

      yield
      raise BadRequest unless line.end_with?("\n")

      method, target, version, extra = line.chomp.split(" ", 4)
      raise BadRequest if extra || version.nil? || !method.match?(TOKEN)
      raise BadRequest, 505 unless version == "HTTP/1.1" || version == "HTTP/1.0"

      target = target.sub(%r{\Ahttps?://[^/?#]*}i, "")
      target = "/#{target}" if target.empty? || target.start_with?("?")
      raise BadRequest unless target.start_with?("/") || (target == "*" && method == "OPTIONS")

      headers = read_headers(socket)
      body = read_request_body(socket, headers, version)
      path, _, query = target.partition("?")
      rack_env(method, path, query, version, headers, body)
    end

    def read_headers(socket)
      headers = {}
      total = 0

      until (line = read_line(socket, 431)).empty?
        total += line.bytesize
        raise BadRequest, 431 if total > MAX_HEADER_BYTES

        name, separator, value = line.partition(":")
        raise BadRequest if separator.empty? || !name.match?(TOKEN)

        name = name.downcase
        value = value.strip
        raise BadRequest if value.include?("\0") || value.include?("\r")

        if headers.key?(name)
          raise BadRequest if name == "host" || (name == "content-length" && headers[name] != value)
          next if name == "content-length"

          headers[name] = "#{headers[name]}#{name == "cookie" ? "; " : ", "}#{value}"
        else
          headers[name] = value
        end
      end

      headers
    end

    def read_request_body(socket, headers, version)
      encoding = headers["transfer-encoding"]
      length = headers["content-length"]
      raise BadRequest if encoding && length
      raise BadRequest, 501 if encoding && encoding.downcase != "chunked"
      raise BadRequest if length && !length.match?(/\A\d+\z/)
      raise BadRequest, 413 if length.to_i > @max_body_bytes

      if version == "HTTP/1.1" && headers["expect"].to_s.downcase == "100-continue"
        socket.write("HTTP/1.1 100 Continue\r\n\r\n")
      end

      return read_chunked(socket) if encoding

      body = length.to_i.zero? ? "".b : socket.read(length.to_i)
      raise BadRequest unless body && body.bytesize == length.to_i

      body
    end

    def read_chunked(socket)
      body = "".b

      loop do
        size_text = read_line(socket).split(";", 2).first.to_s.strip
        raise BadRequest unless size_text.match?(/\A\h{1,8}\z/)

        size = size_text.hex
        break if size.zero?
        raise BadRequest, 413 if body.bytesize + size > @max_body_bytes

        chunk = socket.read(size)
        raise BadRequest unless chunk && chunk.bytesize == size && read_line(socket).empty?

        body << chunk
      end

      # Discard trailer fields.
      trailer_bytes = 0
      until (line = read_line(socket)).empty?
        raise BadRequest, 431 if (trailer_bytes += line.bytesize) > MAX_HEADER_BYTES
      end
      body
    end

    def rack_env(method, path, query, version, headers, body)
      env = {
        "REQUEST_METHOD" => method.upcase,
        "SCRIPT_NAME" => "",
        "PATH_INFO" => path,
        "QUERY_STRING" => query,
        "SERVER_NAME" => @host,
        "SERVER_PORT" => @port.to_s,
        "SERVER_PROTOCOL" => version,
        "rack.url_scheme" => "http",
        "rack.input" => StringIO.new(body),
        "rack.errors" => @stderr
      }

      headers.each do |name, value|
        case name
        when "content-type" then env["CONTENT_TYPE"] = value
        when "content-length" then env["CONTENT_LENGTH"] = value
        else
          # "x_user" and "x-user" would share one env key, so underscores are dropped.
          env["HTTP_#{name.upcase.tr("-", "_")}"] = value unless name.include?("_")
        end
      end
      env["CONTENT_LENGTH"] = body.bytesize.to_s if headers.key?("transfer-encoding")
      env
    end
  end
end
