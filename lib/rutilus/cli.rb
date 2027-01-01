# frozen_string_literal: true

require "json"
require_relative "version"

module Rutilus
  # Command-line interface exposing Ruby-first commands (`bundle exec rutilus ...`)
  # that wrap local testing and Cloudflare Workers `cf` workflows.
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
      when *WORKER_COMMANDS
        run_worker_command(command, args)
      when "typecheck"
        run_typecheck
      when "test"
        run_tests(args)
      else
        @stderr.puts("Unknown command: #{command}")
        @stderr.puts("Run 'bundle exec rutilus help' for available commands.")
        1
      end
    end

    def detect_worker_dir
      env_dir = ENV["RUTILUS_WORKER_DIR"]
      if env_dir && !env_dir.empty?
        expanded = File.expand_path(env_dir, @cwd)
        return expanded if Dir.exist?(expanded)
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

    def package_scripts(dir)
      pkg_path = File.join(dir, "package.json")
      return {} unless File.file?(pkg_path)

      parsed = JSON.parse(File.read(pkg_path, encoding: "UTF-8"))
      parsed["scripts"].is_a?(Hash) ? parsed["scripts"] : {}
    rescue JSON::ParserError
      {}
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

      scripts = package_scripts(dir)
      if scripts.key?("sync-core")
        status = @runner.call(dir, ["npm", "run", "sync-core"])
        return status unless status == 0
      end

      cf_cmd = ["npx", "cf", command, *args]
      @runner.call(dir, cf_cmd)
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

    def run_command(dir, cmd)
      Dir.chdir(dir) do
        system(*cmd)
        $?.nil? ? 1 : $?.exitstatus
      end
    rescue Interrupt
      130
    end

    def print_help
      @stdout.puts <<~HELP
        Rutilus #{Rutilus::VERSION} — Sans-I/O Ruby web framework for Cloudflare Workers

        Usage:
          bundle exec rutilus <command> [options]

        Commands:
          dev [args...]     Start the local Cloudflare Workers dev server (cf dev)
          build [args...]   Build the Worker bundle for production (cf build)
          deploy [args...]  Deploy the Worker to Cloudflare (cf deploy)
          test [args...]    Run native CRuby unit tests (rake test)
          typecheck         Run TypeScript type checking on the Worker host
          version           Show Rutilus and Ruby versions
          help              Show this help message

        Environment:
          RUTILUS_WORKER_DIR  Override the Worker project directory
      HELP
    end
  end
end
