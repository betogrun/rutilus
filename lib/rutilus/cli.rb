# frozen_string_literal: true

require "json"
require_relative "version"
require_relative "error"
require_relative "runtime_builder"
require_relative "generator"

module Rutilus
  # Command-line interface exposing Ruby-first commands (`bundle exec rutilus ...`)
  # that wrap local testing, scaffolding, and Cloudflare Workers `cf` workflows.
  class CLI
    WORKER_COMMANDS = %w[dev build deploy].freeze

    def initialize(cwd: Dir.pwd, stdout: $stdout, stderr: $stderr, runner: nil)
      @cwd = File.expand_path(cwd)
      @stdout = stdout
      @stderr = stderr
      @runner = runner || method(:run_command)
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
      when *WORKER_COMMANDS
        run_worker_command(command, args)
      when "typecheck"
        run_typecheck
      when "test"
        run_tests(args)
      when "routes"
        run_routes(args)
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

    # Evaluate the app file and return its app: the value of the last expression
    # (as the Worker host expects), or else the APP constant. Unlike `load`, this
    # keeps the value; unlike `eval`, `require_relative` and `__dir__` work.
    def load_app(path)
      require_relative "../rutilus"

      result = Dir.chdir(@cwd) { RubyVM::InstructionSequence.compile_file(path).eval }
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
          dev [args...]     Start the local Cloudflare Workers dev server (cf dev)
          build [args...]   Build the Worker bundle for production (cf build)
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
