# frozen_string_literal: true

require "json"
require_relative "version"
require_relative "error"
require_relative "runtime_builder"
require_relative "generator"
require_relative "load_path"

module Rutilus
  # Command-line interface exposing Ruby-first commands (`bundle exec rutilus ...`)
  # that wrap local testing, scaffolding, and Cloudflare Workers `cf` workflows.
  class CLI
    WORKER_COMMANDS = %w[dev build deploy].freeze

    SERVER_USAGE = "Usage: rutilus server [app.rb] [-p|--port PORT] [-H|--host HOST] " \
                   "[--reload|--no-reload] [--public-dir DIR] [--storage-dir DIR]"

    PRERENDER_USAGE = "Usage: rutilus prerender [app.rb] [-o|--out DIR] [--allow-network] [--overwrite]"

    # Tokens after which a bare `prerender` starts a statement.
    STATEMENT_BOUNDARIES = %i[on_nl on_ignored_nl on_semicolon on_comment on_embdoc_end on_heredoc_end
                              on_lbrace on_tlambeg].freeze
    BLANK_TOKENS = %i[on_sp on_nl on_ignored_nl on_comment on_embdoc_beg on_embdoc on_embdoc_end].freeze
    private_constant :STATEMENT_BOUNDARIES, :BLANK_TOKENS

    def initialize(cwd: Dir.pwd, stdout: $stdout, stderr: $stderr, runner: nil, server_runner: nil)
      @cwd = File.expand_path(cwd)
      @stdout = stdout
      @stderr = stderr
      @runner = runner || method(:run_command)
      @server_runner = server_runner || method(:run_local_server)
    end

    def run(argv)
      args = argv.dup
      command = args.shift

      case command
      when nil, "help", "-h", "--help"
        print_help
        0
      when "version", "-v", "--version"
        @stdout.puts("rutilus #{Rutilus::VERSION} (ruby #{RUBY_VERSION})")
        0
      when "new"
        run_new(args)
      when "build"
        run_build(args)
      when *WORKER_COMMANDS
        run_worker_command(command, args)
      when "typecheck"
        run_typecheck
      when "test"
        run_tests(args)
      when "routes"
        run_routes(args)
      when "server"
        run_server(args)
      when "prerender"
        run_prerender(args)
      else
        @stderr.puts("Unknown command: #{command}")
        @stderr.puts("Run 'bundle exec rutilus help' for available commands.")
        1
      end
    rescue Error => e
      @stderr.puts(e.message)
      1
    end

    def detect_worker_dir
      env_dir = ENV["RUTILUS_WORKER_DIR"]
      if env_dir && !env_dir.empty?
        expanded = File.expand_path(env_dir, @cwd)
        return expanded if Dir.exist?(expanded)

        raise Error, "RUTILUS_WORKER_DIR does not exist or is not a directory: #{expanded}"
      end

      if worker_project_dir?(@cwd)
        return @cwd
      end

      nested = File.join(@cwd, "runtime", "cloudflare")
      return nested if worker_project_dir?(nested)

      nil
    end

    private

    def worker_project_dir?(dir)
      File.file?(File.join(dir, "package.json")) &&
        File.file?(File.join(dir, "cloudflare.config.ts"))
    end

    def run_new(args)
      rutilus_path = nil
      positional = []

      while (arg = args.shift)
        case arg
        when "-h", "--help"
          print_help
          return 0
        when "--rutilus-path"
          value = args.shift
          if value.nil? || value.empty? || value.start_with?("-")
            @stderr.puts("Missing value for --rutilus-path")
            return 1
          end
          rutilus_path = File.expand_path(value, @cwd)
        when /\A-/
          @stderr.puts("Unknown option for 'new': #{arg}")
          @stderr.puts("Usage: rutilus new <app-name> [--rutilus-path <path>]")
          return 1
        else
          positional << arg
        end
      end

      target = positional.first
      if target.nil? || target.empty?
        @stderr.puts("Usage: rutilus new <app-name>")
        return 1
      end

      target_dir = File.expand_path(target, @cwd)
      Generator.new(target_dir, rutilus_path: rutilus_path, stdout: @stdout).create

      cd_step = target == "." ? "" : "cd #{target}\n  "
      @stdout.puts <<~NEXT

        Created Rutilus app in #{target_dir}

        Next steps:
          #{cd_step}bundle install
          npm install
          bundle exec rutilus test
          bundle exec rutilus dev
      NEXT
      0
    end

    # `build` also takes Rutilus flags, which are not forwarded to `cf build`.
    def run_build(args)
      flags, forwarded = args.partition { |arg| %w[--no-prerender --allow-network].include?(arg) }
      skip = flags.include?("--no-prerender") || forwarded.include?("-h") || forwarded.include?("--help")

      run_worker_command("build", forwarded) do |dir|
        skip ? 0 : prerender_for_build(dir, allow_network: flags.include?("--allow-network"))
      end
    end

    # Yields the Worker directory before preparing the runtime. A non-zero block
    # result aborts the command.
    def run_worker_command(command, args)
      dir = detect_worker_dir
      unless dir
        @stderr.puts("Could not find a Cloudflare Worker project (expected package.json and cloudflare.config.ts).")
        return 1
      end

      unless Dir.exist?(File.join(dir, "node_modules"))
        @stderr.puts("Missing node_modules in #{dir}. Run 'npm install' there first.")
        return 1
      end

      status = block_given? ? yield(dir) : 0
      return status unless status.zero?

      RuntimeBuilder.prepare!(dir)
      @runner.call(dir, ["npx", "cf", command, *args])
    end

    def run_typecheck
      dir = detect_worker_dir
      unless dir
        @stderr.puts("Could not find a Cloudflare Worker project (expected package.json and cloudflare.config.ts).")
        return 1
      end

      unless Dir.exist?(File.join(dir, "node_modules"))
        @stderr.puts("Missing node_modules in #{dir}. Run 'npm install' there first.")
        return 1
      end

      RuntimeBuilder.prepare!(dir)
      @runner.call(dir, ["npm", "run", "typecheck"])
    end

    def run_tests(args)
      if File.file?(File.join(@cwd, "Rakefile"))
        @runner.call(@cwd, ["bundle", "exec", "rake", "test", *args])
      else
        @stderr.puts("No Rakefile found in #{@cwd}.")
        1
      end
    end

    def run_routes(args)
      if args.include?("-h") || args.include?("--help")
        print_help
        return 0
      end

      if args.length > 1
        @stderr.puts("Usage: rutilus routes [app.rb]")
        return 1
      end

      path = File.expand_path(args.first || "app.rb", @cwd)
      unless File.file?(path)
        @stderr.puts("App file not found: #{path}")
        return 1
      end

      app = load_app(path)
      unless app
        @stderr.puts("No Rutilus::App found in #{path}. Make it the last expression or assign it to APP.")
        return 1
      end

      print_routes(app.routes)
      0
    rescue StandardError, ScriptError => e
      @stderr.puts("Could not load routes: #{e.message} (#{e.class})")
      1
    end

    def run_prerender(args)
      out = nil
      allow_network = false
      overwrite = false
      positional = []

      while (arg = args.shift)
        case arg
        when "-h", "--help"
          @stdout.puts(PRERENDER_USAGE)
          return 0
        when "--allow-network"
          allow_network = true
        when "--overwrite"
          overwrite = true
        when "-o", "--out"
          out = args.shift
          return prerender_usage_error("Missing value for #{arg}") if out.nil? || out.empty? || out.start_with?("-")
        when /\A-/
          return prerender_usage_error("Unknown option for 'prerender': #{arg}")
        else
          positional << arg
        end
      end

      return prerender_usage_error("Too many arguments for 'prerender'") if positional.length > 1

      path = File.expand_path(positional.first || "app.rb", @cwd)
      unless File.file?(path)
        @stderr.puts("App file not found: #{path}")
        return 1
      end

      prerender_app(path, base: @cwd, out: out && File.expand_path(out, @cwd),
                          allow_network: allow_network, overwrite: overwrite)
    end

    def prerender_usage_error(message)
      @stderr.puts(message)
      @stderr.puts(PRERENDER_USAGE)
      1
    end

    # Apps that never call `prerender` are not loaded, so that building them
    # does not depend on being able to evaluate them on native CRuby.
    def prerender_for_build(dir, allow_network:)
      path = File.join(dir, "app.rb")
      return 0 unless File.file?(path)

      manifest = File.join(@cwd, ".rutilus", "prerender-manifest.json")
      sources = [path, *RuntimeBuilder.discover_app_files(dir).map { |file| File.join(dir, file) }]
      return 0 unless File.file?(manifest) || sources.any? { |file| calls_prerender?(file) }

      status = prerender_app(path, base: dir, allow_network: allow_network, quiet_when_undeclared: true)
      @stderr.puts("Build aborted. Pass --no-prerender to build without prerendering.") unless status.zero?
      status
    end

    # Whether the source calls a method named `prerender`. Comments, strings,
    # symbols and method definitions do not count. A file that does not parse is
    # loaded if it mentions the word, so that its error is reported.
    def calls_prerender?(file)
      require "ripper"
      source = File.read(file, encoding: "UTF-8")
      lexer = Ripper::Lexer.new(source)
      tokens = lexer.lex
      return source.b.include?("prerender") if lexer.error?

      tokens.each_with_index.any? do |(_, event, token), index|
        event == :on_ident && token == "prerender" && call_position?(tokens, index)
      end
    end

    def call_position?(tokens, index)
      before = tokens.first(index)
      previous = before.reverse_each.find { |_, event| !BLANK_TOKENS.include?(event) }
      return true if previous && (previous[1] == :on_period || ["&.", "::"].include?(previous[2]))

      previous = before.reverse_each.find { |_, event| event != :on_sp }
      starts = !previous || STATEMENT_BOUNDARIES.include?(previous[1]) ||
               ["do", "then", "else", "|"].include?(previous[2])
      following = tokens.drop(index + 1).find { |_, event| event != :on_sp }
      starts && following&.fetch(2) != "="
    end

    def prerender_app(path, base:, out: nil, allow_network: false, overwrite: false, quiet_when_undeclared: false)
      app = load_app(path, base: base)
      unless app
        @stderr.puts("No Rutilus::App found in #{path}. Make it the last expression or assign it to APP.")
        return 1
      end

      root = File.dirname(path)
      output_dir = out || File.join(root, "public")
      # `.rutilus/` stays in the project, wherever the pages are written.
      prerenderer = Prerenderer.new(app, output_dir: output_dir, root: @cwd, allow_network: allow_network,
                                         overwrite: overwrite)
      unless app.prerender?
        @stdout.puts("No prerender routes declared.") unless quiet_when_undeclared
        # Still remove pages left over from when some were declared.
        return 0 unless prerenderer.previous_output?
      end

      result = Rutilus.with_load_path(root) { Dir.chdir(base) { prerenderer.run } }
      print_prerender(result, base)
      0
    rescue PrerenderError => e
      @stderr.puts(e.message)
      1
    rescue StandardError, ScriptError => e
      @stderr.puts("Could not prerender: #{e.message} (#{e.class})")
      1
    end

    def print_prerender(result, base)
      directory = result.output_dir.delete_prefix(File.join(base, ""))
      result.files.each do |file|
        noun = file[:effects] == 1 ? "effect" : "effects"
        @stdout.puts("#{file[:route]} -> #{File.join(directory, file[:file])} " \
                     "(#{file[:bytes]} bytes, #{file[:effects]} #{noun})")
      end
      result.removed.each { |file| @stdout.puts("Removed stale #{File.join(directory, file)}") }
      result.kept.each { |file| @stdout.puts("Kept edited #{File.join(directory, file)} (no longer prerendered)") }

      noun = result.files.size == 1 ? "page" : "pages"
      @stdout.puts("Prerendered #{result.files.size} #{noun} in #{result.duration_ms} ms")
    end

    def run_server(args)
      options = { host: "127.0.0.1", port: 3000, reload: true }
      positional = []

      while (arg = args.shift)
        case arg
        when "-h", "--help"
          @stdout.puts(SERVER_USAGE)
          return 0
        when "--reload"
          options[:reload] = true
        when "--no-reload"
          options[:reload] = false
        when "-p", "--port", "-H", "--host", "--public-dir", "--storage-dir"
          value = args.shift
          return server_usage_error("Missing value for #{arg}") if value.nil? || value.empty? || value.start_with?("-")

          case arg
          when "-p", "--port"
            port = value.match?(/\A\d+\z/) ? value.to_i : nil
            return server_usage_error("Invalid port: #{value}") unless port && port <= 65_535

            options[:port] = port
          when "-H", "--host"
            options[:host] = value
          when "--public-dir"
            options[:public_dir] = File.expand_path(value, @cwd)
            return server_usage_error("Public directory not found: #{value}") unless Dir.exist?(options[:public_dir])
          else
            options[:storage_dir] = File.expand_path(value, @cwd)
          end
        when /\A-/
          return server_usage_error("Unknown option for 'server': #{arg}")
        else
          positional << arg
        end
      end

      return server_usage_error("Too many arguments for 'server'") if positional.length > 1

      options[:app_path] = File.expand_path(positional.first || "app.rb", @cwd)
      unless File.file?(options[:app_path])
        @stderr.puts("App file not found: #{options[:app_path]}")
        return 1
      end

      @server_runner.call(options)
    end

    def server_usage_error(message)
      @stderr.puts(message)
      @stderr.puts(SERVER_USAGE)
      1
    end

    def run_local_server(options)
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      require_relative "../rutilus"

      server = LocalServer.new(**options, stdout: @stdout, stderr: @stderr)
      server.run_until_signal(started_at: started_at)
      0
    rescue Interrupt
      0
    rescue StandardError, ScriptError => e
      @stderr.puts("Could not start server: #{e.message} (#{e.class})")
      1
    end

    # Evaluate the app file and return its app: the value of the last expression
    # (as the Worker host expects), or else the APP constant. Unlike `load`, this
    # keeps the value; unlike `eval`, `require_relative` and `__dir__` work.
    def load_app(path, base: @cwd)
      require_relative "../rutilus"

      result = Rutilus.with_load_path(File.dirname(path)) do
        Dir.chdir(base) { RubyVM::InstructionSequence.compile_file(path).eval }
      end
      [result, defined?(::APP) ? ::APP : nil].find { |candidate| candidate.is_a?(Rutilus::App) }
    end

    def print_routes(routes)
      if routes.empty?
        @stdout.puts("No routes registered.")
        return
      end

      rows = [%w[METHOD PATTERN]] + routes.map { |route| route.values_at(:method, :pattern) }
      width = rows.map { |method, _| method.length }.max
      rows.each { |method, pattern| @stdout.puts("#{method.ljust(width)}  #{pattern}") }
    end

    def run_command(dir, cmd)
      Dir.chdir(dir) do
        system(*cmd)
        exit_code($?)
      end
    rescue Interrupt
      130
    end

    # A signal-terminated child has no exit status, so follow the shell
    # convention of 128 + signal number.
    def exit_code(status)
      return 1 if status.nil?
      return 128 + status.termsig if status.signaled?

      status.exitstatus
    end

    def print_help
      @stdout.puts <<~HELP
        Rutilus #{Rutilus::VERSION} — Sans-I/O Ruby web framework for Cloudflare Workers

        Usage:
          rutilus <command> [options]

        Commands:
          new <app-name>    Scaffold a new Rutilus application
                            (--rutilus-path <path> to use a local gem)
          server [app.rb]   Run the app on native CRuby with live reload
                            (-p PORT, -H HOST, --no-reload,
                            --public-dir DIR, --storage-dir DIR)
          prerender [app.rb]
                            Render app.prerender pages to static files
                            (-o DIR, --allow-network, --overwrite)
          dev [args...]     Start the local Cloudflare Workers dev server (cf dev)
          build [args...]   Build the Worker bundle for production (cf build),
                            prerendering first when app.rb declares pages
                            (--no-prerender, --allow-network)
          deploy [args...]  Deploy the Worker to Cloudflare (cf deploy)
          test [args...]    Run native CRuby unit tests (rake test)
          typecheck         Run TypeScript type checking on the Worker host
          routes [app.rb]   List the routes registered by the app
          version           Show Rutilus and Ruby versions
          help              Show this help message

        Environment:
          RUTILUS_WORKER_DIR  Override the Worker project directory
      HELP
    end
  end
end
