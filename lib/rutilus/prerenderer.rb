# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "securerandom"
require "stringio"
require_relative "error"
require_relative "load_path"
require_relative "local_effects"
require_relative "rack_adapter"

module Rutilus
  # Renders the pages declared with `App#prerender` to static files, running the
  # app on native CRuby through RackAdapter.
  #
  # Rendering is read-only: every effect is audited before it runs, and any write
  # aborts the build. Every page is rendered and every target checked before the
  # first file is written. All files are staged before any target changes, and a
  # failure while publishing restores the previous output and manifest.
  #
  # A manifest records the files this class wrote. A later run updates them and
  # removes those no longer declared. Files it does not own, including owned
  # files edited since, are never removed and are only overwritten with
  # `overwrite: true`, which also takes ownership of them.
  #
  # Static files carry no response headers, so headers set by routes or
  # middleware do not apply to prerendered pages.
  class Prerenderer
    MANIFEST_PATH = File.join(".rutilus", "prerender-manifest.json")
    MANIFEST_VERSION = 1

    # A final segment with such a suffix names a file ("/sitemap.xml"); any other
    # path becomes a directory with an index.html ("/about", "/releases/1.2").
    FILE_SEGMENT = /[^.]\.[A-Za-z][A-Za-z0-9]{0,11}\z/

    # `files` entries are Hashes with :route, :file (relative to `output_dir`),
    # :bytes, :effects (count) and :ops (count per effect op). `removed` and
    # `kept` list stale files that were pruned or, being edited, left in place.
    Result = Data.define(:output_dir, :files, :removed, :kept, :duration_ms)

    Page = Data.define(:route, :request_path, :file)
    private_constant :Page

    # Effect executor that only lets reads through. Unknown ops are rejected, so
    # a new kind of effect cannot write during a build unnoticed.
    class ReadOnlyEffects
      READ_OPS = %w[kv_get kv_list r2_get r2_head r2_list].freeze
      SQL_OPS = %w[d1_all d1_first].freeze
      WRITE_OPS = %w[d1_run kv_put kv_delete r2_put r2_delete].freeze
      SAFE_METHODS = %w[GET HEAD].freeze

      # Comments and quoted text, which must not be read as SQL keywords.
      SQL_NOISE = %r{--[^\n]*|/\*.*?(?:\*/|\z)|'(?:[^']|'')*'?|"(?:[^"]|"")*"?|`[^`]*`?|\[[^\]]*\]?}m
      # PRAGMAs that only read when given an argument naming what to describe.
      ARGUMENT_PRAGMAS = %w[table_info table_list table_xinfo index_list index_info index_xinfo
                            foreign_key_list].freeze
      # PRAGMAs that only read without an argument. Others, such as `optimize` or
      # `incremental_vacuum`, change the database even when bare.
      BARE_PRAGMAS = (ARGUMENT_PRAGMAS + %w[database_list compile_options collation_list function_list
                                            pragma_list encoding page_size page_count schema_version
                                            user_version application_id foreign_keys journal_mode
                                            query_only]).freeze
      PRAGMA_STATEMENT = /\APRAGMA\s+(?:\w+\s*\.\s*)?(?<name>\w+)\s*(?<argument>\(.*\))?\s*\z/im

      # The first PrerenderError raised, kept because callers may rescue it.
      attr_reader :violation

      # Effect ops executed since the last `track`.
      attr_reader :ops

      def initialize(effects, handlers: {}, allow_network: false)
        @effects = effects
        @handlers = callable_handlers(handlers)
        @allow_network = allow_network
        track("prerender block")
      end

      def track(path)
        @path = path
        @ops = []
        @violation = nil
      end

      # Audit a whole effect (with every member of a `parallel` batch) before
      # any of it runs.
      def call(effect, handlers: {})
        step = effect.is_a?(Hash) ? effect : effect.to_h
        step = JSON.parse(JSON.generate(step))
        overrides = @handlers.merge(callable_handlers(handlers))
        leaves = []
        audit(step["op"].to_s, step["payload"], overrides, leaves)
        @ops.concat(leaves)

        overrides.empty? ? @effects.call(step) : @effects.call(step, handlers: overrides)
      end
      alias resolve call

      # RackAdapter asks for the object behind an `r2_stream` response.
      def r2_stream(_binding, _key)
        reject("r2_stream", "r2_stream responses cannot be prerendered; return the content in the body")
      rescue PrerenderError
        nil
      end

      private

      # A nil or false handler is no override: passed on, it would make the
      # executor fall back to its real effect, such as a network `fetch`.
      def callable_handlers(handlers)
        handlers.to_h.transform_keys(&:to_s).select { |_op, handler| handler }.each do |op, handler|
          raise ArgumentError, "The '#{op}' handler must respond to call" unless handler.respond_to?(:call)
        end
      end

      def audit(op, payload, handlers, leaves)
        reject(op, "the effect has no payload") unless payload.is_a?(Hash)

        if op == "parallel"
          members = payload["effects"]
          members = members.values if members.is_a?(Hash)
          reject(op, "a parallel batch must be an Array or Hash of effects") unless members.is_a?(Array)

          return members.each do |member|
            reject(op, "a parallel batch holds something that is not an effect") unless member.is_a?(Hash)
            audit(member["op"].to_s, member["payload"], handlers, leaves)
          end
        end

        if WRITE_OPS.include?(op)
          reject(op, "writes are not allowed while prerendering")
        elsif SQL_OPS.include?(op)
          audit_sql(op, payload["sql"])
        elsif op == "fetch"
          audit_fetch(payload, handlers)
        elsif !READ_OPS.include?(op)
          reject(op, "only known read-only effects are allowed while prerendering")
        end
        leaves << op
      end

      def audit_fetch(payload, handlers)
        method = (payload["method"] || "GET").to_s.upcase
        reject("fetch", "HTTP #{method} is not allowed, only GET and HEAD") unless SAFE_METHODS.include?(method)
        return if @allow_network || handlers.key?("fetch")

        reject("fetch", "network access is disabled; pass --allow-network (allow_network: true) " \
                        "or a :fetch handler")
      end

      def audit_sql(op, sql)
        reject(op, "the SQL statement must be a String") unless sql.is_a?(String) && sql.valid_encoding?

        code = sql.gsub(SQL_NOISE) { |token| token.start_with?("--", "/*") ? " " : " _ " }
        code.split(";").each do |statement|
          statement = statement.sub(/\A[\s(\uFEFF]+/, "").sub(/\AEXPLAIN\s+(?:QUERY\s+PLAN\s+)?/i, "")
          next if statement.strip.empty?

          verb = statement[/\A[A-Za-z]+/].to_s.upcase
          next if read_statement?(verb, statement)

          reject(op, "#{verb.empty? ? "this" : verb} SQL statement is not read-only")
        end
      end

      def read_statement?(verb, statement)
        case verb
        when "SELECT", "VALUES" then true
        when "WITH" then !statement.match?(/\b(?:INSERT|UPDATE|DELETE)\b|\bREPLACE\b(?!\s*\()/i)
        when "PRAGMA" then read_pragma?(statement)
        else false
        end
      end

      def read_pragma?(statement)
        match = PRAGMA_STATEMENT.match(statement)
        return false if !match || statement.include?("=")

        (match[:argument] ? ARGUMENT_PRAGMAS : BARE_PRAGMAS).include?(match[:name].downcase)
      end

      def reject(op, reason)
        error = PrerenderError.new("Prerender of #{@path} rejected the '#{op}' effect: #{reason}", path: @path, op: op)
        @violation ||= error
        raise error
      end
    end

    # The filesystem changes of one publication, journaled so that they can be
    # undone. Until `commit`, every replaced or removed file keeps a backup
    # beside it.
    class Publication
      def initialize
        @directories = []
        @temporaries = []
        @journal = []
        @committed = false
      end

      def mkdir(directory)
        current = directory
        until File.exist?(current)
          @directories << current
          current = File.dirname(current)
        end
        FileUtils.mkdir_p(directory)
      end

      # Write `content` beside `target`, without touching `target` itself.
      def stage(target, content)
        mkdir(File.dirname(target))
        temporary = sibling(target, "tmp")
        @temporaries << temporary
        File.open(temporary, "wbx", 0o644) { |io| io.write(content) }
        temporary
      end

      def replace(temporary, target)
        backup = (back_up(target) if File.exist?(target))
        @journal << [target, backup]
        File.rename(temporary, target)
      end

      def remove(target)
        backup = sibling(target, "bak")
        File.rename(target, backup)
        @journal << [target, backup]
      end

      # Keep the changes. A backup that cannot be deleted is only a leftover.
      def commit
        @committed = true
        @journal.each { |_target, backup| discard(backup) if backup }
      end

      # Delete staged files and, unless committed, undo every change. Returns the
      # targets that could not be restored; their backups are left in place.
      def close
        unrestored = @committed ? [] : @journal.reverse.filter_map { |target, backup| restore(target, backup) }
        @temporaries.each { |temporary| discard(temporary) }
        @directories.sort_by { |directory| -directory.length }.each { |directory| discard_directory(directory) } unless @committed
        unrestored
      end

      private

      def sibling(target, extension)
        File.join(File.dirname(target), ".prerender-#{SecureRandom.hex(8)}.#{extension}")
      end

      def back_up(target)
        backup = sibling(target, "bak")
        @temporaries << backup
        begin
          File.link(target, backup)
        rescue SystemCallError, NotImplementedError
          FileUtils.cp(target, backup, preserve: true)
        end
        @temporaries.delete(backup)
      end

      def restore(target, backup)
        if backup
          File.rename(backup, target)
          # Renaming a hard link onto its own file does nothing.
          discard(backup)
        elsif File.exist?(target)
          File.delete(target)
        end
        nil
      rescue SystemCallError
        target
      end

      def discard(file)
        File.delete(file)
      rescue SystemCallError
        nil
      end

      def discard_directory(directory)
        Dir.rmdir(directory)
      rescue SystemCallError
        nil
      end
    end
    private_constant :Publication

    # effects:       executor for reads; defaults to LocalEffects over the
    #                project's `.rutilus/local-storage`
    # handlers:      { op => callable(payload) } overrides (writes stay forbidden)
    # root:          project directory holding `.rutilus/`; defaults to the
    #                parent of `output_dir`
    # manifest_path: defaults to `.rutilus/prerender-manifest.json` in `root`
    # allow_network: let GET/HEAD `fetch` effects reach the executor
    def initialize(app, effects: nil, handlers: {}, output_dir: "public", root: nil, manifest_path: nil,
                   allow_network: false, overwrite: false, max_effects: RackAdapter::DEFAULT_MAX_EFFECTS)
      @app = app
      @output_dir = File.expand_path(output_dir)
      project = root ? File.expand_path(root) : File.dirname(@output_dir)
      @manifest_path = File.expand_path(manifest_path || File.join(project, MANIFEST_PATH))
      effects ||= LocalEffects.new(storage_dir: File.join(project, LocalEffects::DEFAULT_STORAGE_DIR))
      @auditor = ReadOnlyEffects.new(effects, handlers: handlers, allow_network: allow_network)
      @overwrite = overwrite
      @adapter = RackAdapter.new(app, effects: @auditor, max_effects: max_effects)
    end

    # Render and write every declared page. Raises PrerenderError.
    def run
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      rendered = resolve_pages.map { |page| render(page) }
      files, removed, kept = publish(rendered)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at

      Result.new(output_dir: @output_dir, files: files, removed: removed, kept: kept,
                 duration_ms: (elapsed * 1000).round)
    rescue SystemCallError => e
      raise PrerenderError, "Prerender could not access the filesystem: #{e.message}"
    end

    # Whether the manifest records files in `output_dir` from an earlier run.
    def previous_output?
      File.file?(@manifest_path) && !owned_files(read_manifest, output_key).empty?
    end

    private

    # --- Rendering ---------------------------------------------------------------

    def resolve_pages
      @auditor.track("prerender block")
      paths = begin
        @app.resolve_prerender_paths(effects: @auditor)
      rescue StandardError, ScriptError => e
        raise @auditor.violation || PrerenderError.new("Could not resolve prerender paths: #{e.message} (#{e.class})")
      end
      raise @auditor.violation if @auditor.violation

      pages = paths.map { |path| page_for(path) }.uniq(&:request_path)
      check_conflicts(pages)
      pages
    end

    def page_for(path)
      invalid = lambda do |reason|
        raise PrerenderError.new("Invalid prerender path #{path.inspect}: #{reason}", path: path)
      end
      invalid.call("it is not valid text") unless path.valid_encoding?
      invalid.call("query strings and fragments are not supported") if path.match?(/[?#]/)

      segments = path.split("/", -1).drop(1)
      segments.pop if segments.last == ""
      decoded = segments.map do |segment|
        value = Router.decode_path_component(segment).to_s
        invalid.call("empty, '.' and '..' segments are not allowed") if ["", ".", ".."].include?(value)
        if value.match?(%r{[/\\?#[:cntrl:]]})
          invalid.call("segments may not contain slashes, backslashes, '?', '#' or control characters")
        end
        value
      end

      file = decoded.join("/")
      file = file.empty? ? "index.html" : "#{file}/index.html" unless decoded.last&.match?(FILE_SEGMENT)
      request_path = "/#{decoded.map { |segment| encode_segment(segment) }.join("/")}"
      Page.new(route: path, request_path: request_path, file: file)
    end

    def encode_segment(segment)
      segment.b.gsub(/[^A-Za-z0-9\-._~!$&'()*+,;=:@]/n) { |char| format("%%%02X", char.ord) }
    end

    # Two paths writing one file, or one needing a directory where another
    # writes a file. Case is ignored on every platform, as some filesystems
    # would treat "About" and "about" as one file.
    def check_conflicts(pages)
      taken = {}
      pages.each do |page|
        other = taken[page.file.downcase]
        if other
          raise PrerenderError.new("Prerender paths #{other.route.inspect} and #{page.route.inspect} both map to " \
                                   "#{page.file} (file names are compared ignoring case)", path: page.route)
        end
        taken[page.file.downcase] = page
      end

      pages.each do |page|
        parts = page.file.downcase.split("/")
        clash = (1...parts.size).map { |size| parts.first(size).join("/") }.find { |prefix| taken.key?(prefix) }
        next unless clash

        other = taken[clash]
        raise PrerenderError.new("Prerender path #{page.route.inspect} needs #{other.file} to be a directory, " \
                                 "but #{other.route.inspect} writes it as a file", path: page.route)
      end
    end

    def render(page)
      @auditor.track(page.route)
      errors = StringIO.new
      status, _headers, body = @adapter.call(rack_env(page.request_path, errors))
      content = +"".b
      body.each { |chunk| content << chunk.b }
      body.close if body.respond_to?(:close)
      raise @auditor.violation if @auditor.violation

      unless status == 200
        detail = errors.string.lines.first.to_s.strip
        message = "Prerender of #{page.route} returned HTTP #{status}; only 200 responses become static files"
        message = "#{message}\n#{detail}" unless detail.empty?
        raise PrerenderError.new(message, path: page.route, status: status)
      end

      { page: page, content: content, ops: @auditor.ops.tally, effects: @auditor.ops.size }
    end

    def rack_env(path, errors)
      {
        "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "QUERY_STRING" => "", "SCRIPT_NAME" => "",
        "SERVER_NAME" => "localhost", "SERVER_PORT" => "80", "HTTP_HOST" => "localhost",
        "rack.url_scheme" => "http", "rack.input" => StringIO.new("".b), "rack.errors" => errors
      }
    end

    # --- Output ------------------------------------------------------------------

    def publish(rendered)
      publication = Publication.new
      begin
        result = apply(publication, rendered)
        publication.commit
      ensure
        unrestored = publication.close
        unless unrestored.empty?
          raise PrerenderError, "Prerender failed and could not restore #{unrestored.join(", ")}; " \
                                "look for .prerender-*.bak files beside them"
        end
      end
      result[1].each { |file| remove_empty_directories(file) }
      result
    end

    def apply(publication, rendered)
      publication.mkdir(@output_dir)
      @root = File.realpath(@output_dir)
      manifest = File.file?(@manifest_path) ? read_manifest : { "version" => MANIFEST_VERSION, "outputs" => {} }
      key = output_key
      owned = owned_files(manifest, key)

      rendered.each { |item| check_target(item, owned) }
      digests = rendered.to_h { |item| [item[:page].file, Digest::SHA256.hexdigest(item[:content])] }
      stale = owned.keys - digests.keys
      removable, kept = stale.select { |file| safe_existing_file?(file) }
                             .partition { |file| owned[file].include?(file_digest(file)) }

      return [[], [], []] if rendered.empty? && owned.empty?

      # The first manifest records old and new digests, so a killed run still
      # owns whatever it managed to write.
      pending = owned.merge(digests) { |_file, old, new| old | [new] }
      pending = pending.transform_values { |value| Array(value) }
      pending_manifest = stage_manifest(publication, manifest, key, pending)
      final_manifest = stage_manifest(publication, manifest, key, digests.transform_values { |digest| [digest] })
      staged = rendered.map do |item|
        target = File.join(@root, item[:page].file)
        [publication.stage(target, item[:content]), target]
      end

      publication.replace(pending_manifest, @manifest_path)
      staged.each { |temporary, target| publication.replace(temporary, target) }
      removed = removable.reject { |file| current_target?(file, digests.keys) }
      removed.each { |file| publication.remove(File.join(@root, file)) }
      publication.replace(final_manifest, @manifest_path)

      [rendered.map { |item| summarize(item) }, removed.sort, kept.sort]
    end

    def summarize(item)
      { route: item[:page].route, file: item[:page].file, bytes: item[:content].bytesize,
        effects: item[:effects], ops: item[:ops] }
    end

    # Whether a stale name reaches a file just written, as a change of case does
    # on a case-insensitive filesystem. Removing it would delete the live page.
    def current_target?(stale, current)
      current.any? { |file| File.identical?(File.join(@root, stale), File.join(@root, file)) }
    end

    def check_target(item, owned)
      file = item[:page].file
      route = item[:page].route
      status, detail = inspect_target(file)

      case status
      when :symlink
        raise PrerenderError.new("Refusing to write #{file}: #{detail} is a symlink", path: route)
      when :blocked
        raise PrerenderError.new("Refusing to write #{file}: #{detail} is in the way", path: route)
      when :file
        return if @overwrite || owned[file]&.include?(file_digest(file))

        raise PrerenderError.new("Refusing to overwrite #{File.join(@output_dir, file)}, which prerender did not " \
                                 "write (or was edited since). Move it, or pass --overwrite (overwrite: true).",
                                 path: route)
      end
    end

    # Walk from the output root without following symlinks, so no component can
    # lead outside it. Returns :missing, :file, :symlink or :blocked.
    def inspect_target(file)
      parts = file.split("/")
      current = @root

      parts.each_with_index do |part, index|
        current = File.join(current, part)
        begin
          stat = File.lstat(current)
        rescue Errno::ENOENT
          return [:missing]
        end
        relative = parts.first(index + 1).join("/")
        return [:symlink, relative] if stat.symlink?

        last = index == parts.size - 1
        return [:blocked, relative] unless last ? stat.file? : stat.directory?
      end

      [:file]
    end

    # Manifest entries come from disk, so check them before touching anything.
    def safe_existing_file?(file)
      parts = file.split("/", -1)
      return false if file.include?("\0") || parts.any? { |part| ["", ".", ".."].include?(part) }

      inspect_target(file).first == :file
    end

    def file_digest(file)
      Digest::SHA256.file(File.join(@root, file)).hexdigest
    end

    # Best effort, once publication is committed.
    def remove_empty_directories(file)
      directory = File.dirname(file)
      until directory == "." || !Dir.empty?(File.join(@root, directory))
        Dir.rmdir(File.join(@root, directory))
        directory = File.dirname(directory)
      end
    rescue SystemCallError
      nil
    end

    # --- Manifest ----------------------------------------------------------------

    # Ownership is tracked per output directory, relative to the manifest, so a
    # run with another `output_dir` never claims or prunes this one's files.
    def output_key
      output = File.exist?(@output_dir) ? File.realpath(@output_dir) : @output_dir
      base = File.dirname(@manifest_path)
      base = File.dirname(base) until File.exist?(base)
      base = File.join(File.realpath(base), File.dirname(@manifest_path).delete_prefix(base))

      require "pathname"
      Pathname.new(output).relative_path_from(Pathname.new(base)).to_s
    end

    def owned_files(manifest, key)
      manifest["outputs"].fetch(key, {})
    end

    def read_manifest
      manifest = JSON.parse(File.read(@manifest_path, encoding: "UTF-8"))
      valid = manifest.is_a?(Hash) && manifest["version"] == MANIFEST_VERSION && manifest["outputs"].is_a?(Hash) &&
              manifest["outputs"].values.all? { |files| files.is_a?(Hash) && files.values.all?(Array) }
      return manifest if valid

      raise JSON::ParserError, "unexpected structure"
    rescue JSON::ParserError
      raise PrerenderError, "Unreadable prerender manifest #{@manifest_path}; delete it and remove " \
                            "previously prerendered files before running again"
    end

    def stage_manifest(publication, manifest, key, files)
      manifest["outputs"][key] = files.sort.to_h
      publication.stage(@manifest_path, "#{JSON.pretty_generate(manifest)}\n")
    end
  end
end
